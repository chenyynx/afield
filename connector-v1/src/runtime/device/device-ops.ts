import { execFile } from "node:child_process";
import { createDecipheriv, createHash, randomBytes, type DecipherGCM } from "node:crypto";
import { createReadStream, type Dirent, type Stats } from "node:fs";
import * as fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { ReadableStream } from "node:stream/web";
import { pathToFileURL } from "node:url";

import { MeshCallError } from "meshcall";

import { inheritedEnv } from "../../common/child-env.js";

export type DevicePlatform = "macos" | "linux" | "windows";

export type DeviceOpsErrorCode =
  | "invalid_argument"
  | "invalid_path"
  | "not_found"
  | "permission_denied"
  | "not_a_directory"
  | "is_a_directory"
  | "not_a_regular_file"
  | "already_exists"
  | "stale"
  | "file_too_large"
  | "attachment_too_large"
  | "drive_failed"
  | "integrity_failed"
  | "invalid_encoding"
  | "git_unavailable"
  | "git_failed";

export class DeviceOpsError extends Error {
  readonly code: DeviceOpsErrorCode;

  constructor(code: DeviceOpsErrorCode, message: string, options?: { cause?: unknown }) {
    super(`${code}: ${message}`, options);
    this.name = "DeviceOpsError";
    this.code = code;
  }
}

export function toDeviceMeshCallError(err: unknown): MeshCallError {
  if (err instanceof MeshCallError) {
    return err;
  }
  if (err instanceof DeviceOpsError) {
    switch (err.code) {
      case "not_found":
        return new MeshCallError("not_found", err.message, {
          retryable: false,
          details: { reason: err.code },
        });
      case "permission_denied":
        return new MeshCallError("permission_denied", err.message, {
          retryable: false,
          details: { reason: err.code },
        });
      case "already_exists":
        return new MeshCallError("already_exists", err.message, {
          retryable: false,
          details: { reason: err.code },
        });
      case "stale":
        return new MeshCallError("failed_precondition", err.message, {
          retryable: false,
          details: { reason: err.code },
        });
      case "file_too_large":
      case "attachment_too_large":
        return new MeshCallError("resource_exhausted", err.message, {
          retryable: false,
          details: { reason: err.code },
        });
      case "integrity_failed":
      case "not_a_directory":
      case "is_a_directory":
      case "not_a_regular_file":
        return new MeshCallError("failed_precondition", err.message, {
          retryable: false,
          details: { reason: err.code },
        });
      case "git_unavailable":
      case "drive_failed":
        return new MeshCallError("unavailable", err.message, {
          retryable: err.code === "drive_failed",
          details: { reason: err.code },
        });
      case "git_failed":
        return new MeshCallError("failed_precondition", err.message, {
          retryable: false,
          details: { reason: err.code },
        });
      case "invalid_argument":
      case "invalid_path":
      case "invalid_encoding":
      default:
        return new MeshCallError("invalid_argument", err.message, {
          retryable: false,
          details: { reason: err.code },
        });
    }
  }
  if (err instanceof RangeError) {
    return new MeshCallError("invalid_argument", err.message, {
      retryable: false,
      details: { reason: "invalid_argument" },
    });
  }
  throw err;
}

export const MAX_FS_READ_BYTES = 5 * 1024 * 1024; // 5 MiB per fs_read chunk
export const MAX_FS_WRITE_BYTES = 8 * 1024 * 1024; // 8 MiB
export const MAX_FS_UPLOAD_CHUNK_BYTES = 512 * 1024; // 512 KiB per fs_upload chunk
export const MAX_FS_UPLOAD_BYTES = 100 * 1024 * 1024; // 100 MiB total per upload
/** Hidden name an upload lives under until it is renamed to the final path. */
export const UPLOAD_SIDECAR_PREFIX = ".afield-upload-";
/** Notes bigger than this are not parsed for wikilinks during a walk. */
export const MAX_WIKI_LINK_BYTES = 8 * 1024 * 1024;
export const DEFAULT_FS_WALK_MAX_FILES = 20_000;
export const MAX_FS_WALK_FILES = 20_000;
const SKIPPED_WALK_DIRS: ReadonlySet<string> = new Set(["node_modules"]);
/**
 * Swift's `CharacterSet.whitespaces` (U+0009, U+0020, U+00A0, U+1680,
 * U+2000–U+200A, U+202F, U+205F, U+3000). JavaScript's `trim()` also strips
 * form feed/vertical tab, which flips the fence detection of the iOS parser.
 */
const WIKI_WHITESPACE = new Set(
  Array.from(
    "\t                　",
  ),
);
export const TRASH_MANIFEST_NAME = ".afield-trash.json";
export const MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024; // 10 MiB direct RPC attachment cap
export const DEFAULT_MAX_DRIVE_FILE_BYTES = 2 * 1024 * 1024 * 1024; // 2 GiB fallback for downloads
export const DEFAULT_DRIVE_TRANSFER_TIMEOUT_MS = 30 * 60_000; // 30 minutes upper bound per drive transfer
export const DEFAULT_FS_LIST_MAX_ENTRIES = 5000;
export const DEFAULT_GIT_DIFF_MAX_BYTES = 512 * 1024; // 512 KiB

const GIT_TIMEOUT_MS = 15_000;
const GIT_STATUS_MAX_BYTES = 32 * 1024 * 1024;
const GIT_SAFE_CONFIG = [
  "-c",
  "core.fsmonitor=false",
  "-c",
  "core.quotepath=false",
  "-c",
  "color.ui=false",
];
const BASE64_RE = /^[A-Za-z0-9+/]*={0,2}$/;
const SHA256_HEX_RE = /^[0-9a-fA-F]{64}$/;
const SESSION_DIR_RE = /^[A-Za-z0-9._-]{1,128}$/;
const IS_POSIX = process.platform !== "win32";

export const WINDOWS_DRIVES_ROOT = "/";
const WINDOWS_DRIVE_LETTER_RE = /^[A-Za-z]:$/;
const WINDOWS_DRIVE_ROOT_RE = /^[A-Za-z]:[\\/]+$/;
const WINDOWS_DRIVE_PREFIX_RE = /^([A-Za-z]):([\\/])/;
const WINDOWS_URI_DRIVE_RE = /^[\\/]([A-Za-z]:(?:[\\/]|$).*)$/;

export function devicePlatform(platform: NodeJS.Platform = process.platform): DevicePlatform {
  if (platform === "darwin") return "macos";
  if (platform === "win32") return "windows";
  return "linux";
}

/**
 * Normalize user-typed paths before `path.resolve`:
 * - strips surrounding whitespace and matching outer quotes (e.g. Windows Explorer "Copy as path")
 * - expands bare Windows drive letters (`D:` -> `D:\`) so `path.resolve` never treats them as drive-relative
 * - uppercases Windows drive letters (`d:\code` -> `D:\code`) for consistent project/cache keys
 */
export function normalizeWindowsInputPath(
  input: string,
  platform: NodeJS.Platform = process.platform,
): string {
  let trimmed = input.trim();
  if (
    trimmed.length >= 2 &&
    ((trimmed.startsWith('"') && trimmed.endsWith('"')) ||
      (trimmed.startsWith("'") && trimmed.endsWith("'")))
  ) {
    trimmed = trimmed.slice(1, -1).trim();
  }
  if (platform !== "win32") return trimmed;
  // Tolerate RFC 8089 URI-style Windows paths (`/D:/foo`, `\d:\foo`) from older/mobile clients,
  // while preserving UNC paths (`//server/share`, `\\server\share`).
  const uriDrive = WINDOWS_URI_DRIVE_RE.exec(trimmed);
  if (uriDrive) {
    trimmed = uriDrive[1]!;
  }
  if (WINDOWS_DRIVE_LETTER_RE.test(trimmed) || WINDOWS_DRIVE_ROOT_RE.test(trimmed)) {
    return `${trimmed[0]!.toUpperCase()}:\\`;
  }
  const prefix = WINDOWS_DRIVE_PREFIX_RE.exec(trimmed);
  if (prefix) {
    return `${prefix[1]!.toUpperCase()}:${prefix[2]}${trimmed.slice(3)}`;
  }
  return trimmed;
}

export function isWindowsDrivesRootInput(
  input: string,
  platform: NodeJS.Platform = process.platform,
): boolean {
  if (platform !== "win32") return false;
  const trimmed = input.trim();
  return trimmed === "/" || trimmed === "\\";
}

export function resolveUserPath(
  input: string,
  baseDir: string = os.homedir(),
  platform: NodeJS.Platform = process.platform,
): string {
  if (typeof input !== "string" || input.trim().length === 0) {
    throw new DeviceOpsError("invalid_path", "path must be a non-empty string");
  }
  if (input.includes("\0")) {
    throw new DeviceOpsError("invalid_path", "path must not contain NUL bytes");
  }
  const pathImpl = platform === "win32" ? path.win32 : path;
  let expanded = normalizeWindowsInputPath(input, platform);
  if (!expanded) {
    throw new DeviceOpsError("invalid_path", "path must be a non-empty string");
  }
  if (expanded === "~") {
    expanded = baseDir;
  } else if (expanded.startsWith("~/") || expanded.startsWith("~\\")) {
    expanded = pathImpl.join(baseDir, expanded.slice(2));
  }
  let resolved = pathImpl.resolve(baseDir, expanded);
  if (platform === "win32") {
    const prefix = WINDOWS_DRIVE_PREFIX_RE.exec(resolved);
    if (prefix) {
      resolved = `${prefix[1]!.toUpperCase()}:${prefix[2]}${resolved.slice(3)}`;
    }
  }
  return resolved;
}

