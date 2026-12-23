"""Gmail-only IMAP/SMTP relay. Mail content is returned, never persisted here."""
import base64
import imaplib
import re
import smtplib
import ssl
from contextlib import contextmanager
from datetime import datetime, timedelta
from email import policy
from email.parser import BytesParser

from fastapi import HTTPException
from pydantic import BaseModel, Field
from typing import Literal


Folder = Literal["inbox", "spam", "trash", "archive", "sent", "drafts"]
MAX_BODY = 8 * 1024 * 1024
MAX_ATTACHMENT = 56 * 1024 * 1024
SPECIAL_FLAGS = {
    "spam": b"\\Junk", "trash": b"\\Trash", "archive": b"\\All",
    "sent": b"\\Sent", "drafts": b"\\Drafts",
}


class PageRequest(BaseModel):
    folder: Folder
    mode: Literal["initial", "incremental", "older"]
    cursor: int = Field(default=0, ge=0)
    limit: int = Field(default=200, ge=1, le=200)
    days: int = Field(default=30, ge=1, le=365)


class OperationRequest(BaseModel):
    folder: Folder
    uid: int = Field(gt=0)
    operation: Literal["mark_read", "mark_unread", "star", "unstar", "move", "delete"]
    destination: Folder = "trash"
    request_id: str = Field(default="", max_length=128)


class RecordsRequest(BaseModel):
    folder: Folder
    uids: list[int] = Field(min_length=1, max_length=5)
    validity: str = Field(default="", max_length=64)


class SendRequest(BaseModel):
    recipients: list[str] = Field(min_length=1, max_length=200)
    mime: str = Field(min_length=1, max_length=40 * 1024 * 1024)


def require_ok(result, description: str):
    status, data = result
    if status != "OK":
        # Do not reflect IMAP authentication responses or mail content to logs.
        raise HTTPException(502, description)
    return data


def literal(data) -> bytes:
    for item in data or []:
        if isinstance(item, tuple):
            return item[1]
    return b""


def wire_response(data) -> bytes:
    pieces = []
    for item in data or []:
        if isinstance(item, tuple):
            pieces.extend([item[0], item[1]])
        elif isinstance(item, bytes):
            pieces.append(item)
    return b"\r\n".join(pieces)


def encoded(value: bytes) -> str:
    return base64.b64encode(value).decode("ascii")


def parse_structure(source: bytes):
    tokens = re.findall(rb'\(|\)|"(?:[^"\\]|\\.)*"|[^\s()]+', source)
    position = 0

    def read(depth=0):
        nonlocal position
        if position >= len(tokens) or depth > 30:
            raise ValueError("Invalid body structure")
        token = tokens[position]
        position += 1
        if token == b"(":
            result = []
            while position < len(tokens) and tokens[position] != b")":
                result.append(read(depth + 1))
            if position >= len(tokens):
                raise ValueError("Unclosed body structure")
            position += 1
            return result
        return token.strip(b'"')

    return read()


def structure_parts(node, parent=""):
    if not isinstance(node, list) or not node:
        return []
    if isinstance(node[0], list):
        parts = []
        for index, child in enumerate(node):
            if not isinstance(child, list):
                break
            parts.extend(structure_parts(child, f"{parent}.{index + 1}" if parent else str(index + 1)))
        return parts
    size = int(node[6]) if len(node) > 6 and node[6].isdigit() else 0
    return [(parent or "1", size)]


def has_downloadable_attachment(node) -> bool:
    if not isinstance(node, list) or not node:
        return False
    if isinstance(node[0], list):
        return any(has_downloadable_attachment(child) for child in node if isinstance(child, list))
    # RFC 3501 body-fld-dsp follows MD5 (text and message/rfc822 have
    # additional fields before the extension fields). Inline images are not attachments.
    disposition_index = 12 if node[0].upper() == b"MESSAGE" else (9 if node[0].upper() == b"TEXT" else 8)
    disposition = node[disposition_index] if len(node) > disposition_index else None
    if isinstance(disposition, list) and disposition:
        if disposition[0].upper() == b"ATTACHMENT":
            return True
        if disposition[0].upper() == b"INLINE":
            return False
    parameters = node[2] if len(node) > 2 else None
    return isinstance(parameters, list) and any(
        isinstance(value, bytes) and value.upper() == b"NAME" for value in parameters[::2])


