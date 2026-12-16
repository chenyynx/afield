/**
 * Connector → `afield.v1.Control/report_session_inventory`.
 *
 * The control plane keeps the workspace's session *metadata* (never message content) so the dashboard list has a
 * single authoritative source: an offline device keeps its rows and only reads as offline. This reporter sends the
 * device's whole list (`mode: "replace"`) — once when the remote mesh comes up, then trailing-debounced after any
 * session change — and coalesces a change that lands while a report is in flight into one follow-up report.
 *
 * Privacy: only `normal` bindings report. The host's `isEnabled` gate keeps an `encrypted` device from ever calling
 * this (its session ids and titles must not leave the device).
 */

import type { Session } from "@afield/aap";

import { AFIELD_EXT } from "../runtime/agents/multi-agent-aap-hub.js";

export const DEFAULT_SESSION_INVENTORY_DEBOUNCE_MS = 750;
export const MAX_SESSION_INVENTORY_ROWS = 2000;

/** One row of `SessionInventoryReportItem` on the control-plane wire. */
export interface SessionInventoryItem {
  id: string;
  title: string;
  agent: string;
  cwd: string;
  /** Raw adapter status ("idle" / "running" / "waiting_interaction" / "error"); the control plane normalizes it. */
  status: string;
  unread: boolean;
  pinned: boolean;
  archived: boolean;
  hidden: boolean;
  sort_key?: string;
  updated_at: string;
}

export interface SessionInventoryReport {
  device_id: string;
  mode: "replace";
  sessions: SessionInventoryItem[];
}

/** Map hub session views onto wire rows: metadata only, capped so the index stays a list rather than an archive. */
export function mapSessionInventory(
  sessions: readonly Session[],
  maxSessions: number = MAX_SESSION_INVENTORY_ROWS,
): SessionInventoryItem[] {
  const limit =
    Number.isFinite(maxSessions) && maxSessions > 0 ? Math.floor(maxSessions) : MAX_SESSION_INVENTORY_ROWS;
  return sessions.slice(0, limit).map((session) => {
    const ext = session.ext ?? {};
    const sortKey = ext[AFIELD_EXT.sortKey];
    const item: SessionInventoryItem = {
      id: session.id,
      title: (session.title || session.id).slice(0, 512),
      agent: (session.agent?.id || "agent").slice(0, 128),
      cwd: (session.cwd ?? "").slice(0, 4096),
      status: (session.status || "idle").slice(0, 64),
      unread: ext[AFIELD_EXT.unread] === true,
      pinned: ext[AFIELD_EXT.pinned] === true,
      archived: ext[AFIELD_EXT.archived] === true,
      hidden: ext[AFIELD_EXT.hidden] === true,
      updated_at: (session.updated_at ?? "").slice(0, 64),
    };
    if (typeof sortKey === "string" && sortKey.length > 0) item.sort_key = sortKey.slice(0, 256);
    return item;
  });
}

export interface SessionInventoryReporterOptions {
  /** The enrolled device id of the active profile, or null when none is enrolled. */
  getDeviceId: () => string | null;
  /** Gate, re-checked before scheduling, before sending and on every retry: normal mode + remote mesh online. */
  isEnabled: () => boolean;
  getSessions: () => Promise<readonly Session[]>;
  sendReport: (payload: SessionInventoryReport) => Promise<void>;
  onError?: (error: unknown) => void;
  /** A control plane that does not know the RPC answers method-not-found: say so once, not on every report. */
  isMethodNotFound?: (error: unknown) => boolean;
  onMethodMissing?: () => void;
  debounceMs?: number;
  maxSessions?: number;
}

export class SessionInventoryReporter {
  readonly #options: SessionInventoryReporterOptions;
  readonly #debounceMs: number;
  readonly #maxSessions: number;
  #timer: NodeJS.Timeout | null = null;
  #inFlight: Promise<void> | null = null;
  #dirty = false;
  #disposed = false;
  #methodMissingLogged = false;

  constructor(options: SessionInventoryReporterOptions) {
    this.#options = options;
    this.#debounceMs = Math.max(0, options.debounceMs ?? DEFAULT_SESSION_INVENTORY_DEBOUNCE_MS);
    this.#maxSessions = options.maxSessions ?? MAX_SESSION_INVENTORY_ROWS;
  }

  /** Trailing-debounced report: called on every hub session change. */
  requestReport(delayMs: number = this.#debounceMs): void {
    if (this.#disposed) return;
    if (!this.#options.isEnabled()) {
      this.#clearTimer();
      return;
    }
    // A change that arrives while a report is in flight is folded into one follow-up report.
    if (this.#inFlight) {
      this.#dirty = true;
      return;
    }
    this.#clearTimer();
    this.#timer = setTimeout(() => {
      this.#timer = null;
      void this.reportNow();
    }, Math.max(0, delayMs));
    this.#timer.unref?.();
  }

  /** Report now, bypassing the debounce; an in-flight report gets one follow-up once it settles. */
  reportNow(): Promise<void> {
    if (this.#disposed) return Promise.resolve();
    this.#clearTimer();
    if (this.#inFlight) {
      this.#dirty = true;
      return this.#inFlight;
    }
    const promise = (async () => {
      try {
        await this.#runOnce();
      } finally {
        this.#inFlight = null;
        const again = this.#dirty;
        this.#dirty = false;
        if (again && !this.#disposed && this.#options.isEnabled() && this.#options.getDeviceId()) {
          void this.reportNow();
        }
      }
    })();
    this.#inFlight = promise;
    return promise;
  }

  /** Cancel a pending debounce (mesh went down / mode switched); the reporter stays usable for the next connect. */
  cancelPending(): void {
    this.#clearTimer();
    if (!this.#inFlight) this.#dirty = false;
  }

  dispose(): void {
    this.#disposed = true;
    this.#clearTimer();
    this.#dirty = false;
  }

  /** True while a debounce timer or an in-flight report exists (tests / diagnostics). */
  get busy(): boolean {
    return this.#timer !== null || this.#inFlight !== null;
  }

  async #runOnce(): Promise<void> {
    if (this.#disposed || !this.#options.isEnabled()) return;
    const deviceId = this.#options.getDeviceId();
    if (!deviceId) return;
    try {
      const sessions = await this.#options.getSessions();
      if (this.#disposed || !this.#options.isEnabled()) return;
      const payload: SessionInventoryReport = {
        device_id: deviceId,
        mode: "replace",
        sessions: mapSessionInventory(sessions, this.#maxSessions),
      };
      await this.#options.sendReport(payload);
    } catch (error) {
      if (this.#options.isMethodNotFound?.(error) === true) {
        if (!this.#methodMissingLogged) {
          this.#methodMissingLogged = true;
          this.#options.onMethodMissing?.();
        }
        return;
      }
      this.#options.onError?.(error);
    }
  }

  #clearTimer(): void {
    if (this.#timer) {
      clearTimeout(this.#timer);
      this.#timer = null;
    }
  }
}