function mapFsError(err: unknown, target: string): DeviceOpsError {
  if (err instanceof DeviceOpsError) return err;
  const code = (err as NodeJS.ErrnoException | undefined)?.code;
  switch (code) {
    case "ENOENT":
      return new DeviceOpsError("not_found", `no such file or directory: ${target}`, { cause: err });
    case "EACCES":
    case "EPERM":
      return new DeviceOpsError("permission_denied", `permission denied: ${target}`, { cause: err });
    case "ENOTDIR":
      return new DeviceOpsError("not_a_directory", `not a directory: ${target}`, { cause: err });
    case "EISDIR":
      return new DeviceOpsError("is_a_directory", `is a directory: ${target}`, { cause: err });
    case "EEXIST":
    case "ENOTEMPTY":
      return new DeviceOpsError("already_exists", `already exists: ${target}`, { cause: err });
    default:
      return new DeviceOpsError("invalid_path", `${code ?? "fs_error"}: ${target}`, { cause: err });
  }
}

function requirePositiveInt(value: unknown, name: string): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value <= 0) {
    throw new DeviceOpsError("invalid_argument", `${name} must be a positive integer`);
  }
  return value;
}

function decodeBase64Bounded(
  input: string,
  maxBytes: number,
  tooLargeCode: DeviceOpsErrorCode,
): Buffer {
  const compact = input.replace(/\s+/g, "");
  if (compact.length % 4 === 1 || !BASE64_RE.test(compact)) {
    throw new DeviceOpsError("invalid_encoding", "payload is not valid base64");
  }
  const padding = compact.endsWith("==") ? 2 : compact.endsWith("=") ? 1 : 0;
  const estimated = Math.floor((compact.length * 3) / 4) - padding;
  if (estimated > maxBytes) {
    throw new DeviceOpsError(
      tooLargeCode,
      `decoded payload is ${estimated} bytes, exceeding the ${maxBytes}-byte cap`,
    );
  }
  const decoded = Buffer.from(compact, "base64");
  if (decoded.byteLength > maxBytes) {
    throw new DeviceOpsError(
      tooLargeCode,
      `decoded payload is ${decoded.byteLength} bytes, exceeding the ${maxBytes}-byte cap`,
    );
  }
  return decoded;
}

function decodeUtf8Text(bytes: Uint8Array): string | null {
  if (bytes.includes(0)) return null;
  try {
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
  } catch {
    return null;
  }
}

function sha256Hex(data: Uint8Array): string {
  return createHash("sha256").update(data).digest("hex");
}

// ---------------------------------------------------------------------------
// Symmetrical FS operations
// ---------------------------------------------------------------------------

export interface FsEntry {
  name: string;
  path: string;
  kind: "dir" | "file" | "symlink" | "other";
  is_dir: boolean;
  is_symlink: boolean;
  size_bytes: number;
  mtime: string | null;
}

export interface FsListResult {
  path: string;
  parent: string | null;
  entries: FsEntry[];
  truncated: boolean;
}

export interface FsListOptions {
  showHidden?: boolean;
  maxEntries?: number;
  /** Internal overrides for cross-platform unit testing. */
  platform?: NodeJS.Platform;
  baseDir?: string;
  probeDrive?: (driveRoot: string) => Promise<boolean>;
}

/**
 * Enumerate existing Windows drive roots (`A:\`–`Z:\`) via parallel `fs.stat` probes (works on all
 * Windows 10/11 releases including 24H2 where `wmic` was removed, with zero subprocess spawning).
 */
export async function listWindowsDrives(
  probeDrive: (driveRoot: string) => Promise<boolean> = async (driveRoot) => {
    try {
      const st = await fs.stat(driveRoot);
      return st.isDirectory();
    } catch {
      return false;
    }
  },
): Promise<FsEntry[]> {
  const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".split("");
  const found = await Promise.all(
    letters.map(async (letter) => {
      const root = `${letter}:\\`;
      return (await probeDrive(root)) ? root : null;
    }),
  );
  return found
    .filter((root): root is string => root !== null)
    .map((root) => ({
      name: root,
      path: root,
      kind: "dir" as const,
      is_dir: true,
      is_symlink: false,
      size_bytes: 0,
      mtime: null,
    }));
}

export function parentPathForFsList(
  target: string,
  platform: NodeJS.Platform = process.platform,
): string | null {
  const pathImpl = platform === "win32" ? path.win32 : path;
  const dirname = pathImpl.dirname(target);
  if (dirname !== target) return dirname;
  // At a Windows drive root (`C:\`, `D:\`), going up reveals the virtual drives list (`/`).
  if (platform === "win32" && /^[A-Za-z]:\\$/.test(target)) {
    return WINDOWS_DRIVES_ROOT;
  }
  return null;
}

async function describeDirEntry(dir: string, dirent: Dirent): Promise<FsEntry> {
  const full = path.join(dir, dirent.name);
  const isSymlink = dirent.isSymbolicLink();
  let stat: Stats | undefined;
  try {
    stat = await fs.stat(full);
  } catch {
    stat = undefined;
  }
  const isDir = stat ? stat.isDirectory() : dirent.isDirectory();
  const kind: FsEntry["kind"] = isSymlink
    ? "symlink"
    : isDir
      ? "dir"
      : stat?.isFile() || dirent.isFile()
        ? "file"
        : "other";
  return {
    name: dirent.name,
    path: full,
    kind,
    is_dir: isDir,
    is_symlink: isSymlink,
    size_bytes: stat && stat.isFile() ? stat.size : 0,
    mtime: stat ? stat.mtime.toISOString() : null,
  };
}

export async function fsList(dirPath: string, opts: FsListOptions = {}): Promise<FsListResult> {
  const platform = opts.platform ?? process.platform;
  if (isWindowsDrivesRootInput(dirPath, platform)) {
    const entries = await listWindowsDrives(opts.probeDrive);
    return {
      path: WINDOWS_DRIVES_ROOT,
      parent: null,
      entries,
      truncated: false,
    };
  }

  const target = resolveUserPath(dirPath, opts.baseDir ?? os.homedir(), platform);
  const showHidden = opts.showHidden ?? false;
  const maxEntries = requirePositiveInt(
    opts.maxEntries ?? DEFAULT_FS_LIST_MAX_ENTRIES,
    "maxEntries",
  );

  let dirents: Dirent[];
  try {
    dirents = await fs.readdir(target, { withFileTypes: true });
  } catch (err) {
    throw mapFsError(err, target);
  }

  const visible = showHidden ? dirents : dirents.filter((d) => !d.name.startsWith("."));
  visible.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));

  const truncated = visible.length > maxEntries;
  const selected = truncated ? visible.slice(0, maxEntries) : visible;

  const entries: FsEntry[] = [];
  const BATCH = 64;
  for (let i = 0; i < selected.length; i += BATCH) {
    const batch = selected.slice(i, i + BATCH);
    entries.push(...(await Promise.all(batch.map((d) => describeDirEntry(target, d)))));
  }

  entries.sort((a, b) => {
    if (a.is_dir !== b.is_dir) return a.is_dir ? -1 : 1;
    return a.name.localeCompare(b.name);
  });

  return {
    path: target,
    parent: parentPathForFsList(target, platform),
    entries,
    truncated,
  };
}

export interface FsSearchResult {
  root: string;
  entries: FsEntry[];
  truncated: boolean;
}

export interface FsSearchOptions {
  showHidden?: boolean;
  maxResults?: number;
}

const FS_SEARCH_MAX_RESULTS = 50;
const FS_SEARCH_MAX_VISITED = 20000;
const FS_SEARCH_MAX_DEPTH = 12;
/** Heavy directories that are almost never what someone is searching for by hand. */
const FS_SEARCH_SKIP_DIRS: ReadonlySet<string> = new Set([
  ".git",
  "node_modules",
  ".venv",
  "venv",
  "dist",
  "build",
  "target",
  ".next",
  ".turbo",
  ".cache",
  "__pycache__",
  ".mypy_cache",
  ".pytest_cache",
]);

/**
 * Find files and directories whose name contains `query`, breadth-first under `cwd`. Bounded by depth, visited
 * entries and results so a search over a home directory stays fast; heavy build and VCS folders are not entered.
 */
export async function fsSearch(
  cwd: string,
  query: string,
  opts: FsSearchOptions = {},
): Promise<FsSearchResult> {
  const root = resolveUserPath(cwd);
  const needle = query.trim().toLowerCase();
  if (!needle) return { root, entries: [], truncated: false };
  const showHidden = opts.showHidden ?? false;
  const maxResults = requirePositiveInt(opts.maxResults ?? FS_SEARCH_MAX_RESULTS, "maxResults");

  const results: FsEntry[] = [];
  let visited = 0;
  let truncated = false;
  const queue: { dir: string; depth: number }[] = [{ dir: root, depth: 0 }];
  while (queue.length > 0 && !truncated) {
    const { dir, depth } = queue.shift()!;
    let dirents: Dirent[];
    try {
      dirents = await fs.readdir(dir, { withFileTypes: true });
    } catch {
      continue;
    }
    dirents.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    for (const d of dirents) {
      if (visited >= FS_SEARCH_MAX_VISITED) {
        truncated = true;
        break;
      }
      if (!showHidden && d.name.startsWith(".")) continue;
      visited += 1;
      if (d.name.toLowerCase().includes(needle)) {
        results.push(await describeDirEntry(dir, d));
        if (results.length >= maxResults) {
          truncated = true;
          break;
        }
      }
      if (d.isDirectory() && depth < FS_SEARCH_MAX_DEPTH && !FS_SEARCH_SKIP_DIRS.has(d.name)) {
        queue.push({ dir: path.join(dir, d.name), depth: depth + 1 });
      }
    }
  }
  results.sort((a, b) => {
    if (a.is_dir !== b.is_dir) return a.is_dir ? -1 : 1;
    return a.path.localeCompare(b.path);
  });
  return { root, entries: results, truncated };
}

export interface FsStatResult {
  path: string;
  name: string;
  kind: FsEntry["kind"];
  is_dir: boolean;
  is_file: boolean;
  size_bytes: number;
  mtime: string;
  sha256: string | null;
}