class GmailRelay:
    def __init__(self, email: str, access_token: str):
        self.email = email
        self.access_token = access_token

    @contextmanager
    def connection(self):
        client = None
        try:
            client = imaplib.IMAP4_SSL("imap.gmail.com", 993, ssl_context=ssl.create_default_context(), timeout=25)
            auth = f"user={self.email}\x01auth=Bearer {self.access_token}\x01\x01".encode()
            answered = False

            def authenticate(_challenge):
                nonlocal answered
                if answered:
                    return b""
                answered = True
                return auth

            require_ok(client.authenticate("XOAUTH2", authenticate), "Gmail 授权失效，请重新授权")
            yield client
        except HTTPException:
            raise
        except (OSError, imaplib.IMAP4.error, ValueError) as error:
            raise HTTPException(502, "Server 无法连接或读取 Gmail，请检查服务器网络和邮箱授权") from error
        finally:
            if client is not None:
                try:
                    client.logout()
                except (OSError, imaplib.IMAP4.error):
                    pass

    def mailbox(self, client, folder: Folder) -> str:
        if folder == "inbox":
            return "INBOX"
        lines = require_ok(client.list(), "无法读取 Gmail 文件夹")
        for line in lines:
            if not isinstance(line, bytes):
                continue
            match = re.match(rb'\(([^)]*)\)\s+(?:"[^"]*"|NIL)\s+(.+)$', line)
            if match and SPECIAL_FLAGS[folder].lower() in match[1].lower().split():
                return match[2].decode("ascii")
        raise HTTPException(502, "Gmail 未返回所需文件夹，请检查 IMAP 标签可见性")

    def select(self, client, folder: Folder) -> str:
        require_ok(client.select(self.mailbox(client, folder)), "无法打开 Gmail 文件夹")
        _, values = client.response("UIDVALIDITY")
        return values[0].decode("ascii") if values and values[0] else ""

    def search(self, client, criteria: str) -> list[int]:
        values = require_ok(client.uid("SEARCH", None, criteria), "无法读取 Gmail UID 列表")
        return sorted({int(value) for row in values if row for value in row.split() if value.isdigit()})

    def probe(self):
        with self.connection() as client:
            self.select(client, "inbox")
        return {"status": "ok"}

    def page(self, body: PageRequest):
        with self.connection() as client:
            return self.page_on_client(client, body)

    def page_on_client(self, client, body: PageRequest):
        validity = self.select(client, body.folder)
        uids = self.search(client, "ALL")
        if body.mode == "initial":
            since = datetime.utcnow() - timedelta(days=body.days)
            date = f"{since.day}-{('Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec')[since.month-1]}-{since.year}"
            recent = self.search(client, f"SINCE {date}")
            selected = (recent or uids)[-body.limit:][::-1]
        elif body.mode == "older":
            older = [uid for uid in uids if body.cursor <= 0 or uid < body.cursor]
            selected = older[-body.limit:][::-1]
        else:
            selected = [uid for uid in uids if uid > body.cursor][:body.limit]
        lowest = min(selected, default=body.cursor if body.mode == "older" else (max(uids, default=0) + 1))
        highest = max(selected, default=body.cursor) if body.mode == "incremental" else max(uids, default=0)
        return {"uids": selected, "highestUid": highest, "lowestUid": lowest, "uidValidity": validity,
                "hasMore": any(uid < lowest for uid in uids) if body.mode != "incremental" else
                any(uid > highest for uid in uids)}

    def summaries(self, body: PageRequest):
        # One authenticated IMAP connection and one multi-UID FETCH. No body,
        # inline image, or attachment MIME/header requests are made for the list.
        with self.connection() as client:
            page = self.page_on_client(client, body)
            by_uid = {}
            if page["uids"]:
                data = require_ok(client.uid("FETCH", ",".join(map(str, page["uids"])),
                                  "(UID FLAGS INTERNALDATE BODYSTRUCTURE BODY.PEEK[HEADER])"),
                                  "无法批量读取 Gmail 邮件头")
                current = []

                def finish():
                    if not current:
                        return
                    raw = wire_response(current)
                    uid = re.search(rb"\bUID\s+(\d+)", raw, re.I)
                    if not uid or not literal(current):
                        return
                    marker = re.search(rb"BODYSTRUCTURE\s+", raw, re.I)
                    attachment = has_downloadable_attachment(parse_structure(raw[marker.end():])) if marker else False
                    by_uid[int(uid[1])] = {"uid": uid[1].decode(), "headers": encoded(raw),
                                          "body": "", "hasAttachments": attachment}

                for item in data:
                    if isinstance(item, tuple):
                        finish()
                        current = [item]
                    else:
                        current.append(item)
                finish()
            return {**page, "records": [by_uid[uid] for uid in page["uids"] if uid in by_uid]}

    def record(self, folder: Folder, uid: int, validity: str):
        with self.connection() as client:
            current = self.select(client, folder)
            if validity and current != validity:
                raise HTTPException(409, "Gmail 文件夹已重建，请重新同步")
            return self.record_on_client(client, uid)

    def records(self, body: RecordsRequest):
        if any(uid <= 0 for uid in body.uids):
            raise HTTPException(422, "Invalid UID")
        with self.connection() as client:
            current = self.select(client, body.folder)
            if body.validity and current != body.validity:
                raise HTTPException(409, "Gmail 文件夹已重建，请重新同步")
            records = []
            for uid in body.uids:
                try:
                    records.append(self.record_on_client(client, uid))
                except HTTPException as error:
                    if error.status_code != 404:
                        raise
                    # Deleted-between-search-and-fetch mail must not block the page.
            return {"records": records}

    def record_on_client(self, client, uid: int):
        headers = require_ok(client.uid("FETCH", str(uid),
            "(UID FLAGS INTERNALDATE BODYSTRUCTURE BODY.PEEK[HEADER])"), "无法读取邮件头")
        if not literal(headers):
            raise HTTPException(404, "邮件已被移动或删除，请重新同步")
        raw = wire_response(headers)
        marker = re.search(rb"BODYSTRUCTURE\s+", raw, re.I)
        if not marker:
            raise HTTPException(502, "Gmail 未返回邮件结构")
        root_headers = BytesParser(policy=policy.default).parsebytes(literal(headers))
        body = self.message_body(client, uid, parse_structure(raw[marker.end():]), root_headers)
        return {"uid": str(uid), "headers": encoded(wire_response(headers)), "body": encoded(body)}

    def message_body(self, client, uid: int, node, headers, parent="") -> bytes:
        if not isinstance(node, list) or not node:
            raise HTTPException(502, "邮件 MIME 结构无效")
        if isinstance(node[0], list):
            boundary = headers.get_boundary()
            if not boundary:
                raise HTTPException(502, "邮件缺少 MIME 分隔符")
            delimiter = boundary.encode("ascii")
            chunks = []
            for index, child in enumerate(node):
                if not isinstance(child, list):
                    break
                part = f"{parent}.{index + 1}" if parent else str(index + 1)
                part_headers = literal(require_ok(client.uid("FETCH", str(uid), f"(BODY.PEEK[{part}.MIME])"),
                                                  "无法读取邮件 MIME 头"))
                parsed = BytesParser(policy=policy.default).parsebytes(part_headers)
                payload = self.message_body(client, uid, child, parsed, part)
                chunks.append(b"--" + delimiter + b"\r\n" + part_headers.rstrip(b"\r\n") + b"\r\n\r\n" + payload + b"\r\n")
                if sum(map(len, chunks)) > MAX_BODY:
                    raise HTTPException(413, "邮件正文和内嵌图片超过 8 MB")
            return b"".join(chunks) + b"--" + delimiter + b"--\r\n"
        # Downloadable attachment bodies are fetched only when the user opens
        # or exports them. Their MIME headers and part IDs stay in the message.
        if headers.get_content_disposition() == "attachment" or (
            headers.get_filename() and headers.get_content_disposition() != "inline" and not headers.get("Content-ID")
        ):
            return b""
        return self.section(client, uid, parent or "1", MAX_BODY)

    def section(self, client, uid: int, part: str, maximum: int) -> bytes:
        chunks = []
        offset = 0
        while offset <= maximum:
            data = require_ok(client.uid("FETCH", str(uid), f"(BODY.PEEK[{part}]<{offset}.131072>)"),
                              "无法读取邮件内容")
            chunk = literal(data)
            offset += len(chunk)
            if offset > maximum:
                raise HTTPException(413, "邮件内容超过下载上限")
            chunks.append(chunk)
            if len(chunk) < 131072:
                return b"".join(chunks)
        raise HTTPException(413, "邮件内容超过下载上限")

    def parts(self, client, uid: int):
        data = require_ok(client.uid("FETCH", str(uid), "(BODYSTRUCTURE)"), "无法读取附件结构")
        raw = wire_response(data)
        marker = re.search(rb"BODYSTRUCTURE\s+", raw, re.I)
        if not marker:
            raise HTTPException(404, "邮件已被移动或删除")
        candidates = []
        for part_id, size in structure_parts(parse_structure(raw[marker.end():])):
            headers = literal(require_ok(client.uid("FETCH", str(uid), f"(BODY.PEEK[{part_id}.MIME])"),
                                        "无法读取附件 MIME 头"))
            mime = BytesParser(policy=policy.default).parsebytes(headers)
            if mime.get_content_disposition() == "attachment" or (
                mime.get_filename() and mime.get_content_disposition() != "inline" and not mime.get("Content-ID")
            ):
                candidates.append({"partId": part_id, "size": size, "headers": encoded(headers),
                                   "name": mime.get_filename() or "attachment"})
        return candidates

    def metadata(self, folder: Folder, uid: int):
        with self.connection() as client:
            self.select(client, folder)
            return {"parts": self.parts(client, uid)}

    def attachment(self, folder: Folder, uid: int, part_id: str, index: int):
        with self.connection() as client:
            self.select(client, folder)
            parts = self.parts(client, uid)
            part = next((item for item in parts if item["partId"] == part_id), None)
            if part is None and not part_id and index < len(parts):
                part = parts[index]
            if part is None:
                raise HTTPException(404, "邮件中没有找到该附件")
            raw = self.section(client, uid, part["partId"], MAX_ATTACHMENT)
            mime = BytesParser(policy=policy.default).parsebytes(
                base64.b64decode(part["headers"]).rstrip(b"\r\n") + b"\r\n\r\n" + raw)
            content = mime.get_payload(decode=True)
            if content is None or len(content) == 0:
                raise HTTPException(502, "附件内容为空或编码格式无法解码")
            if len(content) > 40 * 1024 * 1024:
                raise HTTPException(413, "附件超过 40 MB")
            return {**part, "content": encoded(content), "mimeType": mime.get_content_type(), "size": len(content)}

    def execute(self, body: OperationRequest):
        with self.connection() as client:
            self.select(client, body.folder)
            flags = {"mark_read": ("+FLAGS.SILENT", "(\\Seen)"),
                     "mark_unread": ("-FLAGS.SILENT", "(\\Seen)"),
                     "star": ("+FLAGS.SILENT", "(\\Flagged)"),
                     "unstar": ("-FLAGS.SILENT", "(\\Flagged)")}
            existing = require_ok(client.uid("FETCH", str(body.uid), "(UID)"), "无法确认邮件 UID")
            if not any(isinstance(item, bytes) and re.search(rb"UID\s+" + str(body.uid).encode() + rb"\b", item)
                       for item in existing):
                raise HTTPException(409, "原邮件已被移动或删除，请同步后重试")
            if body.operation in flags:
                require_ok(client.uid("STORE", str(body.uid), *flags[body.operation]), "Gmail 状态更新失败")
                return {"remoteUid": body.uid, "remoteFolder": body.folder}
            destination = "trash" if body.operation == "delete" else body.destination
            mailbox = self.mailbox(client, destination)
            # Gmail supports UID MOVE + UIDPLUS; do not expunge unrelated messages.
            result = require_ok(client.uid("MOVE", str(body.uid), mailbox), "Gmail 移动邮件失败")
            _, codes = client.response("COPYUID")
            raw = b" ".join(item for item in (codes or []) + result if isinstance(item, bytes))
            match = re.search(rb"(?:COPYUID\s+)?\d+\s+" + str(body.uid).encode() + rb"\s+(\d+)\b", raw)
            if not match:
                raise HTTPException(409, "邮件已移动，但未返回目标 UID，请重新同步目标文件夹")
            return {"remoteUid": int(match[1]), "remoteFolder": destination}

    def send(self, body: SendRequest):
        if any("\r" in value or "\n" in value or "@" not in value for value in body.recipients):
            raise HTTPException(422, "收件人地址无效")
        try:
            with smtplib.SMTP_SSL("smtp.gmail.com", 465, timeout=60, context=ssl.create_default_context()) as client:
                client.ehlo()
                auth = encoded(f"user={self.email}\x01auth=Bearer {self.access_token}\x01\x01".encode())
                code, _ = client.docmd("AUTH", "XOAUTH2 " + auth)
                if code != 235:
                    raise HTTPException(502, "Gmail 发件授权失败，请重新授权")
                message = BytesParser(policy=policy.SMTP).parsebytes(body.mime.encode("utf-8"))
                # Sending must use the owned account; Bcc belongs only to the envelope.
                if message.get("From"):
                    del message["From"]
                message["From"] = self.email
                if message.get("Bcc"):
                    del message["Bcc"]
                refused = client.sendmail(self.email, body.recipients, message.as_bytes())
                if refused:
                    raise HTTPException(502, "部分收件人被拒绝，请检查收件地址；其他收件人可能已收到邮件")
        except (OSError, smtplib.SMTPException) as error:
            raise HTTPException(502, "Server 发送 Gmail 邮件失败，请检查服务器网络和授权") from error
        return {"status": "sent"}
