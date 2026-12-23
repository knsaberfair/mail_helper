import base64
from contextlib import contextmanager
from email import policy
from email.parser import BytesParser
from unittest.mock import AsyncMock, Mock

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from app.auth import current_installation
from app.database import get_session
from app.gmail_relay import GmailRelay, OperationRequest, PageRequest, RecordsRequest, SendRequest, has_downloadable_attachment, parse_structure, structure_parts
from app.main import app, gmail_relay
from app.models import Installation, MailAccount, MailOperationReceipt, Provider


class FakeImap:
    def __init__(self, uids=(2, 8, 15, 31, 88), recent=()):
        self.uids = list(uids)
        self.recent = list(recent)
        self.calls = []

    def list(self):
        return "OK", [b'(\\HasNoChildren \\All) "/" "[Gmail]/All Mail"',
                       b'(\\HasNoChildren \\Trash) "/" "[Gmail]/Trash"']

    def select(self, mailbox):
        self.calls.append(("SELECT", mailbox))
        return "OK", [b"5"]

    def response(self, name):
        return name, [b"99" if name == "UIDVALIDITY" else b"99 31 703"]

    def uid(self, command, *args):
        self.calls.append((command, *args))
        if command == "SEARCH":
            values = self.recent if args[-1].startswith("SINCE") else self.uids
            return "OK", [" ".join(map(str, values)).encode()]
        if command == "FETCH" and args[-1] == "(UID)":
            return "OK", [f"1 (UID {args[0]})".encode()]
        return "OK", [b""]


def relay_with(client):
    relay = GmailRelay("owner@gmail.com", "private-token")

    @contextmanager
    def connection():
        yield client

    relay.connection = connection
    return relay


def test_initial_falls_back_to_latest_mail_when_recent_window_is_empty():
    page = relay_with(FakeImap()).page(PageRequest(folder="inbox", mode="initial", limit=2))
    assert page == {"uids": [88, 31], "highestUid": 88, "lowestUid": 31, "uidValidity": "99", "hasMore": True}


def test_history_paginates_sparse_uids_without_skipping():
    relay = relay_with(FakeImap())
    first = relay.page(PageRequest(folder="inbox", mode="older", cursor=88, limit=2))
    second = relay.page(PageRequest(folder="inbox", mode="older", cursor=first["lowestUid"], limit=2))
    assert first["uids"] == [31, 15]
    assert first["hasMore"] is True
    assert second["uids"] == [8, 2]
    assert second["hasMore"] is False


def test_incremental_cursor_does_not_jump_over_bounded_results():
    relay = relay_with(FakeImap())
    page = relay.page(PageRequest(folder="inbox", mode="incremental", cursor=8, limit=2))
    assert page["uids"] == [15, 31]
    assert page["highestUid"] == 31
    assert page["hasMore"] is True
    assert relay.page(PageRequest(folder="inbox", mode="incremental", cursor=31))["uids"] == [88]


def test_summary_sync_batches_all_headers_without_fetching_body_or_parts():
    class SummaryImap(FakeImap):
        def uid(self, command, *args):
            if command != "FETCH":
                return super().uid(command, *args)
            self.calls.append((command, *args))
            data = []
            for uid in sorted(map(int, args[0].split(","))):
                headers = f"From: Alice <alice@example.com>\r\nSubject: Mail {uid}\r\nContent-Type: text/plain\r\n\r\n".encode()
                structure = b'("TEXT" "PLAIN" NIL NIL NIL "7BIT" 8000000 5 NIL NIL)'
                meta = f'1 (UID {uid} FLAGS (\\Seen) INTERNALDATE "13-Oct-2026 10:00:00 +0000" '.encode()
                data.extend([(meta + b"BODYSTRUCTURE " + structure + b" BODY[HEADER] {" + str(len(headers)).encode() + b"}", headers), b")"])
            return "OK", data

    client = SummaryImap(uids=range(1, 201))
    relay = relay_with(client)
    relay.section = Mock(side_effect=AssertionError("Body must not be fetched during summary sync"))
    result = relay.summaries(PageRequest(folder="inbox", mode="initial"))
    assert len(result["records"]) == 200
    assert result["records"][0]["uid"] == "200"
    assert result["records"][-1]["uid"] == "1"
    assert result["highestUid"] == 200 and result["lowestUid"] == 1
    assert all(record["body"] == "" for record in result["records"])
    fetches = [call for call in client.calls if call[0] == "FETCH"]
    assert len(fetches) == 1
    assert fetches[0][-1].endswith("BODY.PEEK[HEADER])")
    assert 'Subject: Mail 200' in base64.b64decode(result["records"][0]["headers"]).decode()
    relay.section.assert_not_called()


