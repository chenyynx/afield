import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { LocalRouter, Mesh, MeshCallError, contractWarnings, type DuplexChannel, type RpcContext } from "meshcall";

import type { CallerIdentity } from "../src/common/caller.js";
import { DeviceService } from "../src/services/device-service.js";
import {
  PhoneBridgeManager,
  resolvePhoneBridgeEnv,
  type PhoneBridgeManagerOptions,
} from "../src/phone/bridge-manager.js";
import type {
  ConnectorToPhoneFrame,
  PhoneAttachRequest,
  PhoneToConnectorFrame,
} from "../src/phone/phone-frames.js";
import { StateDb } from "../src/storage/state-db.js";

const INSTANCE_ID = "phone-bridge-test-1";
const HELLO: PhoneToConnectorFrame = {
  type: "hello",
  deviceId: "iphone-test",
  name: "Test iPhone",
  appVersion: "1.0",
  bridgeVersion: "1",
};

function makeTempDir(t: test.TestContext): string {
  const dir = mkdtempSync(path.join(os.tmpdir(), "afield-phone-bridge-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

const delay = (ms: number): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));

async function waitUntil(check: () => boolean, label: string, timeoutMs = 3000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (check()) return;
    if (Date.now() >= deadline) throw new Error(`Timed out waiting for ${label}`);
    await delay(5);
  }
}

class FakePhoneChannel implements DuplexChannel<PhoneToConnectorFrame, ConnectorToPhoneFrame> {
  readonly sent: ConnectorToPhoneFrame[] = [];
  private readonly queue: PhoneToConnectorFrame[] = [];
  private readonly waiters: Array<(result: IteratorResult<PhoneToConnectorFrame>) => void> = [];
  private closed = false;

  push(frame: PhoneToConnectorFrame): void {
    if (this.closed) return;
    const waiter = this.waiters.shift();
    if (waiter) waiter({ value: frame, done: false });
    else this.queue.push(frame);
  }

  end(): void {
    this.closed = true;
    for (const waiter of this.waiters.splice(0)) {
      waiter({ value: undefined as unknown as PhoneToConnectorFrame, done: true });
    }
  }

  async send(frame: ConnectorToPhoneFrame): Promise<void> {
    this.sent.push(frame);
  }

  async closeSend(): Promise<void> {
    // The manager never half-closes the output itself.
  }

  [Symbol.asyncIterator](): AsyncIterator<PhoneToConnectorFrame> {
    return {
      next: () => {
        if (this.queue.length > 0) {
          return Promise.resolve({ value: this.queue.shift()!, done: false });
        }
        if (this.closed) {
          return Promise.resolve({ value: undefined as unknown as PhoneToConnectorFrame, done: true });
        }
        return new Promise((resolve) => this.waiters.push(resolve));
      },
    };
  }
}

function connectLocal(port: number): Promise<net.Socket> {
  return new Promise((resolve, reject) => {
    const socket = net.connect({ host: "127.0.0.1", port });
    socket.once("connect", () => resolve(socket));
    socket.once("error", reject);
  });
}

function collectSocket(socket: net.Socket): { data: () => Buffer; whenLength: (n: number) => Promise<Buffer>; whenClosed: () => Promise<void> } {
  const chunks: Buffer[] = [];
  let ended = false;
  let notify: (() => void) | null = null;
  const wake = (): void => {
    const fn = notify;
    notify = null;
    fn?.();
  };
  socket.on("data", (chunk: Buffer) => {
    chunks.push(chunk);
    wake();
  });
  socket.on("end", () => {
    ended = true;
    wake();
  });
  socket.on("close", () => {
    ended = true;
    wake();
  });
  const data = (): Buffer => Buffer.concat(chunks);
  const wait = (): Promise<void> =>
    new Promise((resolve) => {
      notify = resolve;
      setTimeout(() => {
        if (notify === resolve) {
          notify = null;
          resolve();
        }
      }, 4000);
    });
  return {
    data,
    whenLength: async (length: number) => {
      const deadline = Date.now() + 4000;
      while (data().length < length && Date.now() < deadline) await wait();
      return data();
    },
    whenClosed: async () => {
      const deadline = Date.now() + 4000;
      while (!ended && Date.now() < deadline) await wait();
    },
  };
}

