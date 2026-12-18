import fs from "node:fs";
import path from "node:path";

import { DeviceOpsError, resolveUserPath } from "./device-ops.js";

export const WIKI_WATCH_DEBOUNCE_MS = 300;
export const WIKI_WATCH_MAX_PATHS = 64;
export const WIKI_WATCH_RETRY_MS = 5_000;

const WIKI_WATCH_SKIPPED_DIRS: ReadonlySet<string> = new Set([".trash", "node_modules"]);

export interface WikiWatchEvent {
  kind: "changes" | "resync";
  paths: string[];
  count: number;
  at: string;
}

export interface WikiWatchOptions {
  debounceMs?: number;
  maxPaths?: number;
  retryMs?: number;
  now?: () => Date;
}

/**
 * One directory-tree watcher for `fs_watch`.
 *
 * Native filesystem notifications are only hints; the phone always re-scans
 * the vault. Hidden names, `.trash` and `node_modules` are ignored relative
 * to the watched root (a vault under a hidden ancestor still works). A batch
 * that exceeds `maxPaths` paths or events becomes a `resync` with no paths,
 * and a watcher error schedules a retry while emitting a `resync`.
 */
export class WikiWatchSession {
  readonly root: string;
  private readonly debounceMs: number;
  private readonly maxPaths: number;
  private readonly retryMs: number;
  private readonly now: () => Date;
  private readonly emitEvent: (event: WikiWatchEvent) => void;
  private watcher: fs.FSWatcher | undefined;
  private flushTimer: NodeJS.Timeout | undefined;
  private retryTimer: NodeJS.Timeout | undefined;
  private readonly pending = new Set<string>();
  private pendingCount = 0;
  private resync = false;
  private stopped = false;

  constructor(
    root: string,
    emit: (event: WikiWatchEvent) => void,
    options: WikiWatchOptions = {},
  ) {
    this.root = resolveUserPath(root);
    this.emitEvent = emit;
    this.debounceMs = options.debounceMs ?? WIKI_WATCH_DEBOUNCE_MS;
    this.maxPaths = options.maxPaths ?? WIKI_WATCH_MAX_PATHS;
    this.retryMs = options.retryMs ?? WIKI_WATCH_RETRY_MS;
    this.now = options.now ?? (() => new Date());
  }

  async start(): Promise<void> {
    let stat: fs.Stats;
    try {
      stat = await fs.promises.stat(this.root);
    } catch (err) {
      const code = (err as NodeJS.ErrnoException).code;
      if (code === "ENOENT") {
        throw new DeviceOpsError("not_found", `no such file or directory: ${this.root}`);
      }
      if (code === "ENOTDIR") {
        throw new DeviceOpsError("not_a_directory", `not a directory: ${this.root}`);
      }
      throw new DeviceOpsError("invalid_path", `cannot watch ${this.root}: ${code ?? "error"}`);
    }
    if (!stat.isDirectory()) {
      throw new DeviceOpsError("not_a_directory", `not a directory: ${this.root}`);
    }
    this.openWatcher();
  }

  stop(): void {
    this.stopped = true;
    if (this.flushTimer) {
      clearTimeout(this.flushTimer);
      this.flushTimer = undefined;
    }
    if (this.retryTimer) {
      clearTimeout(this.retryTimer);
      this.retryTimer = undefined;
    }
    this.closeWatcher();
    this.pending.clear();
    this.pendingCount = 0;
    this.resync = false;
  }

  private openWatcher(): void {
    if (this.stopped) return;
    try {
      const watcher = fs.watch(this.root, { recursive: true }, (_event, filename) => {
        this.onRawEvent(filename);
      });
      watcher.on("error", () => this.onWatcherError());
      this.watcher = watcher;
    } catch {
      this.onWatcherError();
    }
  }

  private closeWatcher(): void {
    const watcher = this.watcher;
    this.watcher = undefined;
    if (!watcher) return;
    watcher.removeAllListeners();
    try {
      watcher.close();
    } catch {
      // already closed
    }
  }

  private onRawEvent(filename: string | Buffer | null): void {
    if (this.stopped) return;
    if (filename === null) {
      this.resync = true;
      this.scheduleFlush();
      return;
    }
    const relative = this.relativePath(filename.toString());
    if (relative === null) return;
    this.pendingCount += 1;
    if (this.pending.size < this.maxPaths) {
      this.pending.add(relative);
    } else if (!this.pending.has(relative)) {
      this.resync = true;
    }
    if (this.pendingCount > this.maxPaths) {
      this.resync = true;
    }
    this.scheduleFlush();
  }

  private relativePath(raw: string): string | null {
    if (!raw) return null;
    let full: string;
    try {
      full = path.join(this.root, raw);
    } catch {
      return null;
    }
    let relative = path.relative(this.root, full);
    if (!relative || relative === "." || relative.startsWith("..") || path.isAbsolute(relative)) {
      return null;
    }
    relative = relative.split(path.sep).join("/");
    const parts = relative.split("/").filter((part) => part.length > 0);
    if (parts.length === 0) return null;
    for (const part of parts) {
      if (WIKI_WATCH_SKIPPED_DIRS.has(part) || part.startsWith(".")) return null;
    }
    return parts.join("/");
  }

  private scheduleFlush(): void {
    if (this.stopped || this.flushTimer) return;
    this.flushTimer = setTimeout(() => {
      this.flushTimer = undefined;
      this.flush();
    }, this.debounceMs);
    this.flushTimer.unref?.();
  }

  private flush(): void {
    if (this.stopped) return;
    if (this.pendingCount === 0 && !this.resync) return;
    const count = this.pendingCount;
    const resync = this.resync || count > this.maxPaths;
    const paths = resync ? [] : Array.from(this.pending).sort();
    this.pending.clear();
    this.pendingCount = 0;
    this.resync = false;
    this.emitEvent({
      kind: resync ? "resync" : "changes",
      paths,
      count,
      at: this.now().toISOString(),
    });
  }

  private onWatcherError(): void {
    this.closeWatcher();
    if (this.stopped) return;
    this.resync = true;
    this.scheduleFlush();
    if (this.retryTimer) return;
    this.retryTimer = setTimeout(() => {
      this.retryTimer = undefined;
      this.openWatcher();
    }, this.retryMs);
    this.retryTimer.unref?.();
  }
}
