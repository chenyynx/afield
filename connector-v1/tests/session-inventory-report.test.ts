import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  cap,
  type AapHandler,
  type AgentDescriptor,
  type AgentsWatchEvent,
  type CallOptions,
  type Session,
  type SessionsWatchEvent,
  type Snapshot,
  type WatchEvent,
} from "@afield/aap";
import { LocalRouter, Mesh, Router, mutates, service, z } from "meshcall";

import { ConnectorHost } from "../src/host/connector-host.js";
import type { ProbeBinary } from "../src/runtime/agents/agent-catalog.js";
import type { AgentHandlerFactory } from "../src/runtime/agents/agent-process.js";
import { StateDb } from "../src/storage/state-db.js";

const LOCAL_ADMIN = "afield.v1.LocalAdmin";
const SERVER = "https://afield.example.test";

function makeTempDir(t: test.TestContext, prefix: string): string {
  const dir = mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

async function waitFor<T>(fn: () => T | Promise<T>, what: string, timeoutMs = 5000): Promise<NonNullable<T>> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const value = await fn();
    if (value) return value as NonNullable<T>;
    await new Promise((r) => setTimeout(r, 20));
  }
  throw new Error(`timed out waiting for ${what}`);
}

const claudeProbe: ProbeBinary = async (programs) => {
  const hit = programs.includes("claude");
  return { path: hit ? "/usr/local/bin/claude" : undefined, version: hit ? "1.0.0" : null };
};

interface ControllableAgent {
  factory: AgentHandlerFactory;
  emitSessions: (ev: SessionsWatchEvent) => void;
  makeSession: (id: string, status: Session["status"], title?: string) => Session;
}