async function readHttpError(socket: net.Socket): Promise<string> {
  const chunks: Buffer[] = [];
  await new Promise<void>((resolve) => {
    const done = (): void => resolve();
    socket.on("data", (chunk: Buffer) => chunks.push(chunk));
    socket.on("end", done);
    socket.on("close", done);
    socket.on("error", done);
  });
  return Buffer.concat(chunks).toString("utf8");
}

function enabledManager(overrides: Partial<PhoneBridgeManagerOptions> = {}): PhoneBridgeManager {
  return new PhoneBridgeManager({
    enabled: true,
    listenHost: "127.0.0.1",
    listenPort: 0,
    heartbeatMs: 60_000,
    livenessMs: 120_000,
    connectorName: "Test Connector",
    ...overrides,
  });
}

function localPort(manager: PhoneBridgeManager): number {
  assert.ok(manager.localBaseUrl);
  return Number(new URL(manager.localBaseUrl).port);
}

function openFrames(channel: FakePhoneChannel): Extract<ConnectorToPhoneFrame, { type: "open" }>[] {
  return channel.sent.filter((frame): frame is Extract<ConnectorToPhoneFrame, { type: "open" }> => frame.type === "open");
}

async function attachHello(
  manager: PhoneBridgeManager,
  channel: FakePhoneChannel,
): Promise<{ attach: Promise<void> }> {
  const attach = manager.attach({}, channel);
  channel.push(HELLO);
  await waitUntil(() => channel.sent.some((frame) => frame.type === "registered"), "registered frame");
  return { attach };
}

test("phone bridge relays bytes both ways with chunking and monotonic seq", { timeout: 20_000 }, async (t) => {
  const manager = enabledManager();
  await manager.start();
  t.after(() => manager.stop());
  const channel = new FakePhoneChannel();
  const { attach: attachPromise } = await attachHello(manager, channel);
  t.after(() => channel.end());

  const socket = await connectLocal(localPort(manager));
  const client = collectSocket(socket);
  await waitUntil(() => openFrames(channel).length === 1, "open frame");
  const open = openFrames(channel)[0]!;
  assert.match(open.bridgeId, /^pb_[A-Za-z0-9_-]{8,64}$/u);
  assert.equal(open.port, 8200);
  assert.equal(open.connectorName, "Test Connector");

  channel.push({ type: "ready", bridgeId: open.bridgeId, port: 8200 });
  await delay(20);

  const clientToPhone = Buffer.concat([
    Buffer.from("GET /skill HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"),
    Buffer.from(Array.from({ length: 256 }, (_, i) => i)),
    Buffer.alloc(150_000, 0),
    Buffer.from("你好🙂\u0000", "utf8"),
  ]);
  socket.write(clientToPhone);
  const dataFrames = (): Extract<ConnectorToPhoneFrame, { type: "data" }>[] =>
    channel.sent.filter((frame): frame is Extract<ConnectorToPhoneFrame, { type: "data" }> => frame.type === "data");
  await waitUntil(() => {
    const frames = dataFrames();
    const decoded = frames.reduce((sum, frame) => sum + Buffer.from(frame.data, "base64").length, 0);
    return decoded >= clientToPhone.length;
  }, "client bytes relayed to phone");
  const framesToPhone = dataFrames();
  assert.ok(framesToPhone.length > 1, "payload above 64 KiB is chunked");
  let offset = 0;
  framesToPhone.forEach((frame, index) => {
    assert.equal(frame.bridgeId, open.bridgeId);
    assert.equal(frame.seq, index + 1, "connector→phone seq is strictly increasing from 1");
    const chunk = Buffer.from(frame.data, "base64");
    assert.ok(chunk.length <= 64 * 1024, "chunk is at most 64 KiB");
    assert.deepEqual(chunk, clientToPhone.subarray(offset, offset + chunk.length));
    offset += chunk.length;
  });
  assert.equal(offset, clientToPhone.length);

  const phoneToClient = Buffer.concat([
    Buffer.from("HTTP/1.1 200 OK\r\n\r\n"),
    Buffer.alloc(12_345, 0xab),
    Buffer.from("多字节 ✓", "utf8"),
  ]);
  for (let sent = 0, seq = 1; sent < phoneToClient.length; seq += 1) {
    const chunk = phoneToClient.subarray(sent, Math.min(phoneToClient.length, sent + 9_000));
    channel.push({ type: "data", bridgeId: open.bridgeId, seq, data: chunk.toString("base64") });
    sent += chunk.length;
  }
  const received = await client.whenLength(phoneToClient.length);
  assert.deepEqual(received, phoneToClient);

  channel.push({ type: "close", bridgeId: open.bridgeId, reason: "eof" });
  await client.whenClosed();
  channel.end();
  await attachPromise;
});

