import assert from "node:assert/strict";
import test from "node:test";

import { cap, type Session, type SessionCapabilities } from "@afield/aap";

import {
  MAX_SESSION_INVENTORY_ROWS,
  SessionInventoryReporter,
  mapSessionInventory,
  type SessionInventoryReport,
} from "../src/host/session-inventory-reporter.js";

const sessionCaps: SessionCapabilities = {
  send: cap(true, true),
  steer: cap(true, true),
  queue: cap(true, true),
  interrupt: cap(true, true),
  rename: cap(true, true),
  delete: cap(true, true),
  fork: cap(false, false, "not_supported"),
  rewind: cap(false, false, "not_supported"),
  set_selections: cap(true, true),
  run_command: cap(false, false, "not_supported"),
  input_image: cap(false, false, "not_supported"),
  input_audio: cap(false, false, "not_supported"),
  input_file: cap(false, false, "not_supported"),
};

function makeSession(id: string, overrides: Partial<Session> = {}): Session {
  return {
    id,
    agent: { id: "claude", title: "Claude Code" },
    title: `Title ${id}`,
    cwd: "/tmp/work",
    status: "idle",
    created_at: "2026-12-16T00:00:00.000Z",
    updated_at: "2026-12-16T00:00:01.000Z",
    capabilities: sessionCaps,
    selections: [],
    commands: [],
    actions: [],
    ...overrides,
  };
}

const sleep = (ms: number): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));

async function waitFor<T>(fn: () => T, what: string, timeoutMs = 2000): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const value = fn();
    if (value) return value;
    await sleep(5);
  }
  throw new Error(`timed out waiting for ${what}`);
}

test("mapSessionInventory maps the metadata fields and the afield/* overlay flags", () => {
  const rows = mapSessionInventory([
    makeSession("claude:s1", {
      title: "Refactor push",
      status: "waiting_interaction",
      updated_at: "2026-12-16T01:02:03.000Z",
      ext: {
        "afield/pinned": true,
        "afield/unread": true,
        "afield/archived": false,
        "afield/sort_key": "k-1",
      },
    }),
    makeSession("claude:s2", { title: "", cwd: undefined, agent: { id: "codex" } }),
  ]);

  assert.equal(rows.length, 2);
  assert.deepEqual(rows[0], {
    id: "claude:s1",
    title: "Refactor push",
    agent: "claude",
    cwd: "/tmp/work",
    status: "waiting_interaction",
    unread: true,
    pinned: true,
    archived: false,
    hidden: false,
    sort_key: "k-1",
    updated_at: "2026-12-16T01:02:03.000Z",
  });
  // A missing title falls back to the id; missing cwd/ext stay empty / false; no sort_key without one.
  assert.deepEqual(rows[1], {
    id: "claude:s2",
    title: "claude:s2",
    agent: "codex",
    cwd: "",
    status: "idle",
    unread: false,
    pinned: false,
    archived: false,
    hidden: false,
    updated_at: "2026-12-16T00:00:01.000Z",
  });
  assert.equal("sort_key" in rows[1]!, false);
});

test("mapSessionInventory caps the row list", () => {
  const sessions = Array.from({ length: 5 }, (_, index) => makeSession(`claude:s${index}`));
  assert.equal(mapSessionInventory(sessions, 3).length, 3);
  assert.equal(mapSessionInventory(sessions, MAX_SESSION_INVENTORY_ROWS).length, 5);
  assert.equal(mapSessionInventory(sessions, 0).length, 5, "a non-positive cap falls back to the default");
});

test("a burst of requests is trailing-debounced into one replace report", async () => {
  const reported: SessionInventoryReport[] = [];
  const reporter = new SessionInventoryReporter({
    getDeviceId: () => "dev-1",
    isEnabled: () => true,
    getSessions: async () => [makeSession("claude:s1")],
    sendReport: async (payload) => {
      reported.push(payload);
    },
    debounceMs: 25,
  });
  try {
    reporter.requestReport();
    reporter.requestReport();
    reporter.requestReport();
    await sleep(5);
    assert.equal(reported.length, 0, "nothing is sent before the debounce elapses");
    await waitFor(() => reported.length === 1, "debounced report");
    assert.equal(reported[0]!.device_id, "dev-1");
    assert.equal(reported[0]!.mode, "replace");
    assert.deepEqual(
      reported[0]!.sessions.map((s) => s.id),
      ["claude:s1"],
    );
    await sleep(40);
    assert.equal(reported.length, 1, "a single report for the burst");
  } finally {
    reporter.dispose();
  }
});