function createControllableAgent(cwd: string): ControllableAgent {
  const listeners = new Set<(ev: SessionsWatchEvent) => void>();
  const sessions = new Map<string, Session>();
  const sessionCaps = {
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
  const descriptor: AgentDescriptor = {
    id: "claude",
    title: "Claude Code",
    version: "1.0.0",
    protocol_version: "0.1",
    status: "ready",
    auth: { status: "authenticated", methods: [] },
    capabilities: {
      create_session: cap(true, true),
      get_sessions: cap(true, true),
      watch_sessions: cap(true, true),
      inspect_context: cap(true, true),
    },
  };

  const makeSession = (id: string, status: Session["status"], title = "Refactor push"): Session => ({
    id,
    agent: { id: "claude", title: "Claude Code" },
    cwd,
    title,
    status,
    created_at: "2026-12-10T00:00:00.000Z",
    updated_at: new Date().toISOString(),
    capabilities: sessionCaps,
    selections: [],
    commands: [],
    actions: [],
  });

  const emitSessions = (ev: SessionsWatchEvent) => {
    if (ev.type === "sessions_snapshot") {
      sessions.clear();
      for (const s of ev.sessions) sessions.set(s.id, s);
    } else if (ev.type === "session_upsert") {
      sessions.set(ev.session.id, ev.session);
    } else if (ev.type === "session_deleted") {
      sessions.delete(ev.session_id);
    }
    for (const fn of listeners) fn(ev);
  };

  const handler: AapHandler = {
    getAgents: async () => ({ agents: [descriptor] }),
    watchAgents: async function* (_params, ctx: CallOptions): AsyncIterable<AgentsWatchEvent> {
      yield { type: "agents_snapshot", agents: [descriptor] };
      await new Promise<void>((resolve) => {
        if (ctx.signal?.aborted) return resolve();
        ctx.signal?.addEventListener("abort", () => resolve(), { once: true });
      });
    },
    authenticate: async () => ({ status: "authenticated" }),
    inspectContext: async () => ({
      agent: { id: "claude", title: "Claude Code" },
      capabilities: sessionCaps,
      selections: [],
      commands: [],
    }),
    createSession: async (params) => {
      const s = makeSession("s_new", "idle", params.title ?? "New");
      sessions.set(s.id, s);
      return { session: s };
    },
    getSessions: async () => ({ sessions: [...sessions.values()] }),
    watchSessions: async function* (_params, ctx: CallOptions): AsyncIterable<SessionsWatchEvent> {
      const queue: SessionsWatchEvent[] = [];
      let wake: (() => void) | null = null;
      const push = (ev: SessionsWatchEvent) => {
        queue.push(ev);
        const w = wake;
        wake = null;
        w?.();
      };
      listeners.add(push);
      yield { type: "sessions_snapshot", sessions: [...sessions.values()] };
      try {
        while (!ctx.signal?.aborted) {
          if (queue.length > 0) {
            yield queue.shift()!;
            continue;
          }
          await new Promise<void>((resolve) => {
            if (ctx.signal?.aborted) return resolve();
            const onAbort = () => {
              wake = null;
              resolve();
            };
            ctx.signal?.addEventListener("abort", onAbort, { once: true });
            wake = () => {
              ctx.signal?.removeEventListener("abort", onAbort);
              resolve();
            };
          });
        }
      } finally {
        listeners.delete(push);
      }
    },
    getSession: async ({ session_id }) => {
      const s = sessions.get(session_id);
      if (!s) throw new Error(`missing ${session_id}`);
      return { session: s };
    },
    renameSession: async ({ session_id, title }) => {
      const s = { ...sessions.get(session_id)!, title };
      sessions.set(session_id, s);
      return { session: s };
    },
    deleteSession: async ({ session_id }) => {
      sessions.delete(session_id);
      return { ok: true };
    },
    forkSession: async () => {
      throw new Error("not supported");
    },
    rewindSession: async () => {
      throw new Error("not supported");
    },
    getSnapshot: async ({ session_id }): Promise<Snapshot> => ({
      session: sessions.get(session_id)!,
      epoch: "e1",
      load: { state: "ready" },
      turns: [],
      has_more: false,
      queued: [],
      interactions: [],
      slots: [],
    }),
    getTimeline: async () => ({ epoch: "e1", turns: [], has_more: false }),
    watchSession: async function* (): AsyncIterable<WatchEvent> {
      return;
    },
    send: async () => ({ outcome: "started", turn_id: "t1", item_id: "i1" }),
    cancelQueued: async () => ({ ok: true }),
    promoteQueued: async () => ({ outcome: "started", turn_id: "t2", item_id: "i2" }),
    interrupt: async () => ({ ok: true }),
    setSelections: async () => ({ selections: [] }),
    getCommands: async () => ({ commands: [] }),
    runCommand: async () => ({}),
    interact: async () => ({ resolved: true }),
    runSessionAction: async () => ({}),
    getSlots: async () => ({ slots: [] }),
    getSlot: async () => {
      throw new Error("no slots");
    },
    watchSlots: async function* () {
      return;
    },
    watchSlot: async function* () {
      return;
    },
  };

  const factory: AgentHandlerFactory = async () => ({
    handler,
    protocolVersion: 2,
    close: async () => undefined,
    onExit: () => () => undefined,
  });

  return { factory, emitSessions, makeSession };
}

function makeMockFetch(cloudRouterUrl: string): typeof fetch {
  let polls = 0;
  return (async (input: string | URL, init?: RequestInit) => {
    const url = new URL(String(input));
    const method = (init?.method ?? "GET").toUpperCase();
    const body = init?.body ? (JSON.parse(String(init.body)) as Record<string, unknown>) : undefined;
    const json = (status: number, data?: unknown) =>
      new Response(data === undefined ? null : JSON.stringify(data), {
        status,
        headers: { "content-type": "application/json" },
      });
    if (method === "POST" && url.pathname === "/auth/device/start") {
      return json(200, {
        device_code: "dc_1",
        user_code: "INV-1234",
        verification_uri: `${SERVER}/claim`,
        expires_in: 600,
        interval: 1,
        access_level: "full",
      });
    }
    if (method === "POST" && url.pathname === "/auth/device/poll") {
      polls += 1;
      return json(200, {
        access_token: `at_${polls}`,
        refresh_token: `rt_${polls}`,
        access_level: "full",
        expires_in: 3600,
        user: { id: "u_inv", email: "inv@example.test", display_name: "Inventory User" },
      });
    }
    if (method === "POST" && url.pathname === "/devices/register") {
      return json(200, {
        device: {
          id: body?.device_id,
          name: body?.name,
          platform: body?.platform,
          mode_hint: body?.mode_hint,
          connector_version: body?.connector_version,
        },
        device_secret: "sec_inv_1",
      });
    }
    if (method === "POST" && url.pathname === "/devices/router-token") {
      return json(200, {
        device_id: body?.device_id,
        principal: `device:${body?.device_id}`,
        tokens: [
          {
            router_id: "r1",
            router_url: cloudRouterUrl,
            token: "",
            token_id: "tok_1",
            expires_at: new Date(Date.now() + 3600_000).toISOString(),
          },
        ],
      });
    }
    if (method === "PATCH" && url.pathname.startsWith("/devices/")) {
      return json(200, { device: { id: url.pathname.split("/").pop() } });
    }
    return json(404, { detail: "no route" });
  }) as typeof fetch;
}

interface ReportItem {
  id: string;
  title: string;
  agent: string;
  cwd: string;
  status: string;
  unread: boolean;
  pinned: boolean;
  archived: boolean;
  hidden: boolean;
  sort_key?: string;
  updated_at: string;
}

interface ReceivedReport {
  device_id: string;
  mode: string;
  sessions: ReportItem[];
}

function startMockControl(received: ReceivedReport[]) {
  return (async () => {
    const cloudRouter = await LocalRouter.start({ port: 0 });
    @service("afield.v1.Control", { description: "Mock control plane for session inventory tests." })
    class MockControlService {
      @mutates({
        description: "Receive one device's session metadata index report.",
        idempotent: true,
        input: {
          device_id: z.string(),
          mode: z.enum(["replace", "upsert"]),
          sessions: z.array(
            z.object({
              id: z.string(),
              title: z.string(),
              agent: z.string(),
              cwd: z.string(),
              status: z.string(),
              unread: z.boolean(),
              pinned: z.boolean(),
              archived: z.boolean(),
              hidden: z.boolean(),
              sort_key: z.string().optional(),
              updated_at: z.string(),
            }),
          ),
          removed_session_ids: z.array(z.string()).optional(),
        },
        output: z.object({ stored: z.number(), removed: z.number() }),
      })
      async report_session_inventory(device_id: string, mode: string, sessions: ReportItem[]) {
        received.push({ device_id, mode, sessions });
        return { stored: sessions.length, removed: 0 };
      }
    }
    const controlMesh = new Mesh(cloudRouter);
    controlMesh.mount(new MockControlService());
    const serving = await controlMesh.startServing({ accessLog: false });
    return {
      cloudRouter,
      close: async () => {
        await serving.close({ drain: false }).catch(() => undefined);
        await controlMesh.close().catch(() => undefined);
        await cloudRouter.close().catch(() => undefined);
      },
    };
  })();
}

test("ConnectorHost reports its session inventory in normal mode, once on connect and again after a change", async (t) => {
  const received: ReceivedReport[] = [];
  const control = await startMockControl(received);
  t.after(() => control.close());

  const dir = makeTempDir(t, "afield-host-inventory-normal-");
  {
    const seedDb = new StateDb(dir);
    seedDb.upsertAgentConfig("claude", { enabled: true });
    seedDb.close();
  }
  const agent = createControllableAgent(dir);
  const host = new ConnectorHost({
    dataDir: dir,
    mode: "rpc",
    deviceName: "Office Mac",
    ccSwitchDir: path.join(dir, ".cc-switch"),
    agentHandlerFactory: agent.factory,
    hubOptions: { probeBinary: claudeProbe, tickIntervalMs: 0, turnEndRefreshDelayMs: 3_600_000 },
    fetchImpl: makeMockFetch(control.cloudRouter.url),
    defaultServerUrl: SERVER,
    enablePresence: false,
    notifyPushCooldownMs: 60_000,
    sessionInventoryDebounceMs: 30,
    buildRemoteMesh: () => new Mesh(control.cloudRouter),
  });
  const ready = await host.start();
  await using _stop = { [Symbol.asyncDispose]: () => host.stop() };

  await using admin = await Mesh.connect(new Router(ready.router_url), {
    token: ready.admin_token,
    retry: false,
  });
  await admin.unary(LOCAL_ADMIN, "login_start", { server_url: SERVER, access_level: "full" });
  await admin.unary(LOCAL_ADMIN, "login_poll", {});
  await admin.unary(LOCAL_ADMIN, "online", { mode: "normal" });
  const status = await admin.unary<Record<string, never>, { device_id: string }>(LOCAL_ADMIN, "status", {});
  await waitFor(
    async () => (await host.hub.getAgents({}, {})).agents.some((a) => a.id === "claude" && a.status === "ready"),
    "claude runtime running (normal)",
  );

  // The remote mesh coming up pushes the whole list once.
  await waitFor(() => received.length >= 1, "initial inventory report");
  assert.equal(received[0]!.device_id, status.device_id);
  assert.equal(received[0]!.mode, "replace");

  // A live session change is debounced into another full replace report that carries the session's metadata.
  const before = received.length;
  agent.emitSessions({
    type: "session_upsert",
    session: agent.makeSession("s_norm", "running", "Build release"),
  });
  const report = await waitFor(
    () => received.slice(before).find((r) => r.sessions.some((s) => s.id === "claude:s_norm")),
    "inventory report carrying the new session",
  );
  assert.equal(report.device_id, status.device_id);
  assert.equal(report.mode, "replace");
  const row = report.sessions.find((s) => s.id === "claude:s_norm")!;
  assert.equal(row.title, "Build release");
  assert.equal(row.agent, "claude");
  assert.equal(row.cwd, dir);
  assert.equal(row.status, "running");
  assert.equal(row.unread, false);
  assert.equal(row.pinned, false);
  assert.equal(typeof row.updated_at, "string");
});

test("ConnectorHost never reports session metadata in encrypted mode (redline)", async (t) => {
  const received: ReceivedReport[] = [];
  const control = await startMockControl(received);
  t.after(() => control.close());

  const dir = makeTempDir(t, "afield-host-inventory-enc-");
  {
    const seedDb = new StateDb(dir);
    seedDb.upsertAgentConfig("claude", { enabled: true });
    seedDb.close();
  }
  const agent = createControllableAgent(dir);
  const host = new ConnectorHost({
    dataDir: dir,
    mode: "rpc",
    deviceName: "Secret Laptop",
    ccSwitchDir: path.join(dir, ".cc-switch"),
    agentHandlerFactory: agent.factory,
    hubOptions: { probeBinary: claudeProbe, tickIntervalMs: 0, turnEndRefreshDelayMs: 3_600_000 },
    fetchImpl: makeMockFetch(control.cloudRouter.url),
    defaultServerUrl: SERVER,
    enablePresence: false,
    notifyPushCooldownMs: 0,
    sessionInventoryDebounceMs: 30,
    buildRemoteMesh: () => new Mesh(control.cloudRouter),
  });
  const ready = await host.start();
  await using _stop = { [Symbol.asyncDispose]: () => host.stop() };

  await using admin = await Mesh.connect(new Router(ready.router_url), {
    token: ready.admin_token,
    retry: false,
  });
  await admin.unary(LOCAL_ADMIN, "login_start", { server_url: SERVER, access_level: "full" });
  await admin.unary(LOCAL_ADMIN, "login_poll", {});
  await admin.unary(LOCAL_ADMIN, "online", { mode: "encrypted" });
  await waitFor(
    async () => (await host.hub.getAgents({}, {})).agents.some((a) => a.id === "claude" && a.status === "ready"),
    "claude runtime running (encrypted)",
  );
  agent.emitSessions({
    type: "session_upsert",
    session: agent.makeSession("s_top_secret", "running", "TOP SECRET TITLE"),
  });
  // The remote mesh is up (so the reporter would be able to reach the control plane), yet nothing may be sent.
  await waitFor(() => host.remoteConnected, "remote mesh online (encrypted)");
  agent.emitSessions({
    type: "session_upsert",
    session: agent.makeSession("s_top_secret_2", "waiting_interaction", "TOP SECRET TITLE 2"),
  });
  await new Promise((r) => setTimeout(r, 250));
  assert.equal(received.length, 0, "encrypted mode must never send session metadata to the control plane");
});
