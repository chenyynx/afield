import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";

import { DeviceOpsError, resolveUserPath } from "./device-ops.js";

export const WIKI_SEARCH_MAX_INDEX_FILES = 20_000;
export const WIKI_SEARCH_MAX_INDEX_BYTES = 2 * 1024 * 1024;
export const WIKI_SEARCH_REFRESH_CACHE_MS = 2_000;
export const WIKI_SEARCH_MAX_LIMIT = 50;
export const WIKI_SEARCH_MIN_SNIPPET_CHARS = 40;
export const WIKI_SEARCH_MAX_SNIPPET_CHARS = 300;

const SKIPPED_DIRS: ReadonlySet<string> = new Set([".trash", "node_modules"]);
const WINDOWS_DRIVE_RE = /^[A-Za-z]:/;

export type WikiSearchMode = "all" | "any" | "phrase";

export interface WikiSearchResultItem {
  path: string;
  title: string;
  snippet: string;
  score: number;
  modified_ms: number;
  size_bytes: number;
  sha256: string;
}

export interface WikiSearchResponse {
  path: string;
  query: string;
  mode: WikiSearchMode;
  folder: string;
  results: WikiSearchResultItem[];
  total: number;
  truncated: boolean;
  indexed_files: number;
}

export interface WikiSearchRequest {
  root: string;
  dataDir: string;
  query: string;
  folder?: string;
  limit?: number;
  offset?: number;
  snippetChars?: number;
  mode?: WikiSearchMode;
  /** Test hook; defaults to the 2 s refresh cache. */
  refreshCacheMs?: number;
  now?: () => number;
}

/** Index file for one vault root, kept in the connector data dir (never the vault). */
export function wikiIndexPath(dataDir: string, root: string): string {
  const digest = createHash("sha256").update(root, "utf8").digest("hex").slice(0, 16);
  return path.join(dataDir, "wiki-index", `${digest}.sqlite`);
}

let segmenter: Intl.Segmenter | undefined;

function segmentText(text: string): string {
  if (typeof Intl.Segmenter !== "function") return text;
  segmenter ??= new Intl.Segmenter("zh", { granularity: "word" });
  const parts: string[] = [];
  for (const part of segmenter.segment(text)) parts.push(part.segment);
  return parts.join(" ");
}