@pytest.mark.parametrize("structure,expected", [
    (b'("APPLICATION" "PDF" NIL NIL NIL "BASE64" 100 NIL ("ATTACHMENT" ("FILENAME" "file.pdf")))', True),
    (b'("TEXT" "PLAIN" NIL NIL NIL "7BIT" 100 5 NIL ("ATTACHMENT" ("FILENAME" "file.txt")))', True),
    (b'("IMAGE" "PNG" ("NAME" "logo.png") "<logo>" NIL "BASE64" 100 NIL ("INLINE" NIL))', False),
    (b'("TEXT" "HTML" NIL NIL NIL "7BIT" 100 5 NIL NIL)', False),
])
def test_attachment_indicator_uses_structure_without_downloading_mime_parts(structure, expected):
    assert has_downloadable_attachment(parse_structure(structure)) is expected


def test_archive_resolves_gmail_all_mail_and_returns_new_uid():
    client = FakeImap()
    result = relay_with(client).execute(OperationRequest(folder="inbox", uid=31, operation="move", destination="archive"))
    assert ("MOVE", "31", '"[Gmail]/All Mail"') in client.calls
    assert result == {"remoteUid": 703, "remoteFolder": "archive"}
    assert not any(call[0] == "EXPUNGE" for call in client.calls)


@pytest.mark.parametrize("operation,flags", [("mark_read", "(\\Seen)"), ("mark_unread", "(\\Seen)"),
                                            ("star", "(\\Flagged)"), ("unstar", "(\\Flagged)")])
def test_status_operations_are_forwarded(operation, flags):
    client = FakeImap()
    result = relay_with(client).execute(OperationRequest(folder="inbox", uid=31, operation=operation))
    assert client.calls[-1] == ("STORE", "31", "-FLAGS.SILENT" if operation in ("mark_unread", "unstar") else "+FLAGS.SILENT", flags)
    assert result["remoteUid"] == 31


def test_nested_structure_preserves_attachment_part_ids():
    node = parse_structure(b'(("TEXT" "PLAIN" NIL NIL NIL "BASE64" 80 2)'
                           b'(("TEXT" "HTML" NIL NIL NIL "BASE64" 160 3)'
                           b'("IMAGE" "PNG" NIL NIL NIL "BASE64" 320) "RELATED")'
                           b'("APPLICATION" "PDF" NIL NIL NIL "BASE64" 640) "MIXED")')
    assert structure_parts(node) == [("1", 80), ("2.1", 160), ("2.2", 320), ("3", 640)]


def test_message_body_leaves_downloadable_attachment_empty():
    client = FakeImap()
    relay = relay_with(client)
    node = parse_structure(b'("APPLICATION" "PDF" NIL NIL NIL "BASE64" 20000000)')
    headers = BytesParser(policy=policy.default).parsebytes(
        b'Content-Type: application/pdf\r\nContent-Disposition: attachment; filename="large.pdf"\r\n\r\n')
    assert relay.message_body(client, 31, node, headers, "2") == b""
    assert client.calls == []


def test_reconstructed_multipart_keeps_html_inline_image_and_attachment_headers():
    root = b'Content-Type: multipart/mixed; boundary="outer"\r\n\r\n'
    headers = {
        "1": b'Content-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n',
        "2": b'Content-Type: image/png\r\nContent-ID: <logo>\r\nContent-Disposition: inline\r\nContent-Transfer-Encoding: base64\r\n',
        "3": b'Content-Type: application/pdf\r\nContent-Disposition: attachment; filename="large.pdf"\r\nContent-Transfer-Encoding: base64\r\n',
    }
    body_structure = parse_structure(b'(("TEXT" "HTML" NIL NIL NIL "BASE64" 100 1)'
                                     b'("IMAGE" "PNG" NIL NIL NIL "BASE64" 20)'
                                     b'("APPLICATION" "PDF" NIL NIL NIL "BASE64" 50000000) "MIXED")')

    class MimeImap(FakeImap):
        def uid(self, command, uid, query):
            part = query.split("[")[1].split(".")[0]
            return "OK", [(b"BODY MIME", headers[part])]

    client = MimeImap()
    relay = relay_with(client)
    fetched = []

    def section(client, uid, part, maximum):
        fetched.append(part)
        return base64.b64encode("<p>中文正文</p>".encode()) if part == "1" else base64.b64encode(b"PNG-bytes")

    relay.section = section
    raw = relay.message_body(client, 31, body_structure, BytesParser(policy=policy.default).parsebytes(root))
    message = BytesParser(policy=policy.default).parsebytes(root + raw)
    parts = list(message.iter_parts())
    assert fetched == ["1", "2"]
    assert parts[0].get_content() == "<p>中文正文</p>"
    assert parts[1]["Content-ID"] == "<logo>"
    assert parts[1].get_payload(decode=True) == b"PNG-bytes"
    assert parts[2].get_filename() == "large.pdf"
    assert parts[2].get_payload(decode=True) == b""