async function hashFileSha256(filePath: string): Promise<string> {
  return new Promise<string>((resolve, reject) => {
    const hash = createHash("sha256");
    const stream = createReadStream(filePath);
    stream.on("data", (chunk) => hash.update(chunk));
    stream.on("error", reject);
    stream.on("end", () => resolve(hash.digest("hex")));
  });
}

export async function fsStat(
  filePath: string,
  opts: { includeSha256?: boolean } = {},
): Promise<FsStatResult> {
  const target = resolveUserPath(filePath);
  let stat: Stats;
  try {
    stat = await fs.stat(target);
  } catch (err) {
    throw mapFsError(err, target);
  }
  const kind: FsEntry["kind"] = stat.isDirectory()
    ? "dir"
    : stat.isFile()
      ? "file"
      : stat.isSymbolicLink()
        ? "symlink"
        : "other";
  let sha256: string | null = null;
  if (opts.includeSha256 && stat.isFile()) {
    try {
      sha256 = await hashFileSha256(target);
    } catch (err) {
      throw mapFsError(err, target);
    }
  }
  const base = path.basename(target) || target;
  return {
    path: target,
    name: base,
    kind,
    is_dir: stat.isDirectory(),
    is_file: stat.isFile(),
    size_bytes: stat.isFile() ? stat.size : 0,
    mtime: stat.mtime.toISOString(),
    sha256,
  };
}

export interface FsReadResult {
  path: string;
  encoding: "utf8" | "base64";
  content: string;
  size_bytes: number;
  offset_bytes: number;
  bytes_read: number;
  truncated: boolean;
  eof: boolean;
  mtime: string;
}

export async function fsRead(
  filePath: string,
  maxBytes?: number,
  offsetBytes?: number,
): Promise<FsReadResult> {
  const target = resolveUserPath(filePath);
  const effectiveCap =
    maxBytes === undefined
      ? MAX_FS_READ_BYTES
      : Math.min(requirePositiveInt(maxBytes, "max_bytes"), MAX_FS_READ_BYTES);
  const offset = offsetBytes ?? 0;
  if (!Number.isInteger(offset) || offset < 0) {
    throw new DeviceOpsError("invalid_argument", "offset_bytes must be a non-negative integer");
  }

  let stat: Stats;
  try {
    stat = await fs.stat(target);
  } catch (err) {
    throw mapFsError(err, target);
  }

  if (stat.isDirectory()) {
    throw new DeviceOpsError("is_a_directory", `is a directory: ${target}`);
  }
  if (!stat.isFile()) {
    throw new DeviceOpsError("not_a_regular_file", `not a regular file: ${target}`);
  }

  const remaining = Math.max(0, stat.size - offset);
  const toRead = Math.min(effectiveCap, remaining);
  const buffer = Buffer.alloc(toRead);
  let bytesRead = 0;

  if (toRead > 0) {
    let handle: fs.FileHandle;
    try {
      handle = await fs.open(target, "r");
    } catch (err) {
      throw mapFsError(err, target);
    }
    try {
      while (bytesRead < toRead) {
        const res = await handle.read(buffer, bytesRead, toRead - bytesRead, offset + bytesRead);
        if (res.bytesRead === 0) break;
        bytesRead += res.bytesRead;
      }
    } finally {
      await handle.close();
    }
  }

  const slice = buffer.subarray(0, bytesRead);
  // Chunk reads after byte 0 are always encoded as base64 so binary/UTF-8 multi-byte chunk boundaries stay lossless.
  const utf8 = offset === 0 ? decodeUtf8Text(slice) : null;
  const endOffset = offset + bytesRead;
  const eof = endOffset >= stat.size;
  return {
    path: target,
    encoding: utf8 === null ? "base64" : "utf8",
    content: utf8 ?? slice.toString("base64"),
    size_bytes: stat.size,
    offset_bytes: offset,
    bytes_read: bytesRead,
    truncated: !eof,
    eof,
    mtime: stat.mtime.toISOString(),
  };
}

export interface FsWriteResult {
  path: string;
  size_bytes: number;
  mtime: string;
  sha256: string;
}

async function atomicWriteUserFile(
  filePath: string,
  data: Uint8Array,
  mode?: number,
): Promise<void> {
  const dir = path.dirname(filePath);
  const tmpPath = path.join(dir, `.afield-tmp-${randomBytes(8).toString("hex")}`);
  let handle: fs.FileHandle | undefined;
  try {
    handle = await fs.open(tmpPath, "wx", mode ?? 0o644);
    await handle.writeFile(data);
    await handle.sync();
    await handle.close();
    handle = undefined;
    if (IS_POSIX && mode !== undefined) {
      await fs.chmod(tmpPath, mode);
    }
    await fs.rename(tmpPath, filePath);
  } catch (err) {
    if (handle) {
      await handle.close().catch(() => undefined);
    }
    await fs.unlink(tmpPath).catch(() => undefined);
    throw err;
  }
}

export interface FsWriteOptions {
  /** Maximum decoded payload bytes; defaults to MAX_FS_WRITE_BYTES. */
  maxBytes?: number;
  /**
   * Optional optimistic-concurrency guard: `""` is create-only (fails with
   * `stale` when the file already exists); a sha256 hex digest requires the
   * file to exist with that digest (legacy fs/write `ifMatch` contract).
   */
  ifMatch?: string;
}

export async function fsWrite(
  filePath: string,
  content: string,
  encoding: "utf8" | "base64" = "utf8",
  options: FsWriteOptions = {},
): Promise<FsWriteResult> {
  const requested = resolveUserPath(filePath);
  const cap = requirePositiveInt(options.maxBytes ?? MAX_FS_WRITE_BYTES, "maxBytes");
  if (typeof content !== "string") {
    throw new DeviceOpsError("invalid_argument", "content must be a string");
  }
  if (encoding !== "utf8" && encoding !== "base64") {
    throw new DeviceOpsError("invalid_encoding", 'encoding must be "utf8" or "base64"');
  }
  if (options.ifMatch !== undefined && options.ifMatch !== "" && !SHA256_HEX_RE.test(options.ifMatch)) {
    throw new DeviceOpsError("invalid_argument", "ifMatch must be a sha256 hex string");
  }

  const data =
    encoding === "utf8"
      ? Buffer.from(content, "utf8")
      : decodeBase64Bounded(content, cap, "file_too_large");

  if (data.byteLength > cap) {
    throw new DeviceOpsError(
      "file_too_large",
      `content is ${data.byteLength} bytes, exceeding the ${cap}-byte cap`,
    );
  }

  const parent = path.dirname(requested);
  try {
    const parentStat = await fs.stat(parent);
    if (!parentStat.isDirectory()) {
      throw new DeviceOpsError("not_a_directory", `not a directory: ${parent}`);
    }
  } catch (err) {
    if (err instanceof DeviceOpsError) throw err;
    throw mapFsError(err, parent);
  }

  let target = requested;
  let existingMode: number | undefined;
  let targetExists = false;
  try {
    const stat = await fs.lstat(requested);
    if (stat.isSymbolicLink()) {
      throw new DeviceOpsError(
        "not_a_regular_file",
        `refusing to write through a symlink: ${requested}`,
      );
    }
    if (stat.isDirectory()) {
      throw new DeviceOpsError("is_a_directory", `is a directory: ${requested}`);
    }
    if (!stat.isFile()) {
      throw new DeviceOpsError("not_a_regular_file", `not a regular file: ${requested}`);
    }
    existingMode = stat.mode & 0o777;
    targetExists = true;
  } catch (err) {
    if (err instanceof DeviceOpsError) throw err;
    if ((err as NodeJS.ErrnoException).code !== "ENOENT") {
      throw mapFsError(err, requested);
    }
  }

  if (options.ifMatch !== undefined) {
    const expected = options.ifMatch;
    if (expected === "") {
      if (targetExists) {
        throw new DeviceOpsError("stale", `file already exists (create-only write): ${target}`);
      }
    } else if (!targetExists) {
      throw new DeviceOpsError("stale", `file disappeared (expected sha256=${expected})`);
    } else {
      let currentHash: string;
      try {
        currentHash = await hashFileSha256(target);
      } catch (err) {
        throw mapFsError(err, target);
      }
      if (currentHash.toLowerCase() !== expected.toLowerCase()) {
        throw new DeviceOpsError(
          "stale",
          `file changed on disk (expected sha256=${expected}, found sha256=${currentHash})`,
        );
      }
    }
  }

  try {
    await atomicWriteUserFile(target, data, existingMode);
    const stat = await fs.stat(target);
    return {
      path: target,
      size_bytes: stat.size,
      mtime: stat.mtime.toISOString(),
      sha256: sha256Hex(data),
    };
  } catch (err) {
    throw mapFsError(err, target);
  }
}

// ---------------------------------------------------------------------------
// File-tree mutations and walking (v1 file slice)
// ---------------------------------------------------------------------------

export interface FsMkdirResult {
  path: string;
}

export interface FsMoveResult {
  path: string;
  previous_path: string;
}

export interface FsTrashResult {
  path: string;
  previous_path: string;
  relative_path: string;
  batch: string;
}

export interface FsDeleteResult {
  path: string;
  deleted: boolean;
}

export interface FsUploadResult {
  path: string;
  size_bytes: number;
  done: boolean;
}

export interface FsWalkFile {
  path: string;
  relative_path: string;
  name: string;
  size_bytes: number;
  modified_ms: number;
  links?: string[];
}

export interface FsWalkDir {
  path: string;
  relative_path: string;
}

export interface FsWalkResult {
  path: string;
  files: FsWalkFile[];
  truncated: boolean;
  dirs?: FsWalkDir[];
}

export interface FsWalkOptions {
  extensions?: string[];
  maxFiles?: number;
  skipHidden?: boolean;
  includeLinks?: boolean;
  includeDirs?: boolean;
}

