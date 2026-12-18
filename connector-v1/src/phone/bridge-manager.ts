import { randomBytes } from "node:crypto";
import type { Socket } from "node:net";

import { MeshCallError, type DuplexChannel } from "meshcall";

import { PhoneBridgeLocalListener } from "./local-listener.js";
import {
  PHONE_BRIDGE_CHUNK_BYTES,
  PHONE_BRIDGE_HEARTBEAT_MS,
  PHONE_BRIDGE_IDLE_MS,
  PHONE_BRIDGE_LIVENESS_MS,
  PHONE_BRIDGE_LOCAL_HOST,
  PHONE_BRIDGE_LOCAL_PORT,
  PHONE_BRIDGE_MAX_BRIDGES,
  PHONE_BRIDGE_MAX_FRAME_BYTES,
  PHONE_BRIDGE_READY_MS,
  PHONE_ICT_CTRL_PORT,
  PhoneAttachRequestSchema,
  PhoneToConnectorFrameSchema,
  decodePhoneBridgeData,
  type ConnectorToPhoneFrame,
  type PhoneAttachRequest,
  type PhoneBridgeReason,
  type PhoneToConnectorFrame,
} from "./phone-frames.js";

/**
 * Connector-side Phone Bridge (M2 #15, plan A): owns the single active
 * `afield.v1.Device/phone_attach` duplex session a paired phone opens, and the
 * loopback listener (127.0.0.1:18200) the connector's own iCTRL client talks
 * to. Every local TCP connection becomes one bridge (`pb_…`) over the attach
 * stream; the connector never parses the iCTRL envelope it relays.
 *
 * Frames are validated here, not by MeshCall: a malformed or oversized frame
 * closes that bridge with an explicit `error(code=bad_frame|bad_seq…)` frame
 * instead of breaking the stream for every other bridge.
 */

export type PhoneBridgeLogLevel = "info" | "warn";
export type PhoneBridgeLogger = (
  level: PhoneBridgeLogLevel,
  message: string,
  fields?: Record<string, unknown>,
) => void;

export interface PhoneBridgeManagerOptions {
  enabled?: boolean;
  listenHost?: string;
  listenPort?: number;
  targetPort?: number;
  maxBridges?: number;
  chunkBytes?: number;
  idleMs?: number;
  readyMs?: number;
  heartbeatMs?: number;
  livenessMs?: number;
  connectorName?: string;
  now?: () => number;
  onLog?: PhoneBridgeLogger;
}

export interface PhoneBridgeEnvConfig {
  enabled: boolean;
  listenHost: string;
  listenPort: number;
}

/** `AFIELD_PHONE_BRIDGE=1` enables the feature; everything else defaults off. */
export function resolvePhoneBridgeEnv(env: NodeJS.ProcessEnv = process.env): PhoneBridgeEnvConfig {
  const raw = (env.AFIELD_PHONE_BRIDGE ?? "").trim().toLowerCase();
  const enabled = raw === "1" || raw === "true" || raw === "on" || raw === "yes";
  const listenHost = env.AFIELD_PHONE_BRIDGE_HOST?.trim() || PHONE_BRIDGE_LOCAL_HOST;
  const parsedPort = Number.parseInt(env.AFIELD_PHONE_BRIDGE_PORT?.trim() ?? "", 10);
  const listenPort =
    Number.isInteger(parsedPort) && parsedPort >= 0 && parsedPort <= 65535
      ? parsedPort
      : PHONE_BRIDGE_LOCAL_PORT;
  return { enabled, listenHost, listenPort };
}

interface ActiveSession {
  channel: DuplexChannel<PhoneToConnectorFrame, ConnectorToPhoneFrame>;
  hello: boolean;
  deviceId: string;
  name: string;
  appVersion: string;
  bridgeVersion: string;
  closed: boolean;
  lastInboundAt: number;
  sendChain: Promise<void>;
  bridges: Map<string, Bridge>;
  heartbeatTimer: NodeJS.Timeout | null;
  livenessTimer: NodeJS.Timeout | null;
  stopResolve: () => void;
  stopPromise: Promise<void>;
  abortCleanup: (() => void) | null;
}