test("a local iCTRL connection without an attached phone gets an HTTP 502 gateway error", async (t) => {
  const manager = enabledManager();
  await manager.start();
  t.after(() => manager.stop());
  const socket = await connectLocal(localPort(manager));
  const response = await readHttpError(socket);
  assert.match(response, /^HTTP\/1\.1 502 Bad Gateway\r\n/u);
  assert.match(response, /phone bridge: phone bridge unavailable/u);
  assert.match(response, /"jsonrpc":"2\.0"/u);
});

test("disabled attach, non-8200 ports, non-loopback hosts and env defaults", async (t) => {
  const disabled = new PhoneBridgeManager({ enabled: false });
  const channel = new FakePhoneChannel();
  await assert.rejects(
    () => disabled.attach(undefined, channel),
    (err: unknown) =>
      err instanceof MeshCallError &&
      err.code === "failed_precondition" &&
      (err.details as Record<string, unknown> | undefined)?.reason === "phone_bridge_disabled",
  );
  const manager = enabledManager();
  await assert.rejects(
    () => manager.attach({ port: 22, purpose: "x" } as PhoneAttachRequest, channel),
    (err: unknown) =>
      err instanceof MeshCallError &&
      err.code === "invalid_argument" &&
      (err.details as Record<string, unknown> | undefined)?.reason === "port_not_allowed",
  );
  const badHost = new PhoneBridgeManager({ enabled: true, listenHost: "0.0.0.0", listenPort: 0 });
  assert.equal(await badHost.start(), false);
  assert.equal(badHost.isRunning, false);
  assert.deepEqual(resolvePhoneBridgeEnv({} as NodeJS.ProcessEnv), {
    enabled: false,
    listenHost: "127.0.0.1",
    listenPort: 18200,
  });
  assert.deepEqual(
    resolvePhoneBridgeEnv({
      AFIELD_PHONE_BRIDGE: "1",
      AFIELD_PHONE_BRIDGE_HOST: "::1",
      AFIELD_PHONE_BRIDGE_PORT: "19000",
    } as NodeJS.ProcessEnv),
    { enabled: true, listenHost: "::1", listenPort: 19000 },
  );
  assert.equal(resolvePhoneBridgeEnv({ AFIELD_PHONE_BRIDGE: "0" } as NodeJS.ProcessEnv).enabled, false);
  // Cleanup for the enabled manager (never started; no timers).
  void t;
});

test("concurrent bridges are capped and an idle bridge times out", { timeout: 10_000 }, async (t) => {
  const manager = enabledManager({ maxBridges: 1, idleMs: 80 });
  await manager.start();
  t.after(() => manager.stop());
  const channel = new FakePhoneChannel();
  const { attach: attachPromise } = await attachHello(manager, channel);
  t.after(() => channel.end());

  const first = await connectLocal(localPort(manager));
  const firstClient = collectSocket(first);
  await waitUntil(() => openFrames(channel).length === 1, "first open");
  const bridgeId = openFrames(channel)[0]!.bridgeId;
  channel.push({ type: "ready", bridgeId, port: 8200 });
  await delay(20);

  const second = await connectLocal(localPort(manager));
  const secondResponse = await readHttpError(second);
  assert.match(secondResponse, /too many concurrent bridges/u);

  await waitUntil(
    () => channel.sent.some((frame) => frame.type === "close" && frame.bridgeId === bridgeId && frame.reason === "timeout"),
    "idle timeout close frame",
  );
  await firstClient.whenClosed();
  // Once the idle bridge is gone, a new one can open.
  const third = await connectLocal(localPort(manager));
  t.after(() => third.destroy());
  await waitUntil(() => openFrames(channel).length === 2, "second open");
  channel.end();
  await attachPromise;
});

