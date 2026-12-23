import asyncio
import logging
import re
from datetime import datetime, timedelta
from email import policy
from email.header import decode_header, make_header
from email.parser import BytesParser

import aioimaplib
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError

from app.config import get_settings
from app.database import SessionFactory
from app.models import MailAccount, PushEvent
from app.oauth import OAuthManager

logger = logging.getLogger(__name__)
UIDVALIDITY_PATTERN = re.compile(rb"UIDVALIDITY\s+(\d+)", re.IGNORECASE)


def decode_mime(value: str | None) -> str:
    if not value:
        return ""
    try:
        return str(make_header(decode_header(value)))
    except (UnicodeDecodeError, LookupError):
        return value


def parse_header(raw_header: bytes) -> tuple[str, str, str]:
    message = BytesParser(policy=policy.default).parsebytes(raw_header)
    sender = message.get("From", "")
    address = getattr(sender, "addresses", ())
    if address:
        first = address[0]
        return decode_mime(first.display_name), first.addr_spec, decode_mime(message.get("Subject"))
    return decode_mime(str(sender)), "", decode_mime(message.get("Subject"))


def response_bytes(lines: list[bytes | bytearray | str]) -> bytes:
    parts: list[bytes] = []
    for line in lines:
        if isinstance(line, (bytes, bytearray)):
            parts.append(bytes(line))
        else:
            parts.append(line.encode("utf-8", errors="replace"))
    return b"\r\n".join(parts)


def uid_validity(lines: list[bytes | bytearray | str]) -> str:
    match = UIDVALIDITY_PATTERN.search(response_bytes(lines))
    return match.group(1).decode("ascii") if match else ""


def search_uids(lines: list[bytes | bytearray | str], after_uid: int) -> list[int]:
    values: list[int] = []
    for value in re.findall(rb"\b\d+\b", response_bytes(lines)):
        uid = int(value)
        if uid > after_uid:
            values.append(uid)
    return sorted(set(values))


def extract_header(lines: list[bytes | bytearray | str]) -> bytes:
    raw = response_bytes(lines)
    marker = raw.find(b"From:")
    if marker < 0:
        marker = raw.find(b"Subject:")
    if marker < 0:
        return b""
    end = raw.find(b"\r\n\r\n", marker)
    return raw[marker:] if end < 0 else raw[marker : end + 4]


class ImapIdleListener:
    def __init__(self, account_id: str):
        self.account_id = account_id
        self.settings = get_settings()

    async def run_forever(self) -> None:
        delay = 5
        while True:
            try:
                await self._listen_once()
                delay = 5
            except asyncio.CancelledError:
                raise
            except Exception as error:
                logger.exception("IMAP listener %s disconnected", self.account_id)
                await self._record_status("retrying", str(error)[:500])
                await asyncio.sleep(delay)
                delay = min(delay * 2, self.settings.imap_reconnect_max_seconds)

    async def _listen_once(self) -> None:
        async with SessionFactory() as session:
            account = await session.get(MailAccount, self.account_id)
            if account is None or not account.enabled:
                await asyncio.sleep(30)
                return
            access_token, _ = await OAuthManager().access_token(session, account)
            email = account.email
            host = account.imap_host
        client = aioimaplib.IMAP4_SSL(host=host, port=993, timeout=30)
        try:
            await client.wait_hello_from_server()
            response = await client.xoauth2(email, access_token)
            if response.result != "OK":
                raise RuntimeError("IMAP OAuth authentication failed")
            selected = await client.select("INBOX")
            validity = uid_validity(selected.lines)
            await self._scan(client, validity)
            await self._record_status("idle", "")
            logger.info("IMAP listener %s is idle", self.account_id)
            while True:
                idle_future = await client.idle_start(timeout=25 * 60)
                try:
                    try:
                        # Outlook can occasionally delay an unsolicited EXISTS response.
                        # Keep IDLE for immediate delivery, but periodically compare UIDs
                        # so a missed server push cannot suppress a notification forever.
                        await asyncio.wait_for(client.wait_server_push(), timeout=60)
                    except asyncio.TimeoutError:
                        pass
                finally:
                    client.idle_done()
                    await asyncio.wait_for(idle_future, timeout=10)
                await self._scan(client, validity)
        finally:
            try:
                await client.logout()
            except Exception:
                pass

    async def _scan(self, client: aioimaplib.IMAP4_SSL, validity: str) -> None:
        async with SessionFactory() as session:
            account = await session.get(MailAccount, self.account_id)
            if account is None:
                return
            if validity and account.uid_validity and validity != account.uid_validity:
                account.last_uid = 0
            account.uid_validity = validity or account.uid_validity or "unknown"
            after_uid = account.last_uid
            search = await client.uid_search("UID", f"{after_uid + 1}:*", charset=None)
            if search.result != "OK":
                raise RuntimeError("IMAP UID search failed")
            uids = search_uids(search.lines, after_uid)[-50:]
            if account.listener_status == "pending":
                account.last_uid = max(uids, default=0)
                account.listener_status = "idle"
                await session.commit()
                return
            for uid in uids:
                fetched = await client.uid(
                    "fetch", str(uid), "(BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)] FLAGS)"
                )
                if fetched.result != "OK":
                    continue
                sender_name, sender_address, subject = parse_header(extract_header(fetched.lines))
                session.add(
                    PushEvent(
                        mail_account_id=account.id,
                        uid_validity=account.uid_validity,
                        uid=uid,
                        sender_name=sender_name,
                        sender_address=sender_address,
                        subject=subject,
                        deliver_after=datetime.utcnow()
                        + timedelta(seconds=self.settings.push_aggregation_seconds),
                    )
                )
                logger.info("Queued Push event for account %s UID %s", account.id, uid)
                account.last_uid = max(account.last_uid, uid)
                try:
                    await session.commit()
                except IntegrityError:
                    await session.rollback()
                    account = await session.get(MailAccount, self.account_id)
                    if account is None:
                        return

    async def _record_status(self, status: str, error: str) -> None:
        async with SessionFactory() as session:
            account = await session.get(MailAccount, self.account_id)
            if account is None:
                return
            account.listener_status = status
            account.listener_error = error
            await session.commit()


async def enabled_account_ids() -> list[str]:
    async with SessionFactory() as session:
        return list((await session.scalars(select(MailAccount.id).where(MailAccount.enabled.is_(True)))).all())