interface Bridge {
  id: string;
  session: ActiveSession;
  socket: Socket;
  ready: boolean;
  closed: boolean;
  localEof: boolean;
  outSeq: number;
  inSeq: number;
  readyTimer: NodeJS.Timeout | null;
  idleTimer: NodeJS.Timeout | null;
  writeChain: Promise<void>;
}

export interface PhoneAttachHandler {
  attach(
    request: PhoneAttachRequest | undefined,
    channel: DuplexChannel<PhoneToConnectorFrame, ConnectorToPhoneFrame>,
    context?: { signal?: AbortSignal },
  ): Promise<void>;
}

function bridgeRpcError(code: string, message: string, details?: Record<string, unknown>): MeshCallError {
  return new MeshCallError(code as "invalid_argument", message, {
    retryable: false,
    ...(details ? { details } : {}),
  });
}

function unrefTimer(timer: NodeJS.Timeout): NodeJS.Timeout {
  timer.unref?.();
  return timer;
}

export class PhoneBridgeManager implements PhoneAttachHandler {
  readonly enabled: boolean;
  private readonly listenHost: string;
  private readonly listenPort: number;
  private readonly targetPort: number;
  private readonly maxBridges: number;
  private readonly chunkBytes: number;
  private readonly idleMs: number;
  private readonly readyMs: number;
  private readonly heartbeatMs: number;
  private readonly livenessMs: number;
  private readonly connectorName?: string;
  private readonly now: () => number;
  private readonly onLog: PhoneBridgeLogger;
  private listener: PhoneBridgeLocalListener | null = null;
  private session: ActiveSession | null = null;
  private stopped = false;

  constructor(options: PhoneBridgeManagerOptions = {}) {
    this.enabled = options.enabled ?? false;
    this.listenHost = options.listenHost ?? PHONE_BRIDGE_LOCAL_HOST;
    this.listenPort = options.listenPort ?? PHONE_BRIDGE_LOCAL_PORT;
    this.targetPort = options.targetPort ?? PHONE_ICT_CTRL_PORT;
    this.maxBridges = options.maxBridges ?? PHONE_BRIDGE_MAX_BRIDGES;
    this.chunkBytes = options.chunkBytes ?? PHONE_BRIDGE_CHUNK_BYTES;
    this.idleMs = options.idleMs ?? PHONE_BRIDGE_IDLE_MS;
    this.readyMs = options.readyMs ?? PHONE_BRIDGE_READY_MS;
    this.heartbeatMs = options.heartbeatMs ?? PHONE_BRIDGE_HEARTBEAT_MS;
    this.livenessMs = options.livenessMs ?? PHONE_BRIDGE_LIVENESS_MS;
    if (options.connectorName) this.connectorName = options.connectorName;
    this.now = options.now ?? (() => Date.now());
    this.onLog = options.onLog ?? (() => undefined);
  }

  get isRunning(): boolean {
    return this.listener?.isRunning === true;
  }

  get localBaseUrl(): string | null {
    return this.listener?.baseUrl ?? null;
  }

  get hasActivePhone(): boolean {
    return this.session !== null && this.session.hello && !this.session.closed;
  }

  /** The attached phone's hello identity, when a phone is attached. */
  get activePhone(): {
    deviceId: string;
    name: string;
    appVersion: string;
    bridgeVersion: string;
  } | null {
    const session = this.session;
    if (!session || !session.hello || session.closed) return null;
    return {
      deviceId: session.deviceId,
      name: session.name,
      appVersion: session.appVersion,
      bridgeVersion: session.bridgeVersion,
    };
  }