def test_attachment_keeps_encoded_binary_and_exact_part_id():
    relay = relay_with(FakeImap())
    headers = base64.b64encode(b"Content-Type: application/octet-stream\r\nContent-Transfer-Encoding: base64\r\n").decode()
    relay.parts = lambda client, uid: [{"partId": "2.3", "size": 8, "headers": headers, "name": "binary.bin"}]
    encoded_payload = base64.b64encode(bytes([0, 128, 255, 13, 10]))
    relay.section = lambda *args: encoded_payload
    result = relay.attachment("inbox", 31, "2.3", 0)
    assert base64.b64decode(result["content"]) == bytes([0, 128, 255, 13, 10])
    assert result["partId"] == "2.3"
    with pytest.raises(HTTPException) as failure:
        relay.attachment("inbox", 31, "3", 0)
    assert failure.value.status_code == 404


def test_uidvalidity_mismatch_stops_fetch():
    relay = relay_with(FakeImap())
    with pytest.raises(HTTPException) as failure:
        relay.records(RecordsRequest(folder="inbox", uids=[31], validity="old"))
    assert failure.value.status_code == 409


def test_send_uses_owned_sender_and_bcc_only_in_envelope(monkeypatch):
    captured = {}

    class FakeSmtp:
        def __init__(self, host, port, **kwargs):
            assert host == "smtp.gmail.com" and port == 465

        def __enter__(self):
            return self

        def __exit__(self, *_args):
            pass

        def ehlo(self):
            pass

        def docmd(self, *_args):
            return 235, b"OK"

        def sendmail(self, sender, recipients, mime):
            captured.update(sender=sender, recipients=recipients, mime=mime)
            return {}

    monkeypatch.setattr("app.gmail_relay.smtplib.SMTP_SSL", FakeSmtp)
    body = SendRequest(recipients=["to@example.com", "hidden@example.com"],
        mime="From: spoof@example.com\r\nTo: to@example.com\r\nBcc: hidden@example.com\r\nSubject: test\r\n\r\nHello")
    assert GmailRelay("owner@gmail.com", "token").send(body)["status"] == "sent"
    message = BytesParser(policy=policy.default).parsebytes(captured["mime"])
    assert message["From"] == "owner@gmail.com"
    assert message["Bcc"] is None
    assert captured["recipients"] == body.recipients


@pytest.mark.parametrize("account,expected", [(None, 404), (MailAccount(provider=Provider.OUTLOOK, enabled=True), 400),
                                             (MailAccount(provider=Provider.GMAIL, enabled=False), 400)])
def test_relay_rejects_unowned_or_unsupported_account(account, expected):
    session = AsyncMock()
    session.scalar.return_value = account

    async def fake_session():
        yield session

    app.dependency_overrides[get_session] = fake_session
    app.dependency_overrides[current_installation] = lambda: Installation(id="my-device")
    try:
        with TestClient(app) as client:
            response = client.post("/v1/accounts/not-my-account/gmail/probe")
        assert response.status_code == expected
    finally:
        app.dependency_overrides.clear()


def test_move_http_retry_returns_saved_uid_without_moving_again():
    session = AsyncMock()
    session.scalar.return_value = MailAccount(id="owned")
    session.get.return_value = MailOperationReceipt(account_id="owned", request_id="operation-1",
                                                   remote_uid=703, remote_folder="archive")
    relay = Mock(spec=GmailRelay)

    async def fake_session():
        yield session

    app.dependency_overrides[get_session] = fake_session
    app.dependency_overrides[gmail_relay] = lambda: relay
    try:
        with TestClient(app) as client:
            response = client.post("/v1/accounts/owned/gmail/operations", json={
                "folder": "inbox", "uid": 31, "operation": "move", "destination": "archive",
                "request_id": "operation-1"})
        assert response.status_code == 200
        assert response.json() == {"remoteUid": 703, "remoteFolder": "archive"}
        assert response.headers["cache-control"] == "no-store"
        relay.execute.assert_not_called()
    finally:
        app.dependency_overrides.clear()


def test_relay_endpoints_require_installation_token():
    with TestClient(app) as client:
        response = client.post("/v1/accounts/owned/gmail/probe")
    assert response.status_code == 401


def test_binary_attachment_is_not_converted_to_utf8():
    relay = relay_with(FakeImap())
    raw = bytes([0, 128, 255, 13, 10])
    headers = base64.b64encode(b"Content-Type: application/octet-stream\r\nContent-Transfer-Encoding: binary\r\n").decode()
    relay.parts = lambda client, uid: [{"partId": "2", "size": len(raw), "headers": headers, "name": "binary.bin"}]
    relay.section = lambda *args: raw
    result = relay.attachment("inbox", 31, "2", 0)
    assert base64.b64decode(result["content"]) == raw
    assert result["size"] == len(raw)