function resolvePathAgainstRoot(root: string, input: string): string {
  const pathImpl = process.platform === "win32" ? path.win32 : path;
  const expanded = normalizeWindowsInputPath(input);
  if (
    expanded === "~" ||
    expanded.startsWith("~/") ||
    expanded.startsWith("~\\") ||
    pathImpl.isAbsolute(expanded)
  ) {
    return resolveUserPath(input);
  }
  return resolveUserPath(pathImpl.join(root, expanded));
}

async function movePath(source: string, destination: string): Promise<void> {
  try {
    await fs.rename(source, destination);
    return;
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== "EXDEV") throw err;
  }
  await fs.cp(source, destination, {
    recursive: true,
    errorOnExist: true,
    force: false,
    preserveTimestamps: true,
  });
  await fs.rm(source, { recursive: true, force: false });
}

export async function fsMkdir(dirPath: string): Promise<FsMkdirResult> {
  const target = resolveUserPath(dirPath);
  try {
    await fs.mkdir(target, { recursive: true });
  } catch (err) {
    throw mapFsError(err, target);
  }
  let stat: Stats;
  try {
    stat = await fs.stat(target);
  } catch (err) {
    throw mapFsError(err, target);
  }
  if (!stat.isDirectory()) {
    throw new DeviceOpsError("not_a_directory", `not a directory: ${target}`);
  }
  return { path: target };
}

export async function fsMove(fromPath: string, toPath: string): Promise<FsMoveResult> {
  const source = resolveUserPath(fromPath);
  const destination = resolveUserPath(toPath);
  if (source === destination) {
    return { path: destination, previous_path: source };
  }
  if (path.dirname(source) === source) {
    throw new DeviceOpsError("invalid_argument", `the filesystem root cannot be moved: ${source}`);
  }
  if (path.basename(source) === ".trash") {
    throw new DeviceOpsError("invalid_argument", "the .trash directory cannot be moved");
  }
  if (destination.split(/[\\/]+/).includes(".trash")) {
    throw new DeviceOpsError(
      "invalid_argument",
      `destination cannot be inside .trash: ${destination}`,
    );
  }
  let sourceStat: Stats;
  try {
    sourceStat = await fs.lstat(source);
  } catch (err) {
    throw mapFsError(err, source);
  }
  if (sourceStat.isDirectory()) {
    const relative = path.relative(source, destination);
    if (relative === "" || (!relative.startsWith("..") && !path.isAbsolute(relative))) {
      throw new DeviceOpsError(
        "invalid_argument",
        `cannot move a directory into itself: ${destination}`,
      );
    }
  }
  let destinationExists = true;
  try {
    await fs.lstat(destination);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT") {
      destinationExists = false;
    } else {
      throw mapFsError(err, destination);
    }
  }
  if (destinationExists) {
    throw new DeviceOpsError("already_exists", `destination already exists: ${destination}`);
  }
  try {
    await movePath(source, destination);
  } catch (err) {
    throw mapFsError(err, destination);
  }
  return { path: destination, previous_path: source };
}

function trashBatchName(date: Date = new Date()): string {
  const pad = (value: number): string => String(value).padStart(2, "0");
  return `${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())}` +
    `-${pad(date.getHours())}${pad(date.getMinutes())}${pad(date.getSeconds())}`;
}

export async function fsTrash(rootPath: string, targetPath: string): Promise<FsTrashResult> {
  const root = resolveUserPath(rootPath);
  const target = resolvePathAgainstRoot(root, targetPath);
  const relative = path.relative(root, target);
  if (!relative || relative.startsWith("..") || path.isAbsolute(relative)) {
    throw new DeviceOpsError("invalid_argument", `path is outside the workspace root: ${target}`);
  }
  const normalizedRelative = relative.split(path.sep).join("/");
  if (normalizedRelative === ".trash" || normalizedRelative.startsWith(".trash/")) {
    throw new DeviceOpsError(
      "invalid_argument",
      `cannot trash a path inside .trash: ${normalizedRelative}`,
    );
  }
  if (normalizedRelative === TRASH_MANIFEST_NAME) {
    throw new DeviceOpsError("invalid_argument", "the trash manifest name is reserved");
  }
  try {
    const rootStat = await fs.stat(root);
    if (!rootStat.isDirectory()) {
      throw new DeviceOpsError("not_a_directory", `not a directory: ${root}`);
    }
  } catch (err) {
    throw mapFsError(err, root);
  }
  try {
    await fs.lstat(target);
  } catch (err) {
    throw mapFsError(err, target);
  }

  const trashRoot = path.join(root, ".trash");
  try {
    await fs.mkdir(trashRoot, { recursive: true });
  } catch (err) {
    throw mapFsError(err, trashRoot);
  }
  let batch = trashBatchName();
  let suffix = 2;
  for (;;) {
    try {
      await fs.mkdir(path.join(trashRoot, batch));
      break;
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "EEXIST") {
        batch = `${trashBatchName()}-${suffix}`;
        suffix += 1;
        continue;
      }
      throw mapFsError(err, trashRoot);
    }
  }
  const batchDir = path.join(trashRoot, batch);
  const destination = path.join(batchDir, ...normalizedRelative.split("/"));
  try {
    await fs.mkdir(path.dirname(destination), { recursive: true });
    const manifest = `${JSON.stringify({ version: 1, roots: [normalizedRelative] }, null, 2)}\n`;
    await fs.writeFile(path.join(batchDir, TRASH_MANIFEST_NAME), manifest, {
      encoding: "utf8",
      mode: 0o644,
    });
    await movePath(target, destination);
  } catch (err) {
    await fs.rm(batchDir, { recursive: true, force: true }).catch(() => undefined);
    throw mapFsError(err, target);
  }
  return {
    path: destination,
    previous_path: target,
    relative_path: normalizedRelative,
    batch,
  };
}

function lastTrashSegmentIndex(value: string): number {
  const parts = value.split(/[\\/]+/).filter((part) => part.length > 0);
  for (let index = parts.length - 1; index >= 0; index -= 1) {
    if (parts[index] === ".trash") return index;
  }
  return -1;
}

function isInsideTrash(value: string): boolean {
  const parts = value.split(/[\\/]+/).filter((part) => part.length > 0);
  const index = lastTrashSegmentIndex(value);
  return index >= 0 && index < parts.length - 1;
}

export async function fsDelete(targetPath: string): Promise<FsDeleteResult> {
  const requested = resolveUserPath(targetPath);
  if (!isInsideTrash(requested)) {
    throw new DeviceOpsError("invalid_argument", "only paths inside .trash can be deleted");
  }
  let target: string;
  try {
    target = await fs.realpath(requested);
  } catch (err) {
    throw mapFsError(err, requested);
  }
  // A symlink inside .trash may point outside; resolve first and re-check.
  if (!isInsideTrash(target)) {
    throw new DeviceOpsError("invalid_argument", "only paths inside .trash can be deleted");
  }
  try {
    await fs.rm(target, { recursive: true, force: false });
  } catch (err) {
    throw mapFsError(err, target);
  }
  return { path: target, deleted: true };
}

export async function fsUpload(
  filePath: string,
  offsetBytes: number,
  dataBase64: string,
  eof: boolean,
  overwrite = false,
): Promise<FsUploadResult> {
  const target = resolveUserPath(filePath);
  if (!Number.isSafeInteger(offsetBytes) || offsetBytes < 0) {
    throw new DeviceOpsError("invalid_argument", "offset_bytes must be a non-negative integer");
  }
  if (typeof dataBase64 !== "string") {
    throw new DeviceOpsError("invalid_argument", "data_base64 must be a string");
  }
  const data = decodeBase64Bounded(dataBase64, MAX_FS_UPLOAD_CHUNK_BYTES, "file_too_large");
  if (offsetBytes > 0 && !path.basename(target).startsWith(UPLOAD_SIDECAR_PREFIX)) {
    throw new DeviceOpsError(
      "invalid_argument",
      "offset > 0 is only allowed for upload sidecars",
    );
  }
  if (offsetBytes + data.byteLength > MAX_FS_UPLOAD_BYTES) {
    if (offsetBytes > 0) {
      await fs.unlink(target).catch(() => undefined);
    }
    throw new DeviceOpsError("file_too_large", "upload exceeds the 100 MiB cap");
  }
  const parent = path.dirname(target);
  try {
    const parentStat = await fs.stat(parent);
    if (!parentStat.isDirectory()) {
      throw new DeviceOpsError("not_a_directory", `not a directory: ${parent}`);
    }
  } catch (err) {
    if (err instanceof DeviceOpsError) throw err;
    throw mapFsError(err, parent);
  }
  let existing: Stats | undefined;
  try {
    existing = await fs.lstat(target);
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code !== "ENOENT") throw mapFsError(err, target);
  }
  if (existing?.isSymbolicLink()) {
    throw new DeviceOpsError("not_a_regular_file", `refusing to upload through a symlink: ${target}`);
  }
  if (existing?.isDirectory()) {
    throw new DeviceOpsError("is_a_directory", `is a directory: ${target}`);
  }
  if (offsetBytes === 0) {
    if (existing && !overwrite) {
      throw new DeviceOpsError("already_exists", `file already exists: ${target}`);
    }
    let handle: fs.FileHandle | undefined;
    try {
      handle = await fs.open(target, existing ? "w" : "wx");
      if (data.byteLength > 0) await handle.write(data, 0, data.byteLength, 0);
      if (eof) await handle.sync();
    } catch (err) {
      throw mapFsError(err, target);
    } finally {
      await handle?.close().catch(() => undefined);
    }
  } else {
    if (!existing) {
      throw new DeviceOpsError(
        "invalid_argument",
        `offset ${offsetBytes} does not match an existing upload`,
      );
    }
    if (!existing.isFile()) {
      throw new DeviceOpsError("not_a_regular_file", `not a regular file: ${target}`);
    }
    if (existing.size !== offsetBytes) {
      throw new DeviceOpsError(
        "invalid_argument",
        `upload offset ${offsetBytes} does not match file size ${existing.size}`,
      );
    }
    let handle: fs.FileHandle | undefined;
    try {
      handle = await fs.open(target, "r+");
      if (data.byteLength > 0) await handle.write(data, 0, data.byteLength, offsetBytes);
      if (eof) await handle.sync();
    } catch (err) {
      throw mapFsError(err, target);
    } finally {
      await handle?.close().catch(() => undefined);
    }
  }
  let stat: Stats;
  try {
    stat = await fs.stat(target);
  } catch (err) {
    throw mapFsError(err, target);
  }
  return { path: target, size_bytes: stat.size, done: eof };
}