test("bad seq, bad base64 and oversized frames close only their own bridge", { timeout: 10_000 }, async (t) => {
  const manager = enabledManager();
  await manager.start();
  t.after(() => manager.stop());
  const channel = new FakePhoneChannel();
  const { attach: attachPromise } = await attachHello(manager, channel);
  t.after(() => channel.end());

  const openBridge = async (): Promise<string> => {
    const count = openFrames(channel).length;
    const socket = await connectLocal(localPort(manager));
    t.after(() => socket.destroy());
    await waitUntil(() => openFrames(channel).length === count + 1, "open frame");
    const bridgeId = openFrames(channel)[count]!.bridgeId;
    channel.push({ type: "ready", bridgeId, port: 8200 });
    await delay(15);
    return bridgeId;
  };

  // 1. out-of-order seq
  const badSeq = await openBridge();
  channel.push({ type: "data", bridgeId: badSeq, seq: 2, data: Buffer.from("x").toString("base64") });
  await waitUntil(
    () => channel.sent.some((frame) => frame.type === "error" && frame.bridgeId === badSeq && frame.code === "bad_seq"),
    "bad_seq error",
  );

  // 2. non-base64 data
  const badBase64 = await openBridge();
  channel.push({ type: "data", bridgeId: badBase64, seq: 1, data: "not base64!" });
  await waitUntil(
    () => channel.sent.some((frame) => frame.type === "error" && frame.bridgeId === badBase64 && frame.code === "bad_frame"),
    "bad_frame error",
  );

  // 3. oversized frame (> 1 MiB decoded) is rejected, never truncated
  const oversized = await openBridge();
  channel.push({
    type: "data",
    bridgeId: oversized,
    seq: 1,
    data: "A".repeat(1_398_108),
  } as PhoneToConnectorFrame);
  await waitUntil(
    () => channel.sent.some((frame) => frame.type === "error" && frame.bridgeId === oversized && frame.code === "bad_frame"),
    "oversized bad_frame error",
  );

  assert.equal(manager.hasActivePhone, true, "the attach session survives a bad bridge frame");
  // A healthy bridge can still relay after the bad ones closed.
  const healthy = await openBridge();
  channel.push({ type: "ping" });
  await waitUntil(() => channel.sent.some((frame) => frame.type === "pong"), "pong after ping");
  channel.push({ type: "data", bridgeId: healthy, seq: 1, data: Buffer.from("ok").toString("base64") });
  await waitUntil(
    () => channel.sent.some((frame) => frame.type === "pong") && manager.hasActivePhone,
    "session still active",
  );
  channel.end();
  await attachPromise;
});

test("a duplicate attach supersedes the previous session and revokes its bridges", { timeout: 10_000 }, async (t) => {
  const manager = enabledManager();
  await manager.start();
  t.after(() => manager.stop());
  const firstChannel = new FakePhoneChannel();
  const { attach: firstAttach } = await attachHello(manager, firstChannel);
  t.after(() => firstChannel.end());
  const socket = await connectLocal(localPort(manager));
  const client = collectSocket(socket);
  await waitUntil(() => openFrames(firstChannel).length === 1, "first open");
  const firstBridge = openFrames(firstChannel)[0]!.bridgeId;
  firstChannel.push({ type: "ready", bridgeId: firstBridge, port: 8200 });
  await delay(20);

  const secondChannel = new FakePhoneChannel();
  const secondAttach = manager.attach({ purpose: "second" }, secondChannel);
  t.after(() => secondChannel.end());
  secondChannel.push(HELLO);
  await waitUntil(() => secondChannel.sent.some((frame) => frame.type === "registered"), "second registered");
  await waitUntil(
    () =>
      firstChannel.sent.some(
        (frame) => frame.type === "close" && frame.bridgeId === firstBridge && frame.reason === "revoked",
      ),
    "revoked close frame on old session",
  );
  await client.whenClosed();
  await firstAttach;

  const socket2 = await connectLocal(localPort(manager));
  t.after(() => socket2.destroy());
  await waitUntil(() => openFrames(secondChannel).length === 1, "second open");
  secondChannel.end();
  await secondAttach;
});

test("liveness closes a silent phone session and heartbeat pings it", { timeout: 10_000 }, async (t) => {
  const manager = enabledManager({ heartbeatMs: 20, livenessMs: 60 });
  await manager.start();
  t.after(() => manager.stop());
  const channel = new FakePhoneChannel();
  const { attach: attachPromise } = await attachHello(manager, channel);
  await attachPromise;
  const sent = channel.sent;
  assert.ok(sent.some((frame) => frame.type === "ping"), "heartbeat ping was sent");
  assert.ok(
    sent.some((frame) => frame.type === "error" && frame.code === "liveness_timeout"),
    "session closed with liveness_timeout",
  );
});