function titleFor(filePath: string, body: string): string {
  for (const line of body.split(/\r\n|\r|\n/)) {
    const stripped = line.trim();
    if (!stripped.startsWith("#")) continue;
    const title = stripped.replace(/^#+/, "").trim();
    if (title) return title;
  }
  const base = path.basename(filePath);
  const dot = base.lastIndexOf(".");
  return dot > 0 ? base.slice(0, dot) : base;
}

function walkNotes(root: string): { notes: string[]; truncated: boolean } {
  const notes: string[] = [];
  let truncated = false;
  const visit = (dir: string): void => {
    if (truncated) return;
    let dirents: fs.Dirent[];
    try {
      dirents = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    dirents.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    const subdirs: string[] = [];
    for (const dirent of dirents) {
      if (dirent.isSymbolicLink()) continue;
      if (dirent.isDirectory()) {
        if (SKIPPED_DIRS.has(dirent.name) || dirent.name.startsWith(".")) continue;
        subdirs.push(path.join(dir, dirent.name));
        continue;
      }
      if (!dirent.isFile()) continue;
      if (dirent.name.startsWith(".") || !dirent.name.toLowerCase().endsWith(".md")) continue;
      notes.push(path.join(dir, dirent.name));
      if (notes.length >= WIKI_SEARCH_MAX_INDEX_FILES) {
        truncated = true;
        return;
      }
    }
    for (const subdir of subdirs) {
      if (truncated) return;
      visit(subdir);
    }
  };
  visit(root);
  return { notes, truncated };
}

class WikiSearchIndex {
  readonly root: string;
  readonly indexPath: string;
  private lastRefresh: number | null = null;

  constructor(root: string, dataDir: string) {
    this.root = root;
    this.indexPath = wikiIndexPath(dataDir, root);
  }

  refresh(nowMs: number, cacheMs: number): void {
    if (
      cacheMs > 0 &&
      this.lastRefresh !== null &&
      nowMs - this.lastRefresh < cacheMs
    ) {
      return;
    }
    fs.mkdirSync(path.dirname(this.indexPath), { recursive: true });
    const db = new DatabaseSync(this.indexPath);
    try {
      db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=15000;");
      ensureSchema(db);
      const existing = new Map<string, { mtime_ms: number; size: number }>();
      const existingRows = db
        .prepare("SELECT path, mtime_ms, size FROM files")
        .all() as Array<{ path: string; mtime_ms: number; size: number }>;
      for (const row of existingRows) {
        existing.set(row.path, { mtime_ms: Number(row.mtime_ms), size: Number(row.size) });
      }
      const seen = new Set<string>();
      const { notes, truncated } = walkNotes(this.root);
      db.exec("BEGIN");
      try {
        for (const note of notes) {
          let stat: fs.Stats;
          try {
            stat = fs.statSync(note);
          } catch {
            continue;
          }
          if (!stat.isFile()) continue;
          const relative = path
            .relative(this.root, note)
            .split(path.sep)
            .join("/");
          seen.add(relative);
          const mtimeMs = Math.trunc(stat.mtimeMs);
          const size = stat.size;
          const prior = existing.get(relative);
          if (prior && prior.mtime_ms === mtimeMs && prior.size === size) continue;
          if (size > WIKI_SEARCH_MAX_INDEX_BYTES) continue;
          let body: string;
          try {
            body = fs.readFileSync(note, "utf8");
          } catch {
            continue;
          }
          const title = titleFor(note, body);
          const sha = createHash("sha256").update(body, "utf8").digest("hex");
          replaceRow(db, relative, mtimeMs, size, sha, title, body);
        }
        if (!truncated) {
          for (const relative of existing.keys()) {
            if (!seen.has(relative)) deleteRow(db, relative);
          }
        }
        db.exec("COMMIT");
      } catch (err) {
        try {
          db.exec("ROLLBACK");
        } catch {
          // ignore rollback failure
        }
        throw err;
      }
      this.lastRefresh = nowMs;
    } finally {
      db.close();
    }
  }
}

function ensureSchema(db: DatabaseSync): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS files (
      path TEXT PRIMARY KEY,
      mtime_ms INTEGER NOT NULL,
      size INTEGER NOT NULL,
      sha256 TEXT NOT NULL,
      title TEXT NOT NULL,
      body TEXT NOT NULL,
      indexed_at INTEGER NOT NULL
    );
    CREATE VIRTUAL TABLE IF NOT EXISTS fts_tri USING fts5(
      path UNINDEXED, title, body, tokenize='trigram'
    );
    CREATE VIRTUAL TABLE IF NOT EXISTS fts_seg USING fts5(
      path UNINDEXED, title, body, tokenize='unicode61'
    );
  `);
}

function replaceRow(
  db: DatabaseSync,
  relative: string,
  mtimeMs: number,
  size: number,
  sha: string,
  title: string,
  body: string,
): void {
  db.prepare("DELETE FROM fts_tri WHERE path = ?").run(relative);
  db.prepare("DELETE FROM fts_seg WHERE path = ?").run(relative);
  db.prepare("INSERT INTO fts_tri(path, title, body) VALUES (?, ?, ?)").run(
    relative,
    title,
    body,
  );
  db.prepare("INSERT INTO fts_seg(path, title, body) VALUES (?, ?, ?)").run(
    relative,
    title,
    segmentText(body),
  );
  db.prepare(
    `INSERT INTO files(path, mtime_ms, size, sha256, title, body, indexed_at)
     VALUES (?, ?, ?, ?, ?, ?, ?)
     ON CONFLICT(path) DO UPDATE SET
       mtime_ms=excluded.mtime_ms,
       size=excluded.size,
       sha256=excluded.sha256,
       title=excluded.title,
       body=excluded.body,
       indexed_at=excluded.indexed_at`,
  ).run(relative, mtimeMs, size, sha, title, body, Math.floor(Date.now() / 1000));
}

function deleteRow(db: DatabaseSync, relative: string): void {
  db.prepare("DELETE FROM fts_tri WHERE path = ?").run(relative);
  db.prepare("DELETE FROM fts_seg WHERE path = ?").run(relative);
  db.prepare("DELETE FROM files WHERE path = ?").run(relative);
}

const indexes = new Map<string, WikiSearchIndex>();

function getIndex(root: string, dataDir: string): WikiSearchIndex {
  const key = `${dataDir}\0${root}`;
  let index = indexes.get(key);
  if (!index) {
    index = new WikiSearchIndex(root, dataDir);
    indexes.set(key, index);
  }
  return index;
}

/** Drop cached index handles (tests / data dir teardown). */
export function resetWikiSearchIndexes(): void {
  indexes.clear();
}

function ftsQuery(query: string, mode: WikiSearchMode): string {
  const tokens = query.split(/\s+/).filter((token) => token.length > 0);
  if (tokens.length === 0) return '""';
  const quoted = tokens.map((token) => `"${token.replace(/"/g, '""')}"`);
  if (mode === "phrase") return `"${query.replace(/"/g, '""')}"`;
  if (mode === "any") return quoted.join(" OR ");
  return quoted.join(" AND ");
}

