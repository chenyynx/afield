# AfieldData

Standalone Swift package for the Afield Agent Protocol (AAP v0.1) → v2 client
model data layer. It has no SwiftUI/UIKit dependency so `swift test` runs on
macOS CI without compiling the app target.

## Contents

- `Sources/AfieldData/AAP/` — full Codable wire DTOs (`AapSnapshot`,
  `AapSession`, `AapTurn`, `AapTimelineItem`, `AapInteraction`, `AapSlotSummary`,
  `AapSlotSnapshot`, `AapTimelineSlice`, `AapWatchEvent`, `AapCommand`, ...).
  Lossless leaf types that already exist in `AfieldClientCore` (`AAPSelection`,
  `AAPUsageSummary`, `AAPCapabilityState`, `AAPContentPart`, `AAPLoadState`,
  `AAPQueuedMessage`, `AAPFormField` / `AAPSelectChoice` / `AAPChecklistEntry`, ...) are reused.
- `Sources/AfieldData/Models/` — the canonical v2 client model definitions
  (`V2SessionMeta`, `V2SessionSnapshot`, `V2TimelineItem`, `V2Approval`,
  `V2RuntimeNotice`, `V2RuntimeCapabilitySnapshot`, `V2RuntimeState`,
  `V2ContextUsage`, `V2Project`, `ProjectWorkspacePath`, the shared
  `JSONValue`, ...) that the mapper targets.
  The app layer aliases these types (`V2SharedModelAliases.swift`) instead of
  keeping duplicate definitions, so decoding, mapping and presentation share
  one model.
- `Sources/AfieldData/Mapping/AapSnapshotMapper.swift` — deterministic
  snapshot/session/interaction/slot/capability/usage mapping (also
  `mapAgentCapabilities` for `aap.v1.Agents/inspect_context`).
- `Sources/AfieldData/Mapping/AapDashboardMapper.swift` — v1 session/project
  list and cwd → persistent project mapping (worktree folding, hidden/archived
  filtering, project counts/last activity).
- `Sources/AfieldData/Diagnostics/` — `afield.v1.Logs` device log source
  (`LogsClientDeviceLogsSource`), paging/live model (`DeviceLogsModel`), and
  `DeviceLogEntry` formatting. The local `ClientDiagnosticsLog` stays in the
  app; device logs are read explicitly over the device tunnel.
- `Sources/AfieldData/Cache/` — `AapOfflineSnapshotCache` (actor): the
  scope-local owner of raw AAP conversation snapshots in
  `AfieldClientCore.LocalCache.forScope(serverURL:accountID:)`. Saves raw
  snapshot JSON (`get_snapshot` / watch `snapshot` frames, or a re-encoded
  bridge state after watch upserts/history merges), looks up by device or
  session id, maps cached snapshots through `AapSnapshotMapper` into
  `AapOfflineSnapshot` restore seeds, and handles retention, usage, prune,
  delete and protected clear.
