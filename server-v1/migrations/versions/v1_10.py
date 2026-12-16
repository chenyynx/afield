"""Add the afield session metadata index (control-plane session inventory).

Revision ID: v1_10
Revises: v1_9
Create Date: 2026-12-17
"""

from __future__ import annotations

import sqlalchemy as sa
from alembic import op

revision = "v1_10"
down_revision = "v1_9"
branch_labels = None
depends_on = None


def upgrade() -> None:
    bind = op.get_bind()
    tables = set(sa.inspect(bind).get_table_names())
    if "afield_session_index" not in tables:
        op.create_table(
            "afield_session_index",
            sa.Column("id", sa.Text(), primary_key=True),
            sa.Column("device_id", sa.Text(), sa.ForeignKey("devices.id", ondelete="CASCADE"), nullable=False),
            sa.Column("session_id", sa.Text(), nullable=False),
            sa.Column("title", sa.Text(), nullable=False, server_default=""),
            sa.Column("agent", sa.Text(), nullable=False, server_default=""),
            sa.Column("cwd", sa.Text(), nullable=False, server_default=""),
            sa.Column("state", sa.Text(), nullable=False, server_default="idle"),
            sa.Column("unread", sa.Boolean(), nullable=False, server_default=sa.false()),
            sa.Column("pinned", sa.Boolean(), nullable=False, server_default=sa.false()),
            sa.Column("archived", sa.Boolean(), nullable=False, server_default=sa.false()),
            sa.Column("hidden", sa.Boolean(), nullable=False, server_default=sa.false()),
            sa.Column("sort_key", sa.Text(), nullable=True),
            sa.Column("source_updated_at", sa.Text(), nullable=False, server_default=""),
            sa.Column("observed_at", sa.Text(), nullable=False),
        )
        op.create_index("idx_afield_session_index_device", "afield_session_index", ["device_id"])
        op.create_index(
            "uq_afield_session_index_device_session",
            "afield_session_index",
            ["device_id", "session_id"],
            unique=True,
        )


def downgrade() -> None:
    op.drop_table("afield_session_index")