  async start(): Promise<boolean> {
    if (this.stopped) return false;
    if (!this.enabled) return false;
    if (this.listener?.isRunning) return true;
    const listener = new PhoneBridgeLocalListener({
      host: this.listenHost,
      port: this.listenPort,
      onConnection: (socket) => this.handleLocalConnection(socket),
    });
    const started = await listener.start();
    if (!started) {
      this.onLog("warn", "phone bridge listener failed to start", {
        host: this.listenHost,
        port: this.listenPort,
      });
      return false;
    }
    this.listener = listener;
    this.onLog("info", "phone bridge listener ready", {
      host: this.listenHost,
      port: listener.listeningPort ?? this.listenPort,
    });
    return true;
  }

  async stop(): Promise<void> {
    this.stopped = true;
    const session = this.session;
    this.session = null;
    if (session) this.revokeSession(session, "revoked");
    const listener = this.listener;
    this.listener = null;
    if (listener) await listener.stop();
  }

  /**
   * Serves one `afield.v1.Device/phone_attach` duplex call. Rejects when the
   * feature is disabled, the caller already validated by the service, or the
   * target port is not 8200. A new attach supersedes the previous phone
   * session (its bridges close with `revoked`).
   */
  async attach(
    request: PhoneAttachRequest | undefined,
    channel: DuplexChannel<PhoneToConnectorFrame, ConnectorToPhoneFrame>,
    context: { signal?: AbortSignal } = {},
  ): Promise<void> {
    if (!this.enabled || this.stopped) {
      throw bridgeRpcError(
        "failed_precondition",
        "Phone Bridge is disabled on this connector",
        { reason: "phone_bridge_disabled" },
      );
    }
    const requestedPort = request?.port;
    if (requestedPort !== undefined && requestedPort !== PHONE_ICT_CTRL_PORT) {
      throw bridgeRpcError("invalid_argument", "only port 8200 is allowed", {
        reason: "port_not_allowed",
      });
    }
    const parsed = PhoneAttachRequestSchema.safeParse(request ?? {});
    if (!parsed.success) {
      throw bridgeRpcError("invalid_argument", "invalid phone_attach request", {
        reason: "invalid_request",
      });
    }
    const port = parsed.data.port ?? PHONE_ICT_CTRL_PORT;
    if (port !== PHONE_ICT_CTRL_PORT || this.targetPort !== PHONE_ICT_CTRL_PORT) {
      throw bridgeRpcError("invalid_argument", "only port 8200 is allowed", {
        reason: "port_not_allowed",
      });
    }

    const previous = this.session;
    if (previous) this.revokeSession(previous, "revoked");

    let stopResolve!: () => void;
    const stopPromise = new Promise<void>((resolve) => {
      stopResolve = resolve;
    });
    const session: ActiveSession = {
      channel,
      hello: false,
      deviceId: "",
      name: "",
      appVersion: "",
      bridgeVersion: "",
      closed: false,
      lastInboundAt: this.now(),
      sendChain: Promise.resolve(),
      bridges: new Map(),
      heartbeatTimer: null,
      livenessTimer: null,
      stopResolve,
      stopPromise,
      abortCleanup: null,
    };
    this.session = session;
    session.heartbeatTimer = unrefTimer(
      setInterval(() => {
        if (session.closed || !session.hello) return;
        void this.send(session, { type: "ping" });
      }, this.heartbeatMs),
    );
    session.livenessTimer = unrefTimer(
      setInterval(() => {
        if (session.closed) return;
        if (this.now() - session.lastInboundAt > this.livenessMs) {
          this.onLog("warn", "phone bridge session liveness timeout", {
            device_id: session.deviceId,
            bridges: session.bridges.size,
          });
          this.revokeSession(session, "timeout", "liveness_timeout");
        }
      }, Math.max(10, Math.min(this.heartbeatMs, this.livenessMs))),
    );
    const onAbort = (): void => {
      this.markSessionClosed(session);
    };
    if (context.signal) {
      if (context.signal.aborted) onAbort();
      else context.signal.addEventListener("abort", onAbort, { once: true });
      session.abortCleanup = () => context.signal?.removeEventListener("abort", onAbort);
    }

    const iterator = channel[Symbol.asyncIterator]();
    try {
      while (!session.closed) {
        const next = await Promise.race([
          iterator.next(),
          session.stopPromise.then(() => ({ stopped: true as const })),
        ]);
        if ("stopped" in next) break;
        if (next.done) break;
        if (session.closed) break;
        session.lastInboundAt = this.now();
        this.handlePhoneFrame(session, next.value);
      }
    } finally {
      session.closed = true;
      this.clearSessionTimers(session);
      session.abortCleanup?.();
      this.destroySessionBridges(session, "error");
      if (this.session === session) this.session = null;
      if (typeof iterator.return === "function") {
        await iterator.return().catch(() => undefined);
      }
    }
  }