function snippetFor(body: string, query: string, maxChars: number): string {
  const normalized = body.replace(/\r\n/g, "\n");
  const lowered = normalized.toLowerCase();
  const tokens = query.split(/\s+/).filter((token) => token.length > 0);
  if (tokens.length === 0) tokens.push(query);
  let position = -1;
  let matched = "";
  for (const token of tokens) {
    const found = lowered.indexOf(token.toLowerCase());
    if (found >= 0 && (position < 0 || found < position)) {
      position = found;
      matched = token;
    }
  }
  if (position < 0) return normalized.slice(0, maxChars).trim();
  const start = Math.max(0, position - Math.floor(maxChars / 3));
  const end = Math.min(normalized.length, start + maxChars);
  let text = normalized.slice(start, end);
  if (matched) {
    const local = text.toLowerCase().indexOf(matched.toLowerCase());
    if (local >= 0) {
      text =
        text.slice(0, local) +
        "<mark>" +
        text.slice(local, local + matched.length) +
        "</mark>" +
        text.slice(local + matched.length);
    }
  }
  return text;
}

function normalizeFolder(root: string, raw: string): string {
  const normalizedRaw = raw.replace(/\\/g, "/").trim();
  if (!normalizedRaw || normalizedRaw === ".") return "";
  if (
    normalizedRaw.startsWith("/") ||
    normalizedRaw.startsWith("~") ||
    WINDOWS_DRIVE_RE.test(normalizedRaw)
  ) {
    throw new DeviceOpsError("invalid_argument", "folder must be relative to the root");
  }
  const parts = normalizedRaw.split("/").filter((part) => part.length > 0 && part !== ".");
  if (parts.some((part) => part === "..")) {
    throw new DeviceOpsError("invalid_argument", "folder must stay inside the root");
  }
  const folder = parts.join("/");
  if (!folder) return "";
  const resolved = path.resolve(root, ...parts);
  const relative = path.relative(root, resolved);
  if (relative.startsWith("..") || path.isAbsolute(relative)) {
    throw new DeviceOpsError("invalid_argument", "folder must stay inside the root");
  }
  return folder;
}