function trimWikiWhitespace(value: string): string {
  const chars = Array.from(value);
  let start = 0;
  let end = chars.length;
  while (start < end && WIKI_WHITESPACE.has(chars[start]!)) start += 1;
  while (end > start && WIKI_WHITESPACE.has(chars[end - 1]!)) end -= 1;
  return chars.slice(start, end).join("");
}

function attachesToPrevious(char: string): boolean {
  const codepoint = char.codePointAt(0)!;
  if (/\p{M}/u.test(char)) return true;
  if (
    (codepoint >= 0xfe00 && codepoint <= 0xfe0f) ||
    (codepoint >= 0xe0100 && codepoint <= 0xe01ef)
  ) {
    return true;
  }
  return (
    codepoint === 0x200d ||
    (codepoint >= 0x1f3fb && codepoint <= 0x1f3ff) ||
    (codepoint >= 0xe0020 && codepoint <= 0xe007f)
  );
}

/** Swift compares graphemes: a delimiter fused with a mark is not standalone. */
function isStandalone(chars: readonly string[], index: number): boolean {
  return index + 1 >= chars.length || !attachesToPrevious(chars[index + 1]!);
}

function lowerBound(values: readonly number[], target: number): number {
  let low = 0;
  let high = values.length;
  while (low < high) {
    const mid = (low + high) >>> 1;
    if (values[mid]! < target) low = mid + 1;
    else high = mid;
  }
  return low;
}

function normalizeWikiLinkTarget(target: string): string {
  let value = trimWikiWhitespace(target);
  value = value.replace(/\\/g, "/");
  while (value.startsWith("./")) value = value.slice(2);
  if (value.toLowerCase().endsWith(".md")) value = value.slice(0, -3);
  return value.toLowerCase();
}

function parseWikiLink(inner: string): string | null {
  const pipe = inner.indexOf("|");
  const head = pipe >= 0 ? inner.slice(0, pipe) : inner;
  const hash = head.indexOf("#");
  const target = trimWikiWhitespace(hash >= 0 ? head.slice(0, hash) : head);
  return target || null;
}

/**
 * Raw `[[wikilink]]` targets from markdown text, ignoring fenced code blocks
 * and inline code spans, deduped by normalized target. Mirrors the iOS
 * `WikiLinkParser.targets` contract: delimiters are judged per grapheme
 * cluster and whitespace is Swift's `CharacterSet.whitespaces`.
 */
export function extractWikiLinkTargets(text: string): string[] {
  const targets: string[] = [];
  const seen = new Set<string>();
  let fence: string | undefined;
  for (const line of text.split("\n")) {
    const trimmed = trimWikiWhitespace(line);
    if (fence !== undefined) {
      if (trimmed.startsWith(fence)) fence = undefined;
      continue;
    }
    if (trimmed.startsWith("```") || trimmed.startsWith("~~~")) {
      fence = trimmed.slice(0, 3);
      continue;
    }
    const chars = Array.from(line);
    const closings: number[] = [];
    for (let i = 0; i < chars.length - 1; i += 1) {
      if (chars[i] === "]" && chars[i + 1] === "]" && isStandalone(chars, i + 1)) {
        closings.push(i);
      }
    }
    let index = 0;
    while (index < chars.length) {
      if (chars[index] === "`" && isStandalone(chars, index)) {
        let run = 1;
        while (
          index + run < chars.length &&
          chars[index + run] === "`" &&
          isStandalone(chars, index + run)
        ) {
          run += 1;
        }
        let cursor = index + run;
        while (cursor < chars.length) {
          if (chars[cursor] === "`" && isStandalone(chars, cursor)) {
            let closingRun = 1;
            while (
              cursor + closingRun < chars.length &&
              chars[cursor + closingRun] === "`" &&
              isStandalone(chars, cursor + closingRun)
            ) {
              closingRun += 1;
            }
            if (closingRun === run) {
              cursor += closingRun;
              break;
            }
            cursor += closingRun;
          } else {
            cursor += 1;
          }
        }
        index = Math.max(cursor, index + run);
        continue;
      }
      if (
        chars[index] === "[" &&
        index + 1 < chars.length &&
        chars[index + 1] === "[" &&
        isStandalone(chars, index + 1)
      ) {
        const slot = lowerBound(closings, index + 2);
        const close = slot < closings.length ? closings[slot] : undefined;
        if (close !== undefined) {
          const target = parseWikiLink(chars.slice(index + 2, close).join(""));
          if (target !== null) {
            const normalized = normalizeWikiLinkTarget(target);
            if (normalized && !seen.has(normalized)) {
              seen.add(normalized);
              targets.push(target);
            }
          }
          index = close + 2;
          continue;
        }
      }
      index += 1;
    }
  }
  return targets;
}

