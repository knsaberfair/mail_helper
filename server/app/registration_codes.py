import argparse
import asyncio
import secrets
from datetime import datetime, timedelta

from sqlalchemy import update

from app.config import get_settings
from app.database import SessionFactory
from app.models import DeviceRegistrationCode
from app.security import hash_secret


CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"


def generate_registration_code() -> str:
    groups = ["".join(secrets.choice(CODE_ALPHABET) for _ in range(4)) for _ in range(4)]
    return "MH-" + "-".join(groups)


async def create_registration_code(valid_minutes: int) -> tuple[str, datetime]:
    if len(get_settings().installation_hash_secret) < 32:
        raise RuntimeError("INSTALLATION_HASH_SECRET must contain at least 32 characters")
    now = datetime.utcnow()
    expires_at = now + timedelta(minutes=valid_minutes)
    code = generate_registration_code()
    async with SessionFactory() as session:
        # Only the latest generated code remains available. Consumed codes are
        # retained as an audit trail but can never be used again.
        await session.execute(
            update(DeviceRegistrationCode)
            .where(DeviceRegistrationCode.consumed_at.is_(None))
            .values(consumed_at=now)
        )
        session.add(
            DeviceRegistrationCode(
                code_hash=hash_secret(code),
                expires_at=expires_at,
                consumed_by_installation_id="",
            )
        )
        await session.commit()
    return code, expires_at


async def run_create(valid_minutes: int) -> None:
    if valid_minutes < 1 or valid_minutes > 1440:
        raise ValueError("--minutes must be between 1 and 1440")
    code, expires_at = await create_registration_code(valid_minutes)
    print("One-time device registration code (shown only now):")
    print(code)
    print(f"Expires at (server time): {expires_at.isoformat(timespec='seconds')}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Manage one-time Mail Helper device registration codes")
    subparsers = parser.add_subparsers(dest="command", required=True)
    create_parser = subparsers.add_parser("create", help="Create and print a one-time code")
    create_parser.add_argument("--minutes", type=int, default=30, help="Validity in minutes (default: 30)")
    arguments = parser.parse_args()
    if arguments.command == "create":
        asyncio.run(run_create(arguments.minutes))


if __name__ == "__main__":
    main()