export function searchWikiNotes(request: WikiSearchRequest): WikiSearchResponse {
  const rawQuery = request.query;
  if (typeof rawQuery !== "string" || rawQuery.trim().length === 0) {
    throw new DeviceOpsError("invalid_argument", "query is required");
  }
  const root = resolveUserPath(request.root);
  let stat: fs.Stats;
  try {
    stat = fs.statSync(root);
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code === "ENOENT") {
      throw new DeviceOpsError("not_found", `no such file or directory: ${root}`);
    }
    throw new DeviceOpsError("invalid_path", `cannot search ${root}: ${code ?? "error"}`);
  }
  if (!stat.isDirectory()) {
    throw new DeviceOpsError("not_a_directory", `not a directory: ${root}`);
  }
  const folder = normalizeFolder(root, request.folder ?? "");
  const query = rawQuery;
  const limit = Math.min(Math.max(Math.trunc(request.limit ?? 20), 1), WIKI_SEARCH_MAX_LIMIT);
  const offset = Math.max(Math.trunc(request.offset ?? 0), 0);
  const snippetChars = Math.min(
    Math.max(Math.trunc(request.snippetChars ?? 200), WIKI_SEARCH_MIN_SNIPPET_CHARS),
    WIKI_SEARCH_MAX_SNIPPET_CHARS,
  );
  const mode: WikiSearchMode = request.mode ?? "all";
  const index = getIndex(root, request.dataDir);
  const nowFn = request.now ?? Date.now;
  index.refresh(nowFn(), request.refreshCacheMs ?? WIKI_SEARCH_REFRESH_CACHE_MS);

  const prefix = folder ? `${folder}/%` : "%";
  const db = new DatabaseSync(index.indexPath);
  try {
    ensureSchema(db);
    const scores = new Map<string, number>();
    const useLike = Array.from(query.trim()).length < 3;
    if (!useLike) {
      for (const table of ["fts_tri", "fts_seg"] as const) {
        try {
          const rows = db
            .prepare(
              `SELECT path, bm25(${table}) AS score
               FROM ${table}
               WHERE ${table} MATCH ? AND path LIKE ?
               ORDER BY score
               LIMIT 200`,
            )
            .all(ftsQuery(query, mode), prefix) as Array<{ path: string; score: number }>;
          for (const row of rows) {
            const current = scores.get(row.path);
            if (current === undefined || Number(row.score) < current) {
              scores.set(row.path, Number(row.score));
            }
          }
        } catch {
          // An FTS tokenizer error just falls through to the LIKE path below.
        }
      }
    }
    if (useLike || scores.size === 0) {
      const pattern = `%${query}%`;
      const rows = db
        .prepare(
          `SELECT path FROM files
           WHERE path LIKE ? AND (body LIKE ? OR title LIKE ?)
           ORDER BY mtime_ms DESC
           LIMIT 200`,
        )
        .all(prefix, pattern, pattern) as Array<{ path: string }>;
      for (const row of rows) {
        if (!scores.has(row.path)) scores.set(row.path, 0);
      }
    }
    const ordered = Array.from(scores.entries()).sort((a, b) => a[1] - b[1]);
    const total = ordered.length;
    const page = ordered.slice(offset, offset + limit);
    const results: WikiSearchResultItem[] = [];
    const rowStmt = db.prepare(
      "SELECT title, body, mtime_ms, size, sha256 FROM files WHERE path = ?",
    );
    for (const [relative, score] of page) {
      const row = rowStmt.get(relative) as
        | {
            title: string;
            body: string;
            mtime_ms: number;
            size: number;
            sha256: string;
          }
        | undefined;
      if (!row) continue;
      results.push({
        path: relative,
        title: row.title,
        snippet: snippetFor(row.body, query, snippetChars),
        score,
        modified_ms: Number(row.mtime_ms),
        size_bytes: Number(row.size),
        sha256: row.sha256,
      });
    }
    const countRow = db.prepare("SELECT COUNT(*) AS count FROM files").get() as
      | { count: number }
      | undefined;
    return {
      path: root,
      query,
      mode,
      folder,
      results,
      total,
      truncated: offset + results.length < total,
      indexed_files: Number(countRow?.count ?? 0),
    };
  } finally {
    db.close();
  }
}