  // ── Phone → connector frames ──────────────────────────────────────────────────

  private handlePhoneFrame(session: ActiveSession, raw: unknown): void {
    if (session.closed) return;
    const parsed = PhoneToConnectorFrameSchema.safeParse(raw);
    if (!parsed.success) {
      const rawObject =
        typeof raw === "object" && raw !== null ? (raw as Record<string, unknown>) : null;
      const rawBridgeId = typeof rawObject?.bridgeId === "string" ? rawObject.bridgeId : null;
      const rawType = typeof rawObject?.type === "string" ? rawObject.type : "unknown";
      const bridge = rawBridgeId ? session.bridges.get(rawBridgeId) : undefined;
      if (bridge) {
        void this.send(session, {
          type: "error",
          bridgeId: bridge.id,
          code: "bad_frame",
          message: `invalid ${rawType} frame`,
        });
        this.closeBridge(bridge, "error", { notify: false, destroySocket: true });
        return;
      }
      void this.send(session, {
        type: "error",
        code: "bad_frame",
        message: `invalid phone frame (${rawType})`,
      });
      return;
    }
    const frame = parsed.data;
    if (!session.hello && frame.type !== "hello") {
      void this.send(session, {
        type: "error",
        code: "hello_required",
        message: "the first phone frame must be hello",
      });
      this.revokeSession(session, "error", "hello_required", { sendCloseFrames: false });
      return;
    }
    switch (frame.type) {
      case "hello":
        if (session.hello) {
          void this.send(session, {
            type: "error",
            code: "duplicate_hello",
            message: "hello was already received on this attach",
          });
          return;
        }
        session.hello = true;
        session.deviceId = frame.deviceId;
        session.name = frame.name;
        session.appVersion = frame.appVersion;
        session.bridgeVersion = frame.bridgeVersion;
        this.onLog("info", "phone bridge phone attached", {
          device_id: session.deviceId,
          app_version: session.appVersion,
          bridge_version: session.bridgeVersion,
        });
        void this.send(session, { type: "registered", deviceId: session.deviceId });
        return;
      case "ready": {
        const bridge = session.bridges.get(frame.bridgeId);
        if (!bridge) {
          void this.send(session, {
            type: "error",
            bridgeId: frame.bridgeId,
            code: "unknown_bridge",
            message: "ready for an unknown bridge",
          });
          return;
        }
        if (frame.port !== PHONE_ICT_CTRL_PORT) {
          void this.send(session, {
            type: "error",
            bridgeId: bridge.id,
            code: "port_not_allowed",
            message: "only port 8200 is allowed",
          });
          this.closeBridge(bridge, "error", { notify: false, destroySocket: true });
          return;
        }
        if (bridge.ready) return;
        bridge.ready = true;
        if (bridge.readyTimer) clearTimeout(bridge.readyTimer);
        bridge.readyTimer = null;
        this.touchBridge(bridge);
        bridge.socket.on("data", (chunk: Buffer) => {
          void this.onLocalData(bridge, chunk);
        });
        bridge.socket.resume();
        return;
      }
      case "data": {
        const bridge = session.bridges.get(frame.bridgeId);
        if (!bridge) {
          void this.send(session, {
            type: "error",
            bridgeId: frame.bridgeId,
            code: "unknown_bridge",
            message: "data for an unknown bridge",
          });
          return;
        }
        if (!bridge.ready) {
          void this.send(session, {
            type: "error",
            bridgeId: bridge.id,
            code: "not_ready",
            message: "data before ready",
          });
          this.closeBridge(bridge, "error", { notify: false, destroySocket: true });
          return;
        }
        const expected = bridge.inSeq + 1;
        if (frame.seq !== expected) {
          void this.send(session, {
            type: "error",
            bridgeId: bridge.id,
            code: "bad_seq",
            message: `expected seq ${expected}, got ${frame.seq}`,
          });
          this.closeBridge(bridge, "error", { notify: false, destroySocket: true });
          return;
        }
        const bytes = decodePhoneBridgeData(frame.data);
        if (!bytes) {
          void this.send(session, {
            type: "error",
            bridgeId: bridge.id,
            code: "bad_frame",
            message: "data frame is not valid base64 within the 1 MiB limit",
          });
          this.closeBridge(bridge, "error", { notify: false, destroySocket: true });
          return;
        }
        bridge.inSeq = frame.seq;
        this.touchBridge(bridge);
        this.enqueueBridgeWrite(bridge, bytes);
        return;
      }
      case "error": {
        if (frame.bridgeId) {
          const bridge = session.bridges.get(frame.bridgeId);
          if (!bridge) return;
          this.onLog("warn", "phone bridge phone reported an error", {
            bridge_id: bridge.id,
            code: frame.code,
          });
          this.closeBridge(bridge, "error", {
            notify: false,
            destroySocket: true,
            gatewayError: `${frame.code}: ${frame.message}`,
          });
          return;
        }
        this.onLog("warn", "phone bridge session error", { code: frame.code });
        this.revokeSession(session, "error", "phone_error", { sendCloseFrames: false });
        return;
      }
      case "close": {
        const bridge = session.bridges.get(frame.bridgeId);
        if (!bridge) return;
        this.closeBridge(bridge, frame.reason, {
          notify: false,
          destroySocket: true,
          graceful: true,
          gatewayError: `bridge closed (${frame.reason})`,
        });
        return;
      }
      case "ping":
        void this.send(session, { type: "pong" });
        return;
      case "pong":
        return;
    }
  }

