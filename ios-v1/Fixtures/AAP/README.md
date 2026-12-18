# AAP test fixtures (iOS M1)

Real `aap.v1.*` responses captured from the Afield renamed cloud stack (2026-12-14, connector device `8f9b5674-c776-4525-92a6-661d44670510`, agent `claude`), for AfieldClientCore / AAP → V2 mapping golden tests. Contains no credentials.

- `agents_claude.json` — `aap.v1.Agents/get_agents` response
- `snapshot_idle.json` — completed conversation snapshot (`get_snapshot`, include_commands)
- `snapshot_plan_stream_snapshot.json` — first `watch` snapshot for a plan-mode session
- `snapshot_plan_approval.json` — snapshot captured while `plan_approval` interaction and `document` plan slot were pending (responded with `approve_accept_edits` afterwards)
- `snapshot_turn_end_codex_error.json` — Codex adapter (`agent.id: codex`) snapshot with a completed turn followed by a failed turn (`turn.status: error`, the running command settled `failed`); M2 #17 non-Claude turn-end fixture
- `snapshot_turn_end_codex_interrupted.json` — Codex adapter snapshot with a completed turn followed by an interrupted turn; M2 #17 non-Claude turn-end fixture

Re-capture script for the Claude cloud captures: `/data/afield-cloud/m1-capture-fixtures.mjs` (writes into this directory). The two Codex fixtures are produced by running the protocol repo's real `adapters/codex` build against its in-memory `FakeRpc` (no model, no network: `turn/started` → `item/started|completed` → `turn/completed` with `failed` / `interrupted`); they are not cloud captures and contain no transcript text beyond the synthetic prompts. These files are intentionally outside the app source directory (`ios-v1/Afield/`) so they are not bundled into the app target.