export async function fsWalk(rootPath: string, opts: FsWalkOptions = {}): Promise<FsWalkResult> {
  const start = resolveUserPath(rootPath);
  let rootStat: Stats;
  try {
    rootStat = await fs.stat(start);
  } catch (err) {
    throw mapFsError(err, start);
  }
  if (!rootStat.isDirectory()) {
    throw new DeviceOpsError("not_a_directory", `not a directory: ${start}`);
  }
  const maxFiles = Math.min(
    requirePositiveInt(opts.maxFiles ?? DEFAULT_FS_WALK_MAX_FILES, "maxFiles"),
    MAX_FS_WALK_FILES,
  );
  const skipHidden = opts.skipHidden ?? true;
  const includeLinks = opts.includeLinks ?? false;
  const includeDirs = opts.includeDirs ?? false;
  const extensions = opts.extensions
    ? new Set(
        opts.extensions
          .map((extension) => extension.trim().toLowerCase().replace(/^\.+/, ""))
          .filter((extension) => extension.length > 0),
      )
    : null;
  const files: FsWalkFile[] = [];
  const linkCandidates: FsWalkFile[] = [];
  const dirs: FsWalkDir[] = [];
  let truncated = false;

  const extensionOf = (name: string): string => {
    const index = name.lastIndexOf(".");
    return (index >= 0 ? name.slice(index + 1) : name).toLowerCase();
  };

  const walkDir = async (dir: string): Promise<void> => {
    if (truncated) return;
    let dirents: Dirent[];
    try {
      dirents = await fs.readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    dirents.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    if (includeDirs && dir !== start) {
      dirs.push({
        path: dir,
        relative_path: path.relative(start, dir).split(path.sep).join("/"),
      });
    }
    const childDirs: string[] = [];
    for (const dirent of dirents) {
      if (skipHidden && dirent.name.startsWith(".")) continue;
      if (dirent.isSymbolicLink()) continue;
      const full = path.join(dir, dirent.name);
      if (dirent.isDirectory()) {
        if (SKIPPED_WALK_DIRS.has(dirent.name)) continue;
        childDirs.push(full);
        continue;
      }
      if (extensions && !extensions.has(extensionOf(dirent.name))) continue;
      let stat: Stats;
      try {
        stat = await fs.stat(full);
      } catch {
        continue;
      }
      if (!stat.isFile()) continue;
      const file: FsWalkFile = {
        path: full,
        relative_path: path.relative(start, full).split(path.sep).join("/"),
        name: dirent.name,
        size_bytes: stat.size,
        modified_ms: Math.trunc(stat.mtimeMs),
      };
      if (includeLinks && extensionOf(dirent.name) === "md") {
        linkCandidates.push(file);
      }
      files.push(file);
      if (files.length >= maxFiles) {
        truncated = true;
        return;
      }
    }
    for (const child of childDirs) {
      if (truncated) return;
      await walkDir(child);
    }
  };
  await walkDir(start);

  if (includeLinks && linkCandidates.length > 0) {
    const BATCH = 32;
    for (let i = 0; i < linkCandidates.length; i += BATCH) {
      const batch = linkCandidates.slice(i, i + BATCH);
      const links = await Promise.all(
        batch.map(async (entry) => {
          if (entry.size_bytes > MAX_WIKI_LINK_BYTES) return null;
          try {
            return extractWikiLinkTargets(await fs.readFile(entry.path, "utf8"));
          } catch {
            return null;
          }
        }),
      );
      batch.forEach((entry, index) => {
        const resolved = links[index];
        if (resolved !== null && resolved !== undefined) entry.links = resolved;
      });
    }
  }

  const result: FsWalkResult = { path: start, files, truncated };
  if (includeDirs) result.dirs = dirs;
  return result;
}

// ---------------------------------------------------------------------------
// Git operations (execFile("git", ...), never through a shell)
// ---------------------------------------------------------------------------

export interface GitStatusEntry {
  path: string;
  orig_path?: string;
  index: string;
  worktree: string;
  staged: boolean;
  unstaged: boolean;
  untracked: boolean;
  conflicted: boolean;
}

export interface GitStatusResult {
  is_repo: boolean;
  branch: string | null;
  upstream: string | null;
  ahead: number;
  behind: number;
  detached: boolean;
  clean: boolean;
  entries: GitStatusEntry[];
  staged: string[];
  modified: string[];
  untracked: string[];
  conflicted: string[];
}

export interface GitDiffOptions {
  filePath?: string;
  staged?: boolean;
  maxBytes?: number;
}

export interface GitDiffResult {
  is_repo: boolean;
  diff: string;
  truncated: boolean;
  bytes: number;
}

interface GitRun {
  code: number;
  stdout: Buffer;
  stderr: string;
  truncated: boolean;
}

function runGit(cwd: string, args: readonly string[], maxBytes: number): Promise<GitRun> {
  return new Promise((resolve, reject) => {
    execFile(
      "git",
      [...GIT_SAFE_CONFIG, ...args],
      {
        cwd,
        encoding: "buffer",
        maxBuffer: maxBytes + 1,
        timeout: GIT_TIMEOUT_MS,
        windowsHide: true,
        env: {
          ...inheritedEnv(),
          GIT_OPTIONAL_LOCKS: "0",
          GIT_TERMINAL_PROMPT: "0",
          GIT_PAGER: "cat",
          LC_ALL: "C",
        },
      },
      (error, stdout, stderr) => {
        const out = Buffer.isBuffer(stdout) ? stdout : Buffer.from(stdout ?? "");
        const errText = (Buffer.isBuffer(stderr) ? stderr : Buffer.from(stderr ?? "")).toString(
          "utf8",
        );
        if (!error) {
          resolve({ code: 0, stdout: out, stderr: errText, truncated: false });
          return;
        }
        const err = error as NodeJS.ErrnoException & { code?: string | number; killed?: boolean };
        if (err.code === "ERR_CHILD_PROCESS_STDIO_MAXBUFFER") {
          resolve({ code: 0, stdout: out, stderr: errText, truncated: true });
          return;
        }
        if (err.code === "ENOENT") {
          reject(
            new DeviceOpsError("git_unavailable", "git executable not found on PATH", {
              cause: error,
            }),
          );
          return;
        }
        if (err.killed) {
          reject(
            new DeviceOpsError("git_failed", `git ${args[0] ?? ""} timed out`, { cause: error }),
          );
          return;
        }
        resolve({
          code: typeof err.code === "number" ? err.code : 1,
          stdout: out,
          stderr: errText,
          truncated: false,
        });
      },
    );
  });
}

async function requireDirectory(cwd: string): Promise<string> {
  const target = resolveUserPath(cwd);
  let stat: Stats;
  try {
    stat = await fs.stat(target);
  } catch (err) {
    throw mapFsError(err, target);
  }
  if (!stat.isDirectory()) {
    throw new DeviceOpsError("not_a_directory", `not a directory: ${target}`);
  }
  return target;
}

function isNotGitRepo(run: GitRun): boolean {
  return run.code !== 0 && /not a git repository/i.test(run.stderr);
}

/**
 * Outside a git work tree, `git diff --cached` (or `git diff`) falls back to `--no-index`
 * and exits with 129 (`error: unknown option 'cached'` / `usage: git diff --no-index ...`)
 * without printing "not a git repository". Confirm via `git rev-parse` before returning `is_repo: false`.
 */
async function confirmNotGitWorkTree(dir: string, run: GitRun): Promise<boolean> {
  if (isNotGitRepo(run)) return true;
  if (run.code !== 129 || !/--no-index/i.test(run.stderr)) return false;
  const probe = await runGit(dir, ["rev-parse", "--is-inside-work-tree"], 4096);
  if (isNotGitRepo(probe)) return true;
  if (probe.code === 0 && probe.stdout.toString("utf8").trim() !== "true") return true;
  return false;
}

function gitFailure(run: GitRun, command: string): DeviceOpsError {
  const detail = run.stderr.trim().split("\n").slice(0, 3).join(" ").slice(0, 500);
  return new DeviceOpsError(
    "git_failed",
    `${command} exited with ${run.code}${detail ? `: ${detail}` : ""}`,
  );
}

const CONFLICT_CODES = new Set(["DD", "AU", "UD", "UA", "DU", "Afield", "UU"]);

function parseBranchLine(line: string): {
  branch: string | null;
  upstream: string | null;
  ahead: number;
  behind: number;
  detached: boolean;
} {
  let rest = line;
  let ahead = 0;
  let behind = 0;
  const tracking = / \[([^\]]*)\]$/.exec(rest);
  if (tracking) {
    rest = rest.slice(0, tracking.index);
    const info = tracking[1] ?? "";
    ahead = Number(/ahead (\d+)/.exec(info)?.[1] ?? 0);
    behind = Number(/behind (\d+)/.exec(info)?.[1] ?? 0);
  }
  if (rest.startsWith("HEAD (no branch)")) {
    return { branch: null, upstream: null, ahead, behind, detached: true };
  }
  const unborn = /^(?:No commits yet on|Initial commit on) (.+)$/.exec(rest);
  if (unborn) {
    return { branch: unborn[1] ?? null, upstream: null, ahead, behind, detached: false };
  }
  const sep = rest.indexOf("...");
  if (sep >= 0) {
    return {
      branch: rest.slice(0, sep),
      upstream: rest.slice(sep + 3),
      ahead,
      behind,
      detached: false,
    };
  }
  return { branch: rest.length > 0 ? rest : null, upstream: null, ahead, behind, detached: false };
}

export function parseGitPorcelainV1(output: string): GitStatusResult {
  const records = output.split("\0");
  let branch: string | null = null;
  let upstream: string | null = null;
  let ahead = 0;
  let behind = 0;
  let detached = false;
  const entries: GitStatusEntry[] = [];

  for (let i = 0; i < records.length; i += 1) {
    const record = records[i];
    if (record === undefined || record.length === 0) continue;
    if (record.startsWith("## ")) {
      ({ branch, upstream, ahead, behind, detached } = parseBranchLine(record.slice(3)));
      continue;
    }
    if (record.length < 4) continue;
    const index = record.charAt(0);
    const worktree = record.charAt(1);
    const entryPath = record.slice(3);
    const entry: GitStatusEntry = {
      path: entryPath,
      index,
      worktree,
      staged: false,
      unstaged: false,
      untracked: false,
      conflicted: false,
    };
    if (index === "R" || index === "C") {
      const orig = records[i + 1];
      if (orig !== undefined) {
        entry.orig_path = orig;
        i += 1;
      }
    }
    const xy = index + worktree;
    if (xy === "??") {
      entry.untracked = true;
    } else if (CONFLICT_CODES.has(xy)) {
      entry.conflicted = true;
    } else {
      entry.staged = index !== " " && index !== "!";
      entry.unstaged = worktree !== " " && worktree !== "!";
    }
    if (xy !== "!!") {
      entries.push(entry);
    }
  }

  const pick = (pred: (e: GitStatusEntry) => boolean) => entries.filter(pred).map((e) => e.path);
  return {
    is_repo: true,
    branch,
    upstream,
    ahead,
    behind,
    detached,
    clean: entries.length === 0,
    entries,
    staged: pick((e) => e.staged),
    modified: pick((e) => e.unstaged),
    untracked: pick((e) => e.untracked),
    conflicted: pick((e) => e.conflicted),
  };
}

export async function gitStatus(cwd: string): Promise<GitStatusResult> {
  const dir = await requireDirectory(cwd);
  const run = await runGit(
    dir,
    ["status", "--porcelain=v1", "-b", "-z", "--untracked-files=normal"],
    GIT_STATUS_MAX_BYTES,
  );
  if (isNotGitRepo(run)) {
    return {
      is_repo: false,
      branch: null,
      upstream: null,
      ahead: 0,
      behind: 0,
      detached: false,
      clean: true,
      entries: [],
      staged: [],
      modified: [],
      untracked: [],
      conflicted: [],
    };
  }
  if (run.code !== 0) throw gitFailure(run, "git status");
  if (run.truncated) {
    throw new DeviceOpsError("git_failed", "git status output exceeded size cap");
  }
  return parseGitPorcelainV1(run.stdout.toString("utf8"));
}

export async function gitDiff(cwd: string, opts: GitDiffOptions = {}): Promise<GitDiffResult> {
  const dir = await requireDirectory(cwd);
  const maxBytes = requirePositiveInt(opts.maxBytes ?? DEFAULT_GIT_DIFF_MAX_BYTES, "maxBytes");
  const args = ["diff", "--no-color", "--no-ext-diff", "--no-textconv"];
  if (opts.staged) {
    args.push("--cached");
  }
  if (opts.filePath !== undefined) {
    if (
      typeof opts.filePath !== "string" ||
      opts.filePath.length === 0 ||
      opts.filePath.includes("\0")
    ) {
      throw new DeviceOpsError(
        "invalid_path",
        "file_path must be a non-empty string without NUL bytes",
      );
    }
    args.push("--", opts.filePath);
  }

  const run = await runGit(dir, args, maxBytes);
  if (run.code !== 0 && !run.truncated) {
    if (await confirmNotGitWorkTree(dir, run)) {
      return { is_repo: false, diff: "", truncated: false, bytes: 0 };
    }
    throw gitFailure(run, "git diff");
  }

  let out = run.stdout;
  let truncated = run.truncated || out.byteLength > maxBytes;
  if (truncated) {
    out = out.subarray(0, maxBytes);
    const lastNewline = out.lastIndexOf(0x0a);
    if (lastNewline >= 0) {
      out = out.subarray(0, lastNewline + 1);
    }
    truncated = true;
  }

  return {
    is_repo: true,
    diff: out.toString("utf8"),
    truncated,
    bytes: out.byteLength,
  };
}

// ---------------------------------------------------------------------------
// Attachments & Drive file transfer
// ---------------------------------------------------------------------------

export interface SavedFileResult {
  path: string;
  uri: string;
  size_bytes: number;
  sha256: string;
}

export function sanitizeFileName(name: string): string {
  const base = (typeof name === "string" ? name : "").split(/[\\/]/).pop() ?? "";
  let safe = base
    .normalize("NFC")
    .replace(/[^\p{L}\p{N}._ -]/gu, "_")
    .replace(/^[.\s]+/, "")
    .replace(/[.\s]+$/, "")
    .replace(/_{2,}/g, "_");
  while (Buffer.byteLength(safe, "utf8") > 120) {
    safe = safe.slice(0, -1);
  }
  return safe.length > 0 ? safe : "attachment";
}

