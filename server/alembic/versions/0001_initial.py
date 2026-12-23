"""Initial realtime push tables.

Revision ID: 0001
Revises:
"""
from typing import Sequence

import sqlalchemy as sa
from alembic import op

revision: str = "0001"
down_revision: str | None = None
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    provider = sa.Enum("GMAIL", "OUTLOOK", name="provider")
    event_status = sa.Enum("PENDING", "SENT", "FAILED", name="eventstatus")
    op.create_table(
        "installations",
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column("bearer_hash", sa.String(64), nullable=False, unique=True),
        sa.Column("push_token", sa.Text(), nullable=False),
        sa.Column("notifications_enabled", sa.Boolean(), nullable=False, server_default=sa.true()),
        sa.Column("quiet_hours_enabled", sa.Boolean(), nullable=False, server_default=sa.false()),
        sa.Column("quiet_hours_start", sa.Integer(), nullable=False, server_default="22"),
        sa.Column("quiet_hours_end", sa.Integer(), nullable=False, server_default="8"),
        sa.Column("preview_mode", sa.String(24), nullable=False, server_default="sender_subject"),
        sa.Column("active", sa.Boolean(), nullable=False, server_default=sa.true()),
        sa.Column("created_at", sa.DateTime(), nullable=False),
        sa.Column("last_seen_at", sa.DateTime(), nullable=False),
    )
    op.create_table(
        "mail_accounts",
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column("installation_id", sa.String(36), sa.ForeignKey("installations.id", ondelete="CASCADE"), nullable=False),
        sa.Column("client_account_id", sa.String(80), nullable=False),
        sa.Column("provider", provider, nullable=False),
        sa.Column("email", sa.String(320), nullable=False),
        sa.Column("encrypted_refresh_token", sa.Text(), nullable=False),
        sa.Column("access_token_cache", sa.Text(), nullable=False),
        sa.Column("access_token_expires_at", sa.DateTime()),
        sa.Column("token_endpoint", sa.String(512), nullable=False),
        sa.Column("scope", sa.Text(), nullable=False),
        sa.Column("imap_host", sa.String(255), nullable=False),
        sa.Column("uid_validity", sa.String(64), nullable=False),
        sa.Column("last_uid", sa.Integer(), nullable=False),
        sa.Column("enabled", sa.Boolean(), nullable=False),
        sa.Column("listener_status", sa.String(32), nullable=False),
        sa.Column("listener_error", sa.Text(), nullable=False),
        sa.Column("created_at", sa.DateTime(), nullable=False),
        sa.Column("updated_at", sa.DateTime(), nullable=False),
        sa.UniqueConstraint("installation_id", "client_account_id", name="uq_client_account"),
    )
    op.create_table(
        "oauth_states",
        sa.Column("state_hash", sa.String(64), primary_key=True),
        sa.Column("installation_id", sa.String(36), sa.ForeignKey("installations.id", ondelete="CASCADE"), nullable=False),
        sa.Column("provider", provider, nullable=False),
        sa.Column("email", sa.String(320), nullable=False),
        sa.Column("client_account_id", sa.String(80), nullable=False),
        sa.Column("code_verifier", sa.String(160), nullable=False),
        sa.Column("expires_at", sa.DateTime(), nullable=False),
    )
    op.create_table(
        "oauth_grants",
        sa.Column("grant_hash", sa.String(64), primary_key=True),
        sa.Column("installation_id", sa.String(36), sa.ForeignKey("installations.id", ondelete="CASCADE"), nullable=False),
        sa.Column("mail_account_id", sa.String(36), sa.ForeignKey("mail_accounts.id", ondelete="CASCADE"), nullable=False),
        sa.Column("expires_at", sa.DateTime(), nullable=False),
        sa.Column("consumed_at", sa.DateTime()),
    )
    op.create_table(
        "push_events",
        sa.Column("id", sa.String(36), primary_key=True),
        sa.Column("mail_account_id", sa.String(36), sa.ForeignKey("mail_accounts.id", ondelete="CASCADE"), nullable=False),
        sa.Column("folder", sa.String(64), nullable=False),
        sa.Column("uid_validity", sa.String(64), nullable=False),
        sa.Column("uid", sa.Integer(), nullable=False),
        sa.Column("sender_name", sa.String(320), nullable=False),
        sa.Column("sender_address", sa.String(320), nullable=False),
        sa.Column("subject", sa.Text(), nullable=False),
        sa.Column("received_at", sa.DateTime(), nullable=False),
        sa.Column("deliver_after", sa.DateTime(), nullable=False),
        sa.Column("status", event_status, nullable=False),
        sa.Column("retry_count", sa.Integer(), nullable=False),
        sa.Column("error", sa.Text(), nullable=False),
        sa.UniqueConstraint("mail_account_id", "folder", "uid_validity", "uid", name="uq_mail_event"),
    )
    op.create_index("ix_push_event_delivery", "push_events", ["status", "deliver_after"])


def downgrade() -> None:
    op.drop_index("ix_push_event_delivery", table_name="push_events")
    op.drop_table("push_events")
    op.drop_table("oauth_grants")
    op.drop_table("oauth_states")
    op.drop_table("mail_accounts")
    op.drop_table("installations")
    sa.Enum(name="eventstatus").drop(op.get_bind(), checkfirst=True)
    sa.Enum(name="provider").drop(op.get_bind(), checkfirst=True)