  // ── Local iCTRL TCP connections ──────────────────────────────────────────────

  private handleLocalConnection(socket: Socket): void {
    const session = this.session;
    if (!session || session.closed || !session.hello) {
      this.writeGatewayError(socket, "phone bridge unavailable: no phone attached");
      return;
    }
    if (session.bridges.size >= this.maxBridges) {
      this.writeGatewayError(socket, "phone bridge busy: too many concurrent bridges");
      return;
    }
    const id = `pb_${randomBytes(12).toString("base64url")}`;
    const bridge: Bridge = {
      id,
      session,
      socket,
      ready: false,
      closed: false,
      localEof: false,
      outSeq: 0,
      inSeq: 0,
      readyTimer: null,
      idleTimer: null,
      writeChain: Promise.resolve(),
    };
    session.bridges.set(id, bridge);
    bridge.readyTimer = unrefTimer(
      setTimeout(() => {
        if (bridge.closed || bridge.ready) return;
        this.writeGatewayError(bridge.socket, "phone bridge did not become ready");
        this.closeBridge(bridge, "timeout", { notify: true, destroySocket: true });
      }, this.readyMs),
    );
    bridge.idleTimer = unrefTimer(
      setTimeout(() => {
        if (bridge.closed) return;
        this.closeBridge(bridge, "timeout", { notify: true, destroySocket: true });
      }, this.idleMs),
    );
    socket.on("end", () => this.onLocalEnd(bridge));
    socket.on("close", () => this.onLocalClose(bridge));
    socket.on("error", () => this.onLocalClose(bridge));
    // The socket is not read until the phone answers `ready`; the client's
    // request bytes simply wait in the stream buffer.
    socket.pause();
    void this.send(session, {
      type: "open",
      bridgeId: id,
      port: PHONE_ICT_CTRL_PORT,
      ...(this.connectorName ? { connectorName: this.connectorName } : {}),
    });
  }

