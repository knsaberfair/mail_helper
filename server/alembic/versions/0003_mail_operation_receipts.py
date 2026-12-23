"""Persist relay operation results for safe HTTP retries.

Revision ID: 0003
Revises: 0002
"""
import sqlalchemy as sa
from alembic import op

revision = "0003"
down_revision = "0002"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "mail_operation_receipts",
        sa.Column("account_id", sa.String(36), sa.ForeignKey("mail_accounts.id", ondelete="CASCADE"), primary_key=True),
        sa.Column("request_id", sa.String(128), primary_key=True),
        sa.Column("remote_uid", sa.Integer(), nullable=False),
        sa.Column("remote_folder", sa.String(24), nullable=False),
        sa.Column("created_at", sa.DateTime(), nullable=False),
    )


def downgrade() -> None:
    op.drop_table("mail_operation_receipts")