function sanitizeSessionSegment(sessionId?: string): string | null {
  if (!sessionId) return null;
  if (SESSION_DIR_RE.test(sessionId) && !/^\.+$/.test(sessionId)) {
    return sessionId;
  }
  return null;
}

export interface SaveAttachmentOptions {
  filename: string;
  dataBase64: string;
  sessionId?: string;
  cwd?: string;
  maxBytes?: number;
}

async function ensureSecureDirAsync(dirPath: string): Promise<void> {
  await fs.mkdir(dirPath, { recursive: true, mode: 0o700 });
  if (process.platform !== "win32") {
    try {
      await fs.chmod(dirPath, 0o700);
    } catch {
      // ignore chmod failures on restricted filesystems
    }
  }
}

async function setSecureFileModeAsync(filePath: string, mode = 0o600): Promise<void> {
  if (process.platform === "win32") return;
  try {
    await fs.chmod(filePath, mode);
  } catch {
    // ignore chmod failures on restricted filesystems
  }
}

async function writeAtomicFileAsync(
  filePath: string,
  content: Buffer,
  mode = 0o600,
): Promise<void> {
  await ensureSecureDirAsync(path.dirname(filePath));
  const tmpPath = `${filePath}.tmp.${process.pid}.${randomBytes(6).toString("hex")}`;
  let handle: fs.FileHandle | null = null;
  try {
    handle = await fs.open(tmpPath, "wx", mode);
    await handle.writeFile(content);
    await handle.sync();
    await handle.close();
    handle = null;
    await setSecureFileModeAsync(tmpPath, mode);
    await fs.rename(tmpPath, filePath);
    await setSecureFileModeAsync(filePath, mode);
  } catch (err) {
    if (handle) {
      await handle.close().catch(() => undefined);
    }
    await fs.unlink(tmpPath).catch(() => undefined);
    throw err;
  }
}

function createTransferAbortController(
  outerSignal?: AbortSignal,
  timeoutMs = DEFAULT_DRIVE_TRANSFER_TIMEOUT_MS,
): { signal: AbortSignal; cleanup: () => void; didTimeout: () => boolean } {
  const controller = new AbortController();
  let timedOut = false;

  const onOuterAbort = () => {
    controller.abort(outerSignal?.reason ?? new Error("transfer aborted"));
  };
  if (outerSignal) {
    if (outerSignal.aborted) {
      onOuterAbort();
    } else {
      outerSignal.addEventListener("abort", onOuterAbort, { once: true });
    }
  }

  let timer: NodeJS.Timeout | undefined;
  if (Number.isFinite(timeoutMs) && timeoutMs > 0 && !controller.signal.aborted) {
    timer = setTimeout(() => {
      timedOut = true;
      controller.abort(new Error(`transfer timed out after ${Math.round(timeoutMs / 1000)}s`));
    }, timeoutMs);
    timer.unref?.();
  }

  return {
    signal: controller.signal,
    didTimeout: () => timedOut,
    cleanup: () => {
      if (timer) {
        clearTimeout(timer);
        timer = undefined;
      }
      outerSignal?.removeEventListener("abort", onOuterAbort);
    },
  };
}

export async function saveAttachment(
  dataDir: string,
  opts: SaveAttachmentOptions,
): Promise<SavedFileResult> {
  if (typeof opts.dataBase64 !== "string") {
    throw new DeviceOpsError("invalid_argument", "data_base64 must be a string");
  }
  const maxBytes = requirePositiveInt(opts.maxBytes ?? MAX_ATTACHMENT_BYTES, "maxBytes");
  const data = decodeBase64Bounded(opts.dataBase64, maxBytes, "attachment_too_large");

  const safeName = sanitizeFileName(opts.filename);
  const safeSession = sanitizeSessionSegment(opts.sessionId);
  const rootDir = opts.cwd
    ? path.join(resolveUserPath(opts.cwd), ".afield", "attachments")
    : path.join(path.resolve(dataDir), "attachments");
  const baseDir = safeSession ? path.join(rootDir, safeSession) : rootDir;
  const uniquePrefix = `${Date.now().toString(36)}-${randomBytes(6).toString("hex")}`;
  const target = path.join(baseDir, `${uniquePrefix}-${safeName}`);

  try {
    await writeAtomicFileAsync(target, data, 0o600);
  } catch (err) {
    throw mapFsError(err, target);
  }

  return {
    path: target,
    uri: pathToFileURL(target).href,
    size_bytes: data.byteLength,
    sha256: sha256Hex(data),
  };
}

export interface FetchDriveFileOptions {
  downloadUrl: string;
  filename: string;
  sha256Hex?: string;
  aesGcmKeyBase64Url?: string;
  ivBase64Url?: string;
  aad?: string;
  maxBytes?: number;
  timeoutMs?: number;
  signal?: AbortSignal;
  fetchImpl?: typeof fetch;
}

export async function fetchDriveFile(
  dataDir: string,
  opts: FetchDriveFileOptions,
): Promise<SavedFileResult> {
  let parsedUrl: URL;
  try {
    parsedUrl = new URL(opts.downloadUrl);
  } catch {
    throw new DeviceOpsError("invalid_argument", "download_url must be a valid URL");
  }
  if (parsedUrl.protocol !== "http:" && parsedUrl.protocol !== "https:") {
    throw new DeviceOpsError("invalid_argument", "download_url must use http or https");
  }

  if (opts.sha256Hex !== undefined && !SHA256_HEX_RE.test(opts.sha256Hex.trim())) {
    throw new DeviceOpsError("invalid_argument", "sha256_hex must be a 64-character hex string");
  }

  const maxBytes = requirePositiveInt(opts.maxBytes ?? DEFAULT_MAX_DRIVE_FILE_BYTES, "maxBytes");

  const encrypted =
    opts.aesGcmKeyBase64Url !== undefined && opts.aesGcmKeyBase64Url.length > 0;
  let aesKey: Buffer | null = null;
  let explicitIv: Buffer | null = null;
  if (encrypted) {
    aesKey = Buffer.from(opts.aesGcmKeyBase64Url!, "base64url");
    if (aesKey.byteLength !== 32) {
      throw new DeviceOpsError(
        "invalid_argument",
        "aes_gcm_key_base64url must decode to exactly 32 bytes",
      );
    }
    if (opts.ivBase64Url !== undefined && opts.ivBase64Url.length > 0) {
      explicitIv = Buffer.from(opts.ivBase64Url, "base64url");
      if (explicitIv.byteLength !== 12) {
        throw new DeviceOpsError("invalid_argument", "iv_base64url must decode to exactly 12 bytes");
      }
    }
  }

  const fetchFn = opts.fetchImpl ?? fetch;
  const transferAbort = createTransferAbortController(
    opts.signal,
    opts.timeoutMs ?? DEFAULT_DRIVE_TRANSFER_TIMEOUT_MS,
  );

  let res: Response;
  try {
    res = await fetchFn(parsedUrl.toString(), { signal: transferAbort.signal });
  } catch (err) {
    transferAbort.cleanup();
    throw new DeviceOpsError("drive_failed", `download failed: ${(err as Error).message}`, {
      cause: err,
    });
  }

  if (!res.ok) {
    transferAbort.cleanup();
    await res.body?.cancel().catch(() => undefined);
    throw new DeviceOpsError("drive_failed", `download failed with HTTP ${res.status}`);
  }

  const safeName = sanitizeFileName(opts.filename);
  const transfersDir = path.join(path.resolve(dataDir), "transfers");
  const uniquePrefix = `${Date.now().toString(36)}-${randomBytes(6).toString("hex")}`;
  const target = path.join(transfersDir, `${uniquePrefix}-${safeName}`);
  const tmpPath = `${target}.tmp.${process.pid}.${randomBytes(6).toString("hex")}`;

  let handle: fs.FileHandle | null = null;
  let totalRawBytes = 0;
  let finalBytes = 0;
  const rawHasher = createHash("sha256");
  const finalHasher = createHash("sha256");
  let decipher: DecipherGCM | null = null;
  let ivPrefix: Buffer = Buffer.alloc(0);
  let trailingTag: Buffer = Buffer.alloc(0);

  const initDecipher = (iv: Buffer) => {
    const d = createDecipheriv("aes-256-gcm", aesKey!, iv);
    if (opts.aad !== undefined) {
      d.setAAD(Buffer.from(opts.aad, "utf8"));
    }
    decipher = d;
  };

  if (encrypted && explicitIv) {
    initDecipher(explicitIv);
  }

  const writePlain = async (buf: Buffer): Promise<void> => {
    if (buf.byteLength === 0) return;
    finalHasher.update(buf);
    finalBytes += buf.byteLength;
    let offset = 0;
    while (offset < buf.byteLength) {
      const written = await handle!.write(buf, offset, buf.byteLength - offset);
      offset += written.bytesWritten;
    }
  };

  const processChunk = async (rawChunk: Uint8Array): Promise<void> => {
    if (transferAbort.signal.aborted) {
      throw new DeviceOpsError(
        "drive_failed",
        transferAbort.didTimeout() ? "download timed out" : "download aborted",
      );
    }
    const chunk = Buffer.isBuffer(rawChunk)
      ? rawChunk
      : Buffer.from(rawChunk.buffer, rawChunk.byteOffset, rawChunk.byteLength);
    if (chunk.byteLength === 0) return;
    totalRawBytes += chunk.byteLength;
    if (totalRawBytes > maxBytes) {
      throw new DeviceOpsError(
        "attachment_too_large",
        `downloaded file exceeds the ${maxBytes}-byte cap`,
      );
    }
    rawHasher.update(chunk);

    if (!encrypted) {
      await writePlain(chunk);
      return;
    }

    let cursor = chunk;
    if (!decipher) {
      const needed = 12 - ivPrefix.byteLength;
      if (cursor.byteLength < needed) {
        ivPrefix = Buffer.concat([ivPrefix, cursor]);
        return;
      }
      const iv = Buffer.concat([ivPrefix, cursor.subarray(0, needed)]);
      ivPrefix = Buffer.alloc(0);
      cursor = cursor.subarray(needed);
      initDecipher(iv);
    }

    if (cursor.byteLength === 0) return;
    const combined = trailingTag.byteLength > 0 ? Buffer.concat([trailingTag, cursor]) : cursor;
    if (combined.byteLength <= 16) {
      trailingTag = combined;
      return;
    }
    const ciphertextSlice = combined.subarray(0, combined.byteLength - 16);
    trailingTag = Buffer.from(combined.subarray(combined.byteLength - 16));
    const plain = decipher!.update(ciphertextSlice);
    await writePlain(plain);
  };

  try {
    try {
      await ensureSecureDirAsync(transfersDir);
      handle = await fs.open(tmpPath, "wx", 0o600);
    } catch (err) {
      throw mapFsError(err, target);
    }

    if (res.body) {
      for await (const chunk of res.body as unknown as AsyncIterable<Uint8Array>) {
        await processChunk(chunk);
      }
    } else {
      const buf = new Uint8Array(await res.arrayBuffer());
      await processChunk(buf);
    }

    if (encrypted) {
      if (!explicitIv && !decipher) {
        throw new DeviceOpsError(
          "integrity_failed",
          "encrypted payload is too short to contain a 12-byte IV prefix and 16-byte GCM authentication tag",
        );
      }
      if (trailingTag.byteLength < 16) {
        throw new DeviceOpsError(
          "integrity_failed",
          explicitIv
            ? "encrypted payload is too short to contain a 16-byte GCM authentication tag"
            : "encrypted payload is too short to contain a 12-byte IV prefix and 16-byte GCM authentication tag",
        );
      }
      try {
        decipher!.setAuthTag(trailingTag);
        const tailPlain = decipher!.final();
        await writePlain(tailPlain);
      } catch (err) {
        throw new DeviceOpsError(
          "integrity_failed",
          "AES-256-GCM decryption failed (wrong key, IV, AAD, or corrupted ciphertext)",
          { cause: err },
        );
      }
    }

    const rawDigest = rawHasher.digest("hex");
    const finalDigest = encrypted ? finalHasher.digest("hex") : rawDigest;

    if (opts.sha256Hex !== undefined) {
      const expected = opts.sha256Hex.trim().toLowerCase();
      const matches = expected === finalDigest || (encrypted && expected === rawDigest);
      if (!matches) {
        throw new DeviceOpsError("integrity_failed", "SHA-256 verification failed");
      }
    }

    try {
      await handle.sync();
      await handle.close();
      handle = null;
      await setSecureFileModeAsync(tmpPath, 0o600);
      await fs.rename(tmpPath, target);
      await setSecureFileModeAsync(target, 0o600);
    } catch (err) {
      throw mapFsError(err, target);
    }

    return {
      path: target,
      uri: pathToFileURL(target).href,
      size_bytes: finalBytes,
      sha256: finalDigest,
    };
  } catch (err) {
    if (handle) {
      await handle.close().catch(() => undefined);
    }
    await fs.unlink(tmpPath).catch(() => undefined);
    await res.body?.cancel().catch(() => undefined);
    if (err instanceof DeviceOpsError) {
      throw err;
    }
    throw new DeviceOpsError("drive_failed", `download failed: ${(err as Error).message}`, {
      cause: err,
    });
  } finally {
    transferAbort.cleanup();
  }
}

