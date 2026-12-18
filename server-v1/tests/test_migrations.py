"""Verify Alembic v1_1 initial migration upgrades and downgrades cleanly."""

from __future__ import annotations

from pathlib import Path

from alembic import command
from alembic.config import Config
from sqlalchemy import create_engine, inspect, text

from afield_control.infra.db.schema import metadata

SERVER_ROOT = Path(__file__).resolve().parents[1]


def test_alembic_v1_1_upgrade_and_downgrade(tmp_path: Path) -> None:
    db_file = tmp_path / "alembic_test.sqlite"
    sync_engine = create_engine(f"sqlite:///{db_file}")

    cfg = Config(str(SERVER_ROOT / "alembic.ini"))
    cfg.set_main_option("script_location", str(SERVER_ROOT / "migrations"))

    with sync_engine.connect() as conn:
        cfg.attributes["connection"] = conn
        command.upgrade(cfg, "head")
        tables_after_up = set(inspect(conn).get_table_names()) - {"alembic_version"}
        assert tables_after_up == set(metadata.tables.keys())

        command.downgrade(cfg, "base")
        tables_after_down = set(inspect(conn).get_table_names()) - {"alembic_version"}
        assert tables_after_down == set()

        command.upgrade(cfg, "head")
        tables_re_up = set(inspect(conn).get_table_names()) - {"alembic_version"}
        assert tables_re_up == set(metadata.tables.keys())

        # Incremental v1_1 -> v1_2 -> v1_1 -> head check (verifies idempotent indexes & rollup table).
        command.downgrade(cfg, "v1_1")
        tables_v1_1 = set(inspect(conn).get_table_names()) - {"alembic_version"}
        assert "analytics_daily_rollups" not in tables_v1_1

        command.upgrade(cfg, "v1_2")
        tables_v1_2 = set(inspect(conn).get_table_names()) - {"alembic_version"}
        assert "analytics_daily_rollups" in tables_v1_2
        sqlite_indexes = {
            row[0]
            for row in conn.execute(
                text("SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='users'")
            ).all()
        }
        assert "idx_users_created_at" in sqlite_indexes
        assert "idx_users_lower_email" in sqlite_indexes
        assert "idx_users_lower_display_name" in sqlite_indexes

        # Incremental v1_3 -> v1_4 -> v1_3 -> head check (user plan & entitlements persistence).
        command.upgrade(cfg, "v1_3")
        user_cols_v1_3 = {col["name"] for col in inspect(conn).get_columns("users")}
        assert "plan" not in user_cols_v1_3
        assert "entitlements_json" not in user_cols_v1_3
        assert "entitlements_synced_at" not in user_cols_v1_3

        command.upgrade(cfg, "v1_4")
        user_cols_v1_4 = {col["name"] for col in inspect(conn).get_columns("users")}
        assert {"plan", "entitlements_json", "entitlements_synced_at"} <= user_cols_v1_4

        command.downgrade(cfg, "v1_3")
        user_cols_after_down = {col["name"] for col in inspect(conn).get_columns("users")}
        assert "entitlements_json" not in user_cols_after_down

        command.upgrade(cfg, "head")
        user_cols_head = {col["name"] for col in inspect(conn).get_columns("users")}
        assert {"plan", "entitlements_json", "entitlements_synced_at"} <= user_cols_head

        # Incremental v1_4 -> v1_5 -> v1_4 -> head check (device indicator color persistence).
        command.downgrade(cfg, "v1_4")
        dev_cols_v1_4 = {col["name"] for col in inspect(conn).get_columns("devices")}
        assert "color" not in dev_cols_v1_4

        command.upgrade(cfg, "v1_5")
        dev_cols_v1_5 = {col["name"] for col in inspect(conn).get_columns("devices")}
        assert "color" in dev_cols_v1_5

        command.downgrade(cfg, "v1_4")
        assert "color" not in {col["name"] for col in inspect(conn).get_columns("devices")}

        command.upgrade(cfg, "head")
        assert "color" in {col["name"] for col in inspect(conn).get_columns("devices")}

        # Incremental v1_6 -> v1_7 -> v1_6 -> head check (user_model_providers table).
        command.downgrade(cfg, "v1_6")
        assert "user_model_providers" not in set(inspect(conn).get_table_names())

        command.upgrade(cfg, "v1_7")
        assert "user_model_providers" in set(inspect(conn).get_table_names())
        prov_cols = {col["name"] for col in inspect(conn).get_columns("user_model_providers")}
        assert {"user_id", "provider_id", "encrypted", "deleted", "api_key_enc", "nonce", "ciphertext"} <= prov_cols

        command.downgrade(cfg, "v1_6")
        assert "user_model_providers" not in set(inspect(conn).get_table_names())

        command.upgrade(cfg, "head")
        assert "user_model_providers" in set(inspect(conn).get_table_names())

        # Incremental v1_7 -> v1_8 -> v1_7 -> head check (v2 multi-protocol providers & Tokens model overrides).
        command.downgrade(cfg, "v1_7")
        prov_cols_v1_7 = {col["name"] for col in inspect(conn).get_columns("user_model_providers")}
        tok_cols_v1_7 = {col["name"] for col in inspect(conn).get_columns("assistant_tokens_connections")}
        assert "endpoints_json" not in prov_cols_v1_7
        assert "models_meta_json" not in prov_cols_v1_7
        assert "model_overrides_json" not in tok_cols_v1_7

        command.upgrade(cfg, "v1_8")
        prov_cols_v1_8 = {col["name"] for col in inspect(conn).get_columns("user_model_providers")}
        tok_cols_v1_8 = {col["name"] for col in inspect(conn).get_columns("assistant_tokens_connections")}
        assert {
            "schema_version",
            "model_mode",
            "endpoints_json",
            "models_meta_json",
            "models_fetched_at",
        } <= prov_cols_v1_8
        assert "model_overrides_json" in tok_cols_v1_8

        command.downgrade(cfg, "v1_7")
        assert "endpoints_json" not in {col["name"] for col in inspect(conn).get_columns("user_model_providers")}
        assert "model_overrides_json" not in {
            col["name"] for col in inspect(conn).get_columns("assistant_tokens_connections")
        }

        command.upgrade(cfg, "head")
        assert "endpoints_json" in {col["name"] for col in inspect(conn).get_columns("user_model_providers")}
        assert "model_overrides_json" in {
            col["name"] for col in inspect(conn).get_columns("assistant_tokens_connections")
        }

        # Incremental v1_8 -> v1_9 -> v1_8 -> head check (device_shares & device_share_invites).
        command.downgrade(cfg, "v1_8")
        tables_v1_8 = set(inspect(conn).get_table_names())
        assert "device_shares" not in tables_v1_8
        assert "device_share_invites" not in tables_v1_8

        command.upgrade(cfg, "v1_9")
        tables_v1_9 = set(inspect(conn).get_table_names())
        assert {"device_shares", "device_share_invites"} <= tables_v1_9

        command.downgrade(cfg, "v1_8")
        assert "device_shares" not in set(inspect(conn).get_table_names())

        command.upgrade(cfg, "head")
        assert {"device_shares", "device_share_invites"} <= set(inspect(conn).get_table_names())

        # Incremental v1_9 -> v1_10 -> v1_9 -> head check (wiki vaults, mcp tokens/audit, grant selectors).
        command.downgrade(cfg, "v1_9")
        tables_v1_9 = set(inspect(conn).get_table_names())
        assert "wiki_vaults" not in tables_v1_9
        assert "mcp_tokens" not in tables_v1_9
        assert "mcp_audit" not in tables_v1_9
        grant_cols_v1_9 = {col["name"] for col in inspect(conn).get_columns("mcp_grants")}
        assert "vault_ids_json" not in grant_cols_v1_9
        assert "resource_key" not in grant_cols_v1_9

        command.upgrade(cfg, "v1_10")
        tables_v1_10 = set(inspect(conn).get_table_names())
        assert {"wiki_vaults", "mcp_tokens", "mcp_audit"} <= tables_v1_10
        grant_cols_v1_10 = {col["name"] for col in inspect(conn).get_columns("mcp_grants")}
        assert {"vault_ids_json", "resource_key"} <= grant_cols_v1_10
        code_cols_v1_10 = {col["name"] for col in inspect(conn).get_columns("mcp_auth_codes")}
        assert {"vault_ids_json", "resource_key"} <= code_cols_v1_10

        command.downgrade(cfg, "v1_9")
        tables_after_v1_10_down = set(inspect(conn).get_table_names())
        assert "wiki_vaults" not in tables_after_v1_10_down
        assert "vault_ids_json" not in {
            col["name"] for col in inspect(conn).get_columns("mcp_grants")
        }

        command.upgrade(cfg, "head")
        assert {"wiki_vaults", "mcp_tokens", "mcp_audit"} <= set(inspect(conn).get_table_names())

    sync_engine.dispose()
