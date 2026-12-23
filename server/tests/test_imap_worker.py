from app.imap_worker import extract_header, parse_header, search_uids, uid_validity


def test_parse_encoded_header() -> None:
    raw = (
        b"From: =?UTF-8?B?5byg5LiJ?= <sender@example.com>\r\n"
        b"Subject: =?UTF-8?B?5rWL6K+V6YKu5Lu2?=\r\n\r\n"
    )
    sender, address, subject = parse_header(raw)
    assert sender == "张三"
    assert address == "sender@example.com"
    assert subject == "测试邮件"


def test_uid_helpers() -> None:
    assert uid_validity([b"* OK [UIDVALIDITY 9988] valid"]) == "9988"
    assert search_uids([b"10 11 12"], 10) == [11, 12]


def test_extract_header_accepts_aioimaplib_bytearray_literal() -> None:
    raw_header = bytearray(
        b"From: Sender <sender@example.com>\r\n"
        b"Subject: New message\r\n"
        b"Date: Sun, 14 Sep 2026 11:00:00 +0800\r\n\r\n"
    )

    extracted = extract_header([b"1 FETCH (BODY[HEADER] {100}", raw_header, b")"])
    sender, address, subject = parse_header(extracted)

    assert sender == "Sender"
    assert address == "sender@example.com"
    assert subject == "New message"