export interface PushDriveFileProgress {
  transferredBytes: number;
  totalBytes: number;
  bytesPerSecond: number | null;
}

export interface PushDriveFileOptions {
  filePath: string;
  uploadUrl: string;
  headers?: Record<string, string>;
  maxBytes?: number;
  timeoutMs?: number;
  signal?: AbortSignal;
  fetchImpl?: typeof fetch;
  /** Optional caller-supplied SHA-256 digest (used as fallback only if a custom fetch ignores the request stream). */
  expectedSha256?: string;
  /** Throttled upload byte progress callback (defaults to every 1000ms). */
  onProgress?: (progress: PushDriveFileProgress) => void;
  /** Minimum interval in ms between progress callbacks (default 1000). */
  progressIntervalMs?: number;
}

export interface PushedDriveFileResult {
  path: string;
  size_bytes: number;
  sha256: string;
  etag: string | null;
}

/**
 * Read a local regular file and PUT it directly to a presigned cloud drive upload URL.
 * Streams in a single pass while incrementally computing SHA-256 and emitting throttled byte progress.
 */
export async function pushDriveFile(opts: PushDriveFileOptions): Promise<PushedDriveFileResult> {
  let parsedUrl: URL;
  try {
    parsedUrl = new URL(opts.uploadUrl);
  } catch {
    throw new DeviceOpsError("invalid_argument", "upload_url must be a valid URL");
  }
  if (parsedUrl.protocol !== "http:" && parsedUrl.protocol !== "https:") {
    throw new DeviceOpsError("invalid_argument", "upload_url must use http or https");
  }

  const target = resolveUserPath(opts.filePath);
  let stat: Stats;
  try {
    stat = await fs.stat(target);
  } catch (err) {
    throw mapFsError(err, target);
  }
  if (stat.isDirectory()) {
    throw new DeviceOpsError("is_a_directory", `is a directory: ${target}`);
  }
  if (!stat.isFile()) {
    throw new DeviceOpsError("not_a_regular_file", `not a regular file: ${target}`);
  }

  if (opts.maxBytes !== undefined) {
    const maxBytes = requirePositiveInt(opts.maxBytes, "maxBytes");
    if (stat.size > maxBytes) {
      throw new DeviceOpsError(
        "file_too_large",
        `file is ${stat.size} bytes, exceeding the ${maxBytes}-byte cap`,
      );
    }
  }

  const normalizedExpectedSha =
    typeof opts.expectedSha256 === "string" && /^[0-9a-f]{64}$/i.test(opts.expectedSha256.trim())
      ? opts.expectedSha256.trim().toLowerCase()
      : null;

  const headers: Record<string, string> = {};
  if (opts.headers) {
    for (const [k, v] of Object.entries(opts.headers)) {
      if (typeof v === "string" && k.trim().length > 0) {
        headers[k] = v;
      }
    }
  }
  if (!Object.keys(headers).some((k) => k.toLowerCase() === "content-length")) {
    headers["Content-Length"] = String(stat.size);
  }

  const fetchFn = opts.fetchImpl ?? fetch;
  const transferAbort = createTransferAbortController(
    opts.signal,
    opts.timeoutMs ?? DEFAULT_DRIVE_TRANSFER_TIMEOUT_MS,
  );

  const hash = createHash("sha256");
  const totalBytes = stat.size;
  const progressIntervalMs = Math.max(50, opts.progressIntervalMs ?? 1000);
  let transferredBytes = 0;
  let lastEmitAt = Date.now();
  let lastEmitBytes = 0;

  const emitProgress = () => {
    if (!opts.onProgress) return;
    const now = Date.now();
    const elapsedSinceLast = now - lastEmitAt;
    const deltaBytes = transferredBytes - lastEmitBytes;
    const bytesPerSecond = elapsedSinceLast > 0 ? Math.round((deltaBytes * 1000) / elapsedSinceLast) : null;
    lastEmitAt = now;
    lastEmitBytes = transferredBytes;
    try {
      opts.onProgress({
        transferredBytes,
        totalBytes,
        bytesPerSecond,
      });
    } catch {
      // Progress listener failures must never abort the underlying upload.
    }
  };

  // Count chunks as fetch pulls them. A piped Node transform also counts buffered
  // file reads, which can get ahead of a slow upload.
  let fileReadStream: ReturnType<typeof createReadStream> | undefined;
  async function* uploadChunks() {
    fileReadStream = createReadStream(target);
    for await (const chunk of fileReadStream) {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      hash.update(buf);
      transferredBytes += buf.byteLength;
      yield buf;
    }
  }

  const progressTimer = opts.onProgress
    ? setInterval(() => {
        // Reserve 100% for a successful PUT, even if the OS buffered the entire body.
        if (transferredBytes > lastEmitBytes && transferredBytes < totalBytes) emitProgress();
      }, progressIntervalMs)
    : null;
  progressTimer?.unref();

  let res: Response;
  try {
    res = await fetchFn(parsedUrl.toString(), {
      method: "PUT",
      headers,
      body: ReadableStream.from(uploadChunks()) as unknown as BodyInit,
      signal: transferAbort.signal,
      ...({ duplex: "half" } as Record<string, unknown>),
    });
  } catch (err) {
    throw new DeviceOpsError("drive_failed", `upload failed: ${(err as Error).message}`, {
      cause: err,
    });
  } finally {
    if (progressTimer) clearInterval(progressTimer);
    fileReadStream?.destroy();
    transferAbort.cleanup();
  }

  if (!res.ok) {
    await res.body?.cancel().catch(() => undefined);
    throw new DeviceOpsError("drive_failed", `upload failed with HTTP ${res.status}`);
  }
  await res.body?.cancel().catch(() => undefined);

  let digest: string;
  if (transferredBytes === totalBytes) {
    digest = hash.digest("hex");
  } else if (transferredBytes > 0) {
    throw new DeviceOpsError("drive_failed", "upload ended before the entire file was transferred");
  } else if (normalizedExpectedSha) {
    digest = normalizedExpectedSha;
  } else {
    try {
      digest = await hashFileSha256(target);
    } catch (err) {
      throw mapFsError(err, target);
    }
  }

  transferredBytes = totalBytes;
  emitProgress();
  const rawEtag = res.headers.get("etag");
  const etag = rawEtag ? rawEtag.trim().replace(/^"+|"+$/g, "") || null : null;

  return {
    path: target,
    size_bytes: stat.size,
    sha256: digest,
    etag,
  };
}
