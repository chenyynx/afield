"""Add wiki vault registry, MCP tokens/audit and wiki grant columns.

Revision ID: v1_10
Revises: v1_9
Create Date: 2026-12-18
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
    inspector = sa.inspect(bind)
    tables = set(inspector.get_table_names())

    if "mcp_auth_codes" in tables:
        cols = {col["name"] for col in inspector.get_columns("mcp_auth_codes")}
        if "vault_ids_json" not in cols:
            op.add_column(
                "mcp_auth_codes",
                sa.Column("vault_ids_json", sa.Text(), nullable=False, server_default="[]"),
            )
        if "resource_key" not in cols:
            op.add_column(
                "mcp_auth_codes",
                sa.Column("resource_key", sa.Text(), nullable=False, server_default="generic"),
            )

    if "mcp_grants" in tables:
        cols = {col["name"] for col in inspector.get_columns("mcp_grants")}
        if "vault_ids_json" not in cols:
            op.add_column(
                "mcp_grants",
                sa.Column("vault_ids_json", sa.Text(), nullable=False, server_default="[]"),
            )
        if "resource_key" not in cols:
            op.add_column(
                "mcp_grants",
                sa.Column("resource_key", sa.Text(), nullable=False, server_default="generic"),
            )

    if "wiki_vaults" not in tables:
        op.create_table(
            "wiki_vaults",
            sa.Column("id", sa.Text(), primary_key=True),
            sa.Column("user_id", sa.Text(), sa.ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
            sa.Column("connector_id", sa.Text(), sa.ForeignKey("devices.id", ondelete="CASCADE"), nullable=False),
            sa.Column("root", sa.Text(), nullable=False),
            sa.Column("name", sa.Text(), nullable=False),
            sa.Column("sensitive", sa.Integer(), nullable=False, server_default="0"),
            sa.Column("created_at", sa.Text(), nullable=False),
            sa.Column("updated_at", sa.Text(), nullable=False),
            sa.Column("last_seen_at", sa.Text(), nullable=False),
            sa.UniqueConstraint("user_id", "connector_id", "root", name="uq_wiki_vaults_user_connector_root"),
        )
        op.create_index("idx_wiki_vaults_user", "wiki_vaults", ["user_id"])

    if "mcp_tokens" not in tables:
        op.create_table(
            "mcp_tokens",
            sa.Column("id", sa.Text(), primary_key=True),
            sa.Column("grant_id", sa.Text(), sa.ForeignKey("mcp_grants.id", ondelete="CASCADE"), nullable=False),
            sa.Column("client_id", sa.Text(), nullable=False),
            sa.Column("user_id", sa.Text(), sa.ForeignKey("users.id", ondelete="CASCADE"), nullable=False),
            sa.Column("resource_key", sa.Text(), nullable=False, server_default="wiki-anywhere"),
            sa.Column("scopes_json", sa.Text(), nullable=False),
            sa.Column("access_hash", sa.Text(), nullable=False, unique=True),
            sa.Column("refresh_hash", sa.Text(), unique=True, nullable=True),
            sa.Column("expires_at", sa.BigInteger(), nullable=False),
            sa.Column("refresh_expires_at", sa.BigInteger(), nullable=True),
            sa.Column("revoked_at", sa.Text(), nullable=True),
            sa.Column("last_used_at", sa.Text(), nullable=True),
            sa.Column("created_at", sa.Text(), nullable=False),
        )
        op.create_index("idx_mcp_tokens_user", "mcp_tokens", ["user_id"])
        op.create_index("idx_mcp_tokens_grant", "mcp_tokens", ["grant_id"])

    if "mcp_audit" not in tables:
        op.create_table(
            "mcp_audit",
            sa.Column("id", sa.Text(), primary_key=True),
            sa.Column("user_id", sa.Text(), nullable=False),
            sa.Column("client_id", sa.Text(), nullable=False),
            sa.Column("resource_key", sa.Text(), nullable=False),
            sa.Column("vault_id", sa.Text(), nullable=True),
            sa.Column("tool", sa.Text(), nullable=False),
            sa.Column("path", sa.Text(), nullable=True),
            sa.Column("outcome", sa.Text(), nullable=False),
            sa.Column("latency_ms", sa.Integer(), nullable=False),
            sa.Column("ip", sa.Text(), nullable=True),
            sa.Column("created_at", sa.Text(), nullable=False),
        )
        op.create_index("idx_mcp_audit_user_time", "mcp_audit", ["user_id", "created_at"])
        op.create_index("idx_mcp_audit_resource_time", "mcp_audit", ["resource_key", "created_at"])


def downgrade() -> None:
    bind = op.get_bind()
    inspector = sa.inspect(bind)
    tables = set(inspector.get_table_names())

    if "mcp_audit" in tables:
        op.drop_index("idx_mcp_audit_resource_time", table_name="mcp_audit")
        op.drop_index("idx_mcp_audit_user_time", table_name="mcp_audit")
        op.drop_table("mcp_audit")

    if "mcp_tokens" in tables:
        op.drop_index("idx_mcp_tokens_grant", table_name="mcp_tokens")
        op.drop_index("idx_mcp_tokens_user", table_name="mcp_tokens")
        op.drop_table("mcp_tokens")

    if "wiki_vaults" in tables:
        op.drop_index("idx_wiki_vaults_user", table_name="wiki_vaults")
        op.drop_table("wiki_vaults")

    if "mcp_grants" in tables:
        cols = {col["name"] for col in inspector.get_columns("mcp_grants")}
        if "resource_key" in cols:
            op.drop_column("mcp_grants", "resource_key")
        if "vault_ids_json" in cols:
            op.drop_column("mcp_grants", "vault_ids_json")

    if "mcp_auth_codes" in tables:
        cols = {col["name"] for col in inspector.get_columns("mcp_auth_codes")}
        if "resource_key" in cols:
            op.drop_column("mcp_auth_codes", "resource_key")
        if "vault_ids_json" in cols:
            op.drop_column("mcp_auth_codes", "vault_ids_json")
