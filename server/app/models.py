import enum
import uuid
from datetime import datetime

from sqlalchemy import Boolean, DateTime, Enum, ForeignKey, Index, Integer, String, Text, UniqueConstraint
from sqlalchemy.orm import Mapped, mapped_column, relationship

from app.database import Base


def uuid_string() -> str:
    return str(uuid.uuid4())


class Provider(str, enum.Enum):
    GMAIL = "gmail"
    OUTLOOK = "outlook"


class EventStatus(str, enum.Enum):
    PENDING = "pending"
    SENT = "sent"
    FAILED = "failed"


class Installation(Base):
    __tablename__ = "installations"

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_string)
    bearer_hash: Mapped[str] = mapped_column(String(64), unique=True, nullable=False)
    push_token: Mapped[str] = mapped_column(Text, nullable=False)
    notifications_enabled: Mapped[bool] = mapped_column(Boolean, default=True, nullable=False)
    quiet_hours_enabled: Mapped[bool] = mapped_column(Boolean, default=False, nullable=False)
    quiet_hours_start: Mapped[int] = mapped_column(Integer, default=22, nullable=False)
    quiet_hours_end: Mapped[int] = mapped_column(Integer, default=8, nullable=False)
    preview_mode: Mapped[str] = mapped_column(String(24), default="sender_subject", nullable=False)
    active: Mapped[bool] = mapped_column(Boolean, default=True, nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow, nullable=False)
    last_seen_at: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow, nullable=False)

    accounts: Mapped[list["MailAccount"]] = relationship(back_populates="installation", cascade="all, delete")


class DeviceRegistrationCode(Base):
    __tablename__ = "device_registration_codes"

    code_hash: Mapped[str] = mapped_column(String(64), primary_key=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(), nullable=False)
    consumed_at: Mapped[datetime | None] = mapped_column(DateTime(), nullable=True)
    consumed_by_installation_id: Mapped[str] = mapped_column(String(36), default="", nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(), default=datetime.utcnow, nullable=False)


class MailAccount(Base):
    __tablename__ = "mail_accounts"
    __table_args__ = (UniqueConstraint("installation_id", "client_account_id", name="uq_client_account"),)

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_string)
    installation_id: Mapped[str] = mapped_column(ForeignKey("installations.id", ondelete="CASCADE"), nullable=False)
    client_account_id: Mapped[str] = mapped_column(String(80), nullable=False)
    provider: Mapped[Provider] = mapped_column(Enum(Provider), nullable=False)
    email: Mapped[str] = mapped_column(String(320), nullable=False)
    encrypted_refresh_token: Mapped[str] = mapped_column(Text, nullable=False)
    access_token_cache: Mapped[str] = mapped_column(Text, default="", nullable=False)
    access_token_expires_at: Mapped[datetime | None] = mapped_column(DateTime, nullable=True)
    token_endpoint: Mapped[str] = mapped_column(String(512), nullable=False)
    scope: Mapped[str] = mapped_column(Text, nullable=False)
    imap_host: Mapped[str] = mapped_column(String(255), nullable=False)
    uid_validity: Mapped[str] = mapped_column(String(64), default="", nullable=False)
    last_uid: Mapped[int] = mapped_column(Integer, default=0, nullable=False)
    enabled: Mapped[bool] = mapped_column(Boolean, default=True, nullable=False)
    listener_status: Mapped[str] = mapped_column(String(32), default="pending", nullable=False)
    listener_error: Mapped[str] = mapped_column(Text, default="", nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow, nullable=False)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime, default=datetime.utcnow, onupdate=datetime.utcnow, nullable=False
    )

    installation: Mapped[Installation] = relationship(back_populates="accounts")
    events: Mapped[list["PushEvent"]] = relationship(back_populates="account", cascade="all, delete")


class MailOperationReceipt(Base):
    __tablename__ = "mail_operation_receipts"

    account_id: Mapped[str] = mapped_column(ForeignKey("mail_accounts.id", ondelete="CASCADE"), primary_key=True)
    request_id: Mapped[str] = mapped_column(String(128), primary_key=True)
    remote_uid: Mapped[int] = mapped_column(Integer, nullable=False)
    remote_folder: Mapped[str] = mapped_column(String(24), nullable=False)
    created_at: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow, nullable=False)


class OAuthState(Base):
    __tablename__ = "oauth_states"

    state_hash: Mapped[str] = mapped_column(String(64), primary_key=True)
    installation_id: Mapped[str] = mapped_column(ForeignKey("installations.id", ondelete="CASCADE"))
    provider: Mapped[Provider] = mapped_column(Enum(Provider), nullable=False)
    email: Mapped[str] = mapped_column(String(320), nullable=False)
    client_account_id: Mapped[str] = mapped_column(String(80), nullable=False)
    code_verifier: Mapped[str] = mapped_column(String(160), nullable=False)
    expires_at: Mapped[datetime] = mapped_column(DateTime, nullable=False)


class OAuthGrant(Base):
    __tablename__ = "oauth_grants"

    grant_hash: Mapped[str] = mapped_column(String(64), primary_key=True)
    installation_id: Mapped[str] = mapped_column(ForeignKey("installations.id", ondelete="CASCADE"))
    mail_account_id: Mapped[str] = mapped_column(ForeignKey("mail_accounts.id", ondelete="CASCADE"))
    expires_at: Mapped[datetime] = mapped_column(DateTime, nullable=False)
    consumed_at: Mapped[datetime | None] = mapped_column(DateTime, nullable=True)


class PushEvent(Base):
    __tablename__ = "push_events"
    __table_args__ = (
        UniqueConstraint("mail_account_id", "folder", "uid_validity", "uid", name="uq_mail_event"),
        Index("ix_push_event_delivery", "status", "deliver_after"),
    )

    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=uuid_string)
    mail_account_id: Mapped[str] = mapped_column(ForeignKey("mail_accounts.id", ondelete="CASCADE"))
    folder: Mapped[str] = mapped_column(String(64), default="INBOX", nullable=False)
    uid_validity: Mapped[str] = mapped_column(String(64), nullable=False)
    uid: Mapped[int] = mapped_column(Integer, nullable=False)
    sender_name: Mapped[str] = mapped_column(String(320), default="", nullable=False)
    sender_address: Mapped[str] = mapped_column(String(320), default="", nullable=False)
    subject: Mapped[str] = mapped_column(Text, default="", nullable=False)
    received_at: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow, nullable=False)
    deliver_after: Mapped[datetime] = mapped_column(DateTime, nullable=False)
    status: Mapped[EventStatus] = mapped_column(Enum(EventStatus), default=EventStatus.PENDING, nullable=False)
    retry_count: Mapped[int] = mapped_column(Integer, default=0, nullable=False)
    error: Mapped[str] = mapped_column(Text, default="", nullable=False)

    account: Mapped[MailAccount] = relationship(back_populates="events")
