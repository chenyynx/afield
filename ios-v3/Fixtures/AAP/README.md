# AAP test fixtures (iOS M1)

Real `aap.v1.*` responses captured from the Afield renamed cloud stack (2026-12-14, connector device `8f9b5674-c776-4525-92a6-661d44670510`, agent `claude`), for AfieldClientCore / AAP → V2 mapping golden tests. Contains no credentials.

- `agents_claude.json` — `aap.v1.Agents/get_agents` response
- `snapshot_idle.json` — completed conversation snapshot (`get_snapshot`, include_commands)
- `snapshot_plan_stream_snapshot.json` — first `watch` snapshot for a plan-mode session
- `snapshot_plan_approval.json` — snapshot captured while `plan_approval` interaction and `document` plan slot were pending (responded with `approve_accept_edits` afterwards)

Re-capture script: `/data/afield-cloud/m1-capture-fixtures.mjs`. These files are intentionally outside the app source directory (`ios-v3/Afield/`) so they are not bundled into the app target.