  private async onLocalData(bridge: Bridge, chunk: Buffer): Promise<void> {
    if (bridge.closed) return;
    this.touchBridge(bridge);
    bridge.socket.pause();
    try {
      for (let offset = 0; offset < chunk.length; offset += this.chunkBytes) {
        if (bridge.closed) break;
        const slice = chunk.subarray(offset, Math.min(chunk.length, offset + this.chunkBytes));
        if (slice.length === 0) break;
        bridge.outSeq += 1;
        await this.send(bridge.session, {
          type: "data",
          bridgeId: bridge.id,
          seq: bridge.outSeq,
          data: slice.toString("base64"),
        });
      }
    } finally {
      if (!bridge.closed && !bridge.localEof && !bridge.socket.destroyed) {
        bridge.socket.resume();
      }
    }
  }

  private onLocalEnd(bridge: Bridge): void {
    if (bridge.closed) return;
    bridge.localEof = true;
    this.touchBridge(bridge);
    void this.send(bridge.session, { type: "close", bridgeId: bridge.id, reason: "eof" });
  }

  private onLocalClose(bridge: Bridge): void {
    if (bridge.closed) return;
    this.closeBridge(bridge, bridge.localEof ? "eof" : "error", {
      notify: !bridge.localEof,
      destroySocket: false,
    });
  }

  private enqueueBridgeWrite(bridge: Bridge, bytes: Buffer): void {
    bridge.writeChain = bridge.writeChain
      .then(async () => {
        if (bridge.closed || bridge.socket.destroyed) return;
        const ok = bridge.socket.write(bytes);
        if (!ok) {
          await new Promise<void>((resolve) => {
            const done = (): void => {
              bridge.socket.off("drain", done);
              bridge.socket.off("close", done);
              resolve();
            };
            bridge.socket.once("drain", done);
            bridge.socket.once("close", done);
          });
        }
      })
      .catch(() => undefined);
  }

  // ── Bridge/session lifecycle ─────────────────────────────────────────────────

  private touchBridge(bridge: Bridge): void {
    if (bridge.closed) return;
    if (bridge.idleTimer) clearTimeout(bridge.idleTimer);
    bridge.idleTimer = unrefTimer(
      setTimeout(() => {
        if (bridge.closed) return;
        this.closeBridge(bridge, "timeout", { notify: true, destroySocket: true });
      }, this.idleMs),
    );
  }

  private closeBridge(
    bridge: Bridge,
    reason: PhoneBridgeReason,
    options: {
      notify: boolean;
      destroySocket: boolean;
      graceful?: boolean;
      gatewayError?: string;
    },
  ): void {
    if (bridge.closed) return;
    bridge.closed = true;
    if (bridge.readyTimer) clearTimeout(bridge.readyTimer);
    if (bridge.idleTimer) clearTimeout(bridge.idleTimer);
    bridge.readyTimer = null;
    bridge.idleTimer = null;
    bridge.session.bridges.delete(bridge.id);
    if (options.notify) {
      void this.send(bridge.session, { type: "close", bridgeId: bridge.id, reason });
    }
    const socket = bridge.socket;
    const finish = (): void => {
      if (socket.destroyed) return;
      if (options.gatewayError && !bridge.ready) {
        this.writeGatewayError(socket, options.gatewayError);
        return;
      }
      if (options.graceful) {
        socket.end();
        unrefTimer(setTimeout(() => socket.destroy(), 1000));
      } else if (options.destroySocket) {
        socket.destroy();
      }
    };
    if (options.graceful) {
      void bridge.writeChain.then(finish, finish);
    } else {
      finish();
    }
  }