- `Sources/AfieldData/Transport/` — AAP read transport
  (`AapSessionTransport`, `AapsClientSessionBackend`) and pure client reducer
  (`AapSessionViewState`); write actions (`AapSessionActions`, including the
  v3 client's `sessions.delete` call) and `AapInteractionInputCodec`
  converting the frozen v2 notice payload back to AAP interact input shapes
  (`encodeForInteract`: schema-driven when the bridge still holds the
  interaction, a schema-less `answers` flatten when it does not — the answer
  is sent either way and the server's atomic gate answers
  `interaction_closed`); `AapSessionLiveAdapter` turning snapshots, watch
  frames and history slices into the synthetic v2 events/pages the frozen
  repository consumes (a watch `snapshot` becomes one `timeline.snapshot`
  event: the projection replaces the window with its rows and, with
  `preserveOlder`, carries over the rows it held below the snapshot's first
  row — `AapSnapshotOlderRows` is that rule), plus `AapSelectionIDCodec` and
  `mapSelectionCatalogs` (`model + effort` composite selection ids).
- `Sources/AfieldData/Dashboard/DashboardV1SessionCache.swift` — pure
  cross-device state behind the v1 dashboard: `SessionMerger` per-device merge
  state (v3 rules: `ok` replaces that device's slice, `offline`/`timeout`/
  `error` keep it as stale, `encrypted` never wipes a tunnel slice), raw AAP
  sessions/project records, direct/Control-plane/watch updates, offline-cache
  seeding (rows start offline + stale) and mapped `V2SessionMeta`/`V2Project`
  output — per device and merged across devices in the v3 global order
  (pinned → `updated_at` DESC → `device_id` → `id`).
- `Tests/AfieldDataTests/` — golden tests over the real captured fixtures in
  `ios-v1/Fixtures/AAP/` (loaded relative to the test source via `#filePath`;
  no fixture copy is kept in the package), device-log paging/live tests,
  transport/reducer/action tests, dashboard session/project cache tests,
  agent inspect/catalog mapping tests, and a raw snapshot → LocalCache →
  mapper roundtrip test.

## Mapping decisions

- Dashboard sessions are a projection of the per-device merge state, never an
  "authoritative empty list": one device's read only replaces that device's
  slice (rule vectors in `contracts/afield-v1/session-merge-vectors.json`), so
  an offline or failed device keeps its cached rows as stale.
- `orderSeq = turn.seq * 1_000_000 + item.seq`, so row order is deterministic
  and incremental item upserts keep stable positions.
- AAP snapshots are whole-item idempotent overwrites: mapped rows carry
  `revision = 1`, `updatedSeq = orderSeq`, and a stable content hash.
- `Session.status`: `idle | running | waiting_interaction | error` maps to
  `V2RuntimeStatus`; `waiting_interaction` becomes `waitingApproval` when a
  `permission` / `plan_approval` interaction is pending, otherwise `waiting`.
  The runtime state also follows upstream v3's error shapes
  (`web-v3/lib/aap/timeline-adapter.ts:599-615`): `load.state == "failed"`
  reads as error regardless of the session status, and a session that is not
  running/waiting whose last turn ended with `status == "error"` reads as
  error too (adapters reset `session.status` to idle when a turn stops).
- Watch snapshots replace the range they cover (v3 `aap-chat-controller.ts`
  `applySnapshot`): rows the snapshot no longer carries inside its range are
  deletions, while rows the reader already held below the snapshot's first
  row stay on a same-epoch reconnect (`preserveOlder`). A new epoch is an
  authoritative reset: the snapshot replaces the whole view and carries
  nothing across (no client `session.refetch_required` on epoch change).
- Page bounds follow upstream v3 (`web-v3/lib/mesh/device-tunnel.ts:133-136`):
  opening snapshot and watch `max_turns` 12, history page 10 (capped at 25),
  slot snapshot 10; the v2 "latest page" read is a snapshot bounded by the
  requested page size instead of ignoring it.
- Timeline mapping: `user`/`message` → `V2MessageContent`; `thinking` →
  `V2ReasoningContent`; `tool` → v2 tool kinds (`execute`→`command`,
  `edit|write|delete`→`file_change`, `fetch`→`web_search`, `mcp`→`mcp`, other →
  `tool_call`) plus a unified diff synthesized from AAP `diffs`; `slot_ref` and
  non-compaction `notice` → marker rows; `custom:*` → unknown rows.
- Compact notices map to the v2 `compact` marker kind.
- Interactions map to `V2RuntimeNotice` for all roles and to `V2Approval` for
  `permission` / `plan_approval`. Role → `interactionType`: `permission` /
  `plan_approval` → `approval`, `question` → `input_request`,
  `external_action` → `confirmation`.
  - `question` form fields become the v2 `inputRequest` uiSchema consumed by
    the existing QuestionCard.
  - `text_input` / non-question `form` actions become JSON schemas consumed by
    `NoticeActionForm`.
  - Plan document text comes from `slotDocuments[slot_id]` (from `get_slot`)
    when supplied, else the interaction summary.
- Capability ids follow M0 §5.2 plus the direct session keys:
  `send`→`session.send_message`, `steer`→`session.steer` (with derived
  `parameters.attachments`), `queue`, `interrupt`, `rename`, `delete`, `fork`,
  `rewind`, `set_selections` → `session.*`, `run_command`→`session.commands`,
  `input_file`/`input_image`/`input_audio` → `runtime.attachment`,
  `usage`→`session.context_usage`, model/mode selections → `catalog.model` /
  `catalog.permission`.
- `Session.usage` → `V2ContextUsage` summary (used/limit; model from the model
  selection); the raw usage also rides in `V2RuntimeState.metadata["usage"]`.
- SubAgent slots (`role == "subagent" | "task"`):
  - running / waiting slots map to synthetic `agent_call` tool items in
    `activeAgents` / `V2ActiveAgentCard`, ordered at the dispatch call named by
    `ext["claude/dispatch_item_id"]` (or the wire `parent_item_id` for adapters
    that still send it);
  - terminal slots (completed / failed / cancelled) map to settled `agent_call`
    rows in the timeline (`mapSettledSlotItems`), so a finished subagent keeps
    its real outcome and summary instead of vanishing. The row is placed in the
    band of the turn that dispatched it; a slot whose dispatch call and parent
    turn are both outside the loaded window produces no row until that page is
    loaded (parking it after the window put finished subagents below the newest
    messages);
  - the dispatch call is a link (`content.dispatchItemId`), never a parent:
    `ext["claude/dispatch_item_id"]`, or the wire `parent_item_id` some
    adapters send (it is the dispatch tool call's item id — upstream v3
    attaches the slot to the tool item with that id,
    `web-v3/lib/aap/timeline-adapter.ts:439`);
  - a settled row is nested (`content.parentItemId`) only for
    `ext["claude/parent_slot_id"]` (a slot id). A running card never names a
    parent — the client keeps only top-level cards in its live sidecar, so a
    nested one would vanish while it works — and carries the link as
    `content.parentSlotId` instead;
  - a running slot row carries `content.agents[slotID] = {taskId, status:
    "running", subagentType?}`, the live-task map the stop control reads
    (`taskId` is the slot id, which is what `interrupt(slotID:)` takes);
- Question tools keep the adapter's structured output under `content.output`
  (`{questions, answers}` / `{questions, declined}`); `QuestionAnsweredModel`
  reads the answers there and renders a declined question without answers.
- Tool line statistics are tri-state on the wire
  (`ext["afield/line_stat"]`: `counted` / `skipped` / `uncounted`); `counted`
  becomes `content.lineStat` with `addedLineCount` / `removedLineCount`, the
  other two become the verdict `content.lineStat = {skipped: true}` /
  `{uncounted: true}` (a `counted` state missing a number counts as
  `uncounted`), and the raw state stays in `content.lineStatState`. The verdict
  is what stops the Code page from prefix-counting the row's pseudo diff.
- Ordering hints `ext["afield/native_message_id"]`,
  `ext["afield/content_block_index"]`, `ext["afield/content_block_index_source"]`
  ride `source.ext` verbatim. They are not promoted into `source` yet:
  `nativeMessageId` is the Code page's message group key, so writing it would
  merge the rows of one API message into a single unit before block order is
  applied.
- Session `ext["afield/per_task_stop_affordance"]` becomes the
  `session.subagent_control` capability; an absent flag declares no capability.
- Reloaded turns may be `interrupted` (terminal, `completedAt` from
  `ended_at`); a stored subagent turn can be `error` without an error object.

## Test

```bash
cd ios-v1/Packages/AfieldData && swift test
```