test("DeviceService phone_attach is owner-only and reports a disabled bridge", async (t) => {
  const dir = makeTempDir(t);
  const db = new StateDb(dir);
  t.after(() => db.close());
  let caller: CallerIdentity = { surface: "remote", kind: "remote_plain_client", clientId: "p:owner", role: "owner" };
  let attachCalls = 0;
  const stub = {
    attach: async () => {
      attachCalls += 1;
    },
  };
  const service = new DeviceService({
    stateDb: db,
    dataDir: dir,
    resolveCaller: () => caller,
    phoneBridge: stub,
  });
  const ctx = { metadata: {}, signal: new AbortController().signal } as unknown as RpcContext;
  const channel = new FakePhoneChannel();
  await service.phone_attach(undefined, undefined, channel, ctx);
  assert.equal(attachCalls, 1);

  for (const forbidden of [
    { surface: "remote", kind: "remote_plain_client", clientId: "p:c", role: "collaborator" },
    { surface: "local", kind: "mcp", clientId: "mcp" },
    { surface: "remote", kind: "control_plane", clientId: "cp" },
  ] as CallerIdentity[]) {
    caller = forbidden;
    await assert.rejects(
      () => service.phone_attach(undefined, undefined, channel, ctx),
      (err: unknown) => err instanceof MeshCallError && err.code === "permission_denied",
    );
  }
  assert.equal(attachCalls, 1);

  const disabled = new DeviceService({
    stateDb: db,
    dataDir: dir,
    resolveCaller: () => ({ surface: "remote", kind: "remote_plain_client", clientId: "p:owner", role: "owner" }),
  });
  await assert.rejects(
    () => disabled.phone_attach(undefined, undefined, channel, ctx),
    (err: unknown) =>
      err instanceof MeshCallError &&
      err.code === "failed_precondition" &&
      (err.details as Record<string, unknown> | undefined)?.reason === "phone_bridge_disabled",
  );
  assert.deepEqual(contractWarnings(DeviceService), []);
});

test("phone_attach duplex works over MeshCall and the loopback listener", { timeout: 20_000 }, async (t) => {
  const dir = makeTempDir(t);
  const db = new StateDb(dir);
  t.after(() => db.close());
  const manager = enabledManager();
  await manager.start();
  t.after(() => manager.stop());
  const service = new DeviceService({
    stateDb: db,
    dataDir: dir,
    resolveCaller: () => ({ surface: "remote", kind: "remote_plain_client", clientId: "p:owner", role: "owner" }),
    phoneBridge: manager,
  });
  const warnings = contractWarnings(service);
  assert.deepEqual(warnings, []);
  await using router = await LocalRouter.start({ port: 0 });
  const serverMesh = new Mesh(router).mount(service, { instanceId: INSTANCE_ID, accessLog: false, strict: true });
  await using _serving = await serverMesh.startServing({ instanceId: INSTANCE_ID, accessLog: false, strict: true });
  await using clientMesh = await Mesh.connect(router);
  const stream = clientMesh.duplex<{ port: 8200 }, PhoneToConnectorFrame, ConnectorToPhoneFrame>(
    "afield.v1.Device",
    "phone_attach",
    { port: 8200 },
    { instance: INSTANCE_ID },
  );
  const seen: ConnectorToPhoneFrame[] = [];
  const pump = (async () => {
    for await (const frame of stream) seen.push(frame);
  })().catch(() => undefined);
  await stream.send(HELLO);
  await waitUntil(() => seen.some((frame) => frame.type === "registered"), "MeshCall registered frame");

  const socket = await connectLocal(localPort(manager));
  const client = collectSocket(socket);
  await waitUntil(() => seen.some((frame) => frame.type === "open"), "MeshCall open frame");
  const open = seen.find((frame): frame is Extract<ConnectorToPhoneFrame, { type: "open" }> => frame.type === "open")!;
  await stream.send({ type: "ready", bridgeId: open.bridgeId, port: 8200 });
  await delay(30);
  socket.write("ping-from-ictrl");
  await waitUntil(
    () => seen.some((frame) => frame.type === "data" && Buffer.from(frame.data, "base64").toString() === "ping-from-ictrl"),
    "MeshCall data frame to phone",
  );
  await stream.send({
    type: "data",
    bridgeId: open.bridgeId,
    seq: 1,
    data: Buffer.from("pong-to-ictrl").toString("base64"),
  });
  const received = await client.whenLength("pong-to-ictrl".length);
  assert.equal(received.toString(), "pong-to-ictrl");
  await stream.cancel();
  await pump;
  socket.destroy();
});