  private revokeSession(
    session: ActiveSession,
    reason: PhoneBridgeReason,
    code = "revoked",
    options: { sendCloseFrames?: boolean } = {},
  ): void {
    if (session.closed) return;
    const sendCloseFrames = options.sendCloseFrames !== false;
    for (const bridge of session.bridges.values()) {
      bridge.closed = true;
      if (bridge.readyTimer) clearTimeout(bridge.readyTimer);
      if (bridge.idleTimer) clearTimeout(bridge.idleTimer);
      bridge.readyTimer = null;
      bridge.idleTimer = null;
      if (sendCloseFrames) {
        void session.channel
          .send({ type: "close", bridgeId: bridge.id, reason })
          .catch(() => undefined);
      }
      if (!bridge.socket.destroyed) bridge.socket.destroy();
    }
    session.bridges.clear();
    if (sendCloseFrames && session.hello) {
      void session.channel
        .send({ type: "error", code, message: `phone bridge session closed (${code})` })
        .catch(() => undefined);
    }
    this.markSessionClosed(session);
  }

  private markSessionClosed(session: ActiveSession): void {
    if (session.closed) return;
    session.closed = true;
    this.clearSessionTimers(session);
    session.stopResolve();
  }

  private clearSessionTimers(session: ActiveSession): void {
    if (session.heartbeatTimer) clearInterval(session.heartbeatTimer);
    if (session.livenessTimer) clearInterval(session.livenessTimer);
    session.heartbeatTimer = null;
    session.livenessTimer = null;
  }

  private destroySessionBridges(session: ActiveSession, _reason: PhoneBridgeReason): void {
    for (const bridge of session.bridges.values()) {
      bridge.closed = true;
      if (bridge.readyTimer) clearTimeout(bridge.readyTimer);
      if (bridge.idleTimer) clearTimeout(bridge.idleTimer);
      bridge.readyTimer = null;
      bridge.idleTimer = null;
      if (!bridge.socket.destroyed) bridge.socket.destroy();
    }
    session.bridges.clear();
  }

  private send(session: ActiveSession, frame: ConnectorToPhoneFrame): Promise<void> {
    if (session.closed) return Promise.resolve();
    const next = session.sendChain.then(async () => {
      if (session.closed) return;
      try {
        await session.channel.send(frame);
      } catch {
        this.onLog("warn", "phone bridge frame send failed", {
          device_id: session.deviceId,
          frame_type: frame.type,
        });
        this.revokeSession(session, "error", "send_failed", { sendCloseFrames: false });
      }
    });
    session.sendChain = next.catch(() => undefined);
    return next;
  }

  private writeGatewayError(socket: Socket, message: string): void {
    if (socket.destroyed) return;
    try {
      const body = Buffer.from(
        JSON.stringify({
          jsonrpc: "2.0",
          id: null,
          error: { code: -32000, message: `phone bridge: ${message}` },
        }),
        "utf8",
      );
      const head = Buffer.from(
        "HTTP/1.1 502 Bad Gateway\r\n" +
          "Content-Type: application/json\r\n" +
          `Content-Length: ${body.length}\r\n` +
          "Connection: close\r\n\r\n",
        "ascii",
      );
      socket.end(Buffer.concat([head, body]));
      unrefTimer(setTimeout(() => socket.destroy(), 1000));
    } catch {
      socket.destroy();
    }
  }
}

export { PHONE_BRIDGE_MAX_FRAME_BYTES };
