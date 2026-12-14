"""Add account-level synced model providers table (`user_model_providers`).

Revision ID: v1_7
Revises: v1_6
Create Date: 2026-12-10
"""

from __future__ import annotations

import sqlalchemy as sa
from alembic import op

from afield_control.infra.db import schema

revision = "v1_7"
down_revision = "v1_6"
branch_labels = None
depends_on = None


def upgrade() -> None:
    bind = op.get_bind()
    inspector = sa.inspect(bind)
    if "user_model_providers" not in set(inspector.get_table_names()):
        schema.user_model_providers.create(bind=bind, checkfirst=True)


def downgrade() -> None:
    bind = op.get_bind()
    inspector = sa.inspect(bind)
    if "user_model_providers" in set(inspector.get_table_names()):
        schema.user_model_providers.drop(bind=bind, checkfirst=True)
