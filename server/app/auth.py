from datetime import datetime

from fastapi import Depends, Header, HTTPException, status
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from app.database import get_session
from app.models import Installation
from app.security import hash_secret


async def current_installation(
    authorization: str | None = Header(default=None),
    session: AsyncSession = Depends(get_session),
) -> Installation:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Missing installation token")
    raw_token = authorization[7:].strip()
    installation = await session.scalar(
        select(Installation).where(
            Installation.bearer_hash == hash_secret(raw_token), Installation.active.is_(True)
        )
    )
    if installation is None:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid installation token")
    installation.last_seen_at = datetime.utcnow()
    return installation

