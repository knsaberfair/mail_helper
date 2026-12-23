import asyncio
import logging
from datetime import datetime, timedelta

from sqlalchemy import select
from sqlalchemy.orm import selectinload

from app.config import get_settings
from app.database import SessionFactory
from app.imap_worker import ImapIdleListener, enabled_account_ids
from app.models import EventStatus, MailAccount, PushEvent
from app.push import HuaweiPushClient, MailNotification


async def listener_supervisor() -> None:
    tasks: dict[str, asyncio.Task] = {}
    while True:
        active_ids = set(await enabled_account_ids())
        for account_id in active_ids - tasks.keys():
            tasks[account_id] = asyncio.create_task(ImapIdleListener(account_id).run_forever())
        for account_id in list(tasks.keys() - active_ids):
            tasks.pop(account_id).cancel()
        for account_id, task in list(tasks.items()):
            if task.done():
                tasks.pop(account_id)
        await asyncio.sleep(2)


def is_quiet_hour(start: int, end: int, hour: int) -> bool:
    if start == end:
        return True
    return start < end and start <= hour < end or start > end and (hour >= start or hour < end)


async def push_dispatcher() -> None:
    push = HuaweiPushClient()
    while True:
        async with SessionFactory() as session:
            account_ids = list(
                (
                    await session.scalars(
                        select(PushEvent.mail_account_id)
                        .where(
                            PushEvent.status == EventStatus.PENDING,
                            PushEvent.deliver_after <= datetime.utcnow(),
                        )
                        .distinct()
                        .limit(100)
                    )
                ).all()
            )
            for account_id in account_ids:
                account = await session.scalar(
                    select(MailAccount)
                    .where(MailAccount.id == account_id)
                    .options(selectinload(MailAccount.installation))
                )
                if account is None:
                    continue
                events = list(
                    (
                        await session.scalars(
                            select(PushEvent)
                            .where(
                                PushEvent.mail_account_id == account_id,
                                PushEvent.status == EventStatus.PENDING,
                                PushEvent.deliver_after <= datetime.utcnow(),
                            )
                            .order_by(PushEvent.uid.desc())
                            .limit(50)
                        )
                    ).all()
                )
                installation = account.installation
                if not events or not installation.active or not installation.notifications_enabled:
                    for event in events:
                        event.status = EventStatus.SENT
                    continue
                if not installation.push_token:
                    continue
                if installation.quiet_hours_enabled and is_quiet_hour(
                    installation.quiet_hours_start, installation.quiet_hours_end, datetime.now().hour
                ):
                    continue
                newest = events[0]
                notification = MailNotification(
                    event_id=newest.id,
                    account_id=account.id,
                    client_account_id=account.client_account_id,
                    provider=account.provider.value,
                    uid=newest.uid,
                    sender=newest.sender_name or newest.sender_address,
                    subject=newest.subject,
                    count=len(events),
                )
                try:
                    await push.send(installation.push_token, notification, installation.preview_mode)
                    logging.getLogger(__name__).info(
                        "Sent Push notification for account %s with %s event(s)", account.id, len(events)
                    )
                    for event in events:
                        event.status = EventStatus.SENT
                        event.error = ""
                except Exception as error:
                    for event in events:
                        event.retry_count += 1
                        event.error = str(error)[:500]
                        if event.retry_count >= 8:
                            event.status = EventStatus.FAILED
                        else:
                            event.deliver_after = datetime.utcnow() + timedelta(
                                seconds=min(2 ** event.retry_count, 300))
            await session.commit()
        await asyncio.sleep(2)


async def main() -> None:
    settings = get_settings()
    settings.validate_runtime_secrets()
    logging.basicConfig(level=settings.log_level)
    await asyncio.gather(listener_supervisor(), push_dispatcher())


if __name__ == "__main__":
    asyncio.run(main())