test("a change during an in-flight report is merged into exactly one follow-up report", async () => {
  let version = 1;
  let sends = 0;
  let release: (() => void) | null = null;
  const reported: SessionInventoryReport[] = [];
  const reporter = new SessionInventoryReporter({
    getDeviceId: () => "dev-1",
    isEnabled: () => true,
    getSessions: async () => [makeSession(`claude:s${version}`)],
    sendReport: async (payload) => {
      sends += 1;
      await new Promise<void>((resolve) => {
        release = resolve;
      });
      reported.push(payload);
    },
    debounceMs: 1,
  });
  try {
    const first = reporter.reportNow();
    await waitFor(() => sends === 1, "first report in flight");
    assert.equal(reported.length, 0);

    // Several changes arrive while the first report is still in flight.
    version = 2;
    reporter.requestReport();
    reporter.requestReport();
    reporter.requestReport();
    assert.equal(sends, 1, "no concurrent report while one is in flight");

    release!();
    await first;
    await waitFor(() => sends === 2, "follow-up report after the in-flight one");
    assert.deepEqual(
      reported[0]!.sessions.map((s) => s.id),
      ["claude:s1"],
    );
    release!();
    await waitFor(() => reported.length === 2, "follow-up report settled");
    assert.deepEqual(
      reported[1]!.sessions.map((s) => s.id),
      ["claude:s2"],
    );
    await sleep(20);
    assert.equal(sends, 2, "the coalesced changes produced exactly one follow-up");
  } finally {
    reporter.dispose();
  }
});

test("the gate keeps scheduling, sending and re-checking (disabled never reports)", async () => {
  let enabled = false;
  let sessions = 0;
  const reported: SessionInventoryReport[] = [];
  const reporter = new SessionInventoryReporter({
    getDeviceId: () => "dev-1",
    isEnabled: () => enabled,
    getSessions: async () => {
      sessions += 1;
      return [makeSession("claude:s1")];
    },
    sendReport: async (payload) => {
      reported.push(payload);
    },
    debounceMs: 10,
  });
  try {
    reporter.requestReport();
    await reporter.reportNow();
    await sleep(25);
    assert.equal(reported.length, 0, "a disabled gate never reports");
    assert.equal(sessions, 0);

    // Enabled when scheduled, disabled before the timer fires.
    enabled = true;
    reporter.requestReport(15);
    enabled = false;
    await sleep(40);
    assert.equal(reported.length, 0);

    // Disabled while the session read is in flight: nothing is sent.
    enabled = true;
    const slow = new SessionInventoryReporter({
      getDeviceId: () => "dev-1",
      isEnabled: () => enabled,
      getSessions: async () => {
        enabled = false;
        return [makeSession("claude:s1")];
      },
      sendReport: async (payload) => {
        reported.push(payload);
      },
      debounceMs: 1,
    });
    try {
      await slow.reportNow();
    } finally {
      slow.dispose();
    }
    assert.equal(reported.length, 0, "disabled before send never sends");
  } finally {
    reporter.dispose();
  }
});

test("a failed report is reported through onError and does not throw or stop later reports", async () => {
  const errors: unknown[] = [];
  let attempts = 0;
  const reporter = new SessionInventoryReporter({
    getDeviceId: () => "dev-1",
    isEnabled: () => true,
    getSessions: async () => {
      attempts += 1;
      return [makeSession("claude:s1")];
    },
    sendReport: async () => {
      if (attempts === 1) throw new Error("boom 500");
    },
    onError: (error) => errors.push(error),
    debounceMs: 1,
  });
  try {
    await reporter.reportNow();
    assert.equal(errors.length, 1);
    assert.match(String(errors[0]), /boom 500/);
    await reporter.reportNow();
    assert.equal(errors.length, 1, "the second report succeeds");
    assert.equal(attempts, 2);
  } finally {
    reporter.dispose();
  }
});

test("method-not-found is logged once and is not an error", async () => {
  let missingLogged = 0;
  const errors: unknown[] = [];
  class MethodMissing extends Error {}
  const reporter = new SessionInventoryReporter({
    getDeviceId: () => "dev-1",
    isEnabled: () => true,
    getSessions: async () => [makeSession("claude:s1")],
    sendReport: async () => {
      throw new MethodMissing("method not found");
    },
    isMethodNotFound: (error) => error instanceof MethodMissing,
    onMethodMissing: () => {
      missingLogged += 1;
    },
    onError: (error) => errors.push(error),
    debounceMs: 1,
  });
  try {
    await reporter.reportNow();
    await reporter.reportNow();
    await reporter.reportNow();
    assert.equal(missingLogged, 1, "an old control plane is reported once, not per report");
    assert.equal(errors.length, 0);
  } finally {
    reporter.dispose();
  }
});

test("dispose and cancelPending drop pending work without sending", async () => {
  const reported: SessionInventoryReport[] = [];
  let release: (() => void) | null = null;
  const reporter = new SessionInventoryReporter({
    getDeviceId: () => "dev-1",
    isEnabled: () => true,
    getSessions: async () => [makeSession("claude:s1")],
    sendReport: async (payload) => {
      await new Promise<void>((resolve) => {
        release = resolve;
      });
      reported.push(payload);
    },
    debounceMs: 15,
  });

  reporter.requestReport();
  assert.equal(reporter.busy, true);
  reporter.cancelPending();
  assert.equal(reporter.busy, false);
  await sleep(35);
  assert.equal(reported.length, 0, "cancelPending drops the pending debounce");

  // A report that is already in flight is not aborted, but nothing new is scheduled after dispose.
  const inFlight = reporter.reportNow();
  await waitFor(() => release !== null, "in-flight report waiting");
  reporter.requestReport();
  reporter.dispose();
  release!();
  await inFlight;
  await sleep(25);

  reporter.requestReport(0);
  await reporter.reportNow();
  assert.equal(reported.length, 1, "only the already in-flight report was delivered");
  assert.equal(reporter.busy, false);
});
