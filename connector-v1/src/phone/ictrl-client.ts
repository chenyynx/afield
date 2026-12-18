import { createHash, createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { chmod, mkdir, readFile, rename, unlink, writeFile } from "node:fs/promises";
import path from "node:path";

/**
 * Minimal iCTRL v1 client for the Afield Phone Bridge (port of the v2
 * connector's `phone/ictrl_client.py`): X25519 pairing (RFC 7748, pure
 * BigInt so it does not depend on a crypto library's raw-key API) and the
 * HMAC-SHA256 envelope. The phone's own `/skill` and `/schema` stay the
 * source of truth; this client never hard-codes method semantics.
 *
 * The token store is keyed by the local bridge base URL (`127.0.0.1:18200`),
 * written atomically with mode 0600; a new pairing overwrites the old key.
 */

const LABEL_MAC = Buffer.from("ictrl-v1|mac", "ascii");
const LABEL_ENC_REQ = Buffer.from("ictrl-v1|enc-req", "ascii");
const LABEL_ENC_RESP = Buffer.from("ictrl-v1|enc-resp", "ascii");
const LABEL_PAIR = Buffer.from("ictrl-pair", "ascii");
const LABEL_WRAP = Buffer.from("ictrl-wrap", "ascii");
const X25519_BASE = Buffer.from([9, ...new Array<number>(31).fill(0)]);

export class IctrlError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "IctrlError";
  }
}

export class IctrlPairingRequired extends IctrlError {
  constructor(message: string) {
    super(message);
    this.name = "IctrlPairingRequired";
  }
}

export interface IctrlTokenRecord {
  tok: string;
  key: string;
  client_name?: string;
  expires?: string | null;
}

export interface IctrlRequestOptions {
  tokenPath: string;
  timeoutMs?: number;
  fetchImpl?: typeof fetch;
}

export interface IctrlPairOptions extends IctrlRequestOptions {
  /** Test hook for deterministic pairing vectors; production always generates a fresh key. */
  privateKey?: Buffer;
}

export function tokenPathFor(dataDir: string): string {
  return path.join(dataDir, "ictrl-token.json");
}

export function hmacSha256(key: Buffer, data: Buffer): Buffer {
  return createHmac("sha256", key).update(data).digest();
}

export function keystreamXor(key: Buffer, nonce: Buffer, data: Buffer): Buffer {
  const out = Buffer.allocUnsafe(data.length);
  let offset = 0;
  let counter = 0;
  while (offset < data.length) {
    const block = hmacSha256(key, Buffer.concat([nonce, u32be(counter)]));
    for (let i = 0; i < block.length && offset < data.length; i += 1) {
      out[offset] = data[offset]! ^ block[i]!;
      offset += 1;
    }
    counter += 1;
  }
  return out;
}

function u32be(value: number): Buffer {
  const b = Buffer.allocUnsafe(4);
  b.writeUInt32BE(value >>> 0, 0);
  return b;
}

function u64be(value: number): Buffer {
  const b = Buffer.allocUnsafe(8);
  b.writeBigUInt64BE(BigInt(value), 0);
  return b;
}

/**
 * RFC 7748 X25519 scalar multiplication, ported from the v2 client's pure
 * Python ladder so a fixed scalar/public-key vector can be tested directly.
 */
export function x25519(scalarInput: Buffer, uInput: Buffer): Buffer {
  if (scalarInput.length !== 32 || uInput.length !== 32) {
    throw new Error("X25519 requires 32-byte scalar and u-coordinate");
  }
  const p = 2n ** 255n - 19n;
  const k = Buffer.from(scalarInput);
  k[0]! &= 248;
  k[31]! &= 127;
  k[31]! |= 64;
  const kInt = BigInt(`0x${Buffer.from(k).reverse().toString("hex")}`);
  const x1 = BigInt(`0x${Buffer.from(uInput).reverse().toString("hex")}`) & ((1n << 255n) - 1n);
  let x2 = 1n;
  let z2 = 0n;
  let x3 = x1;
  let z3 = 1n;
  let swap = 0n;
  for (let t = 254; t >= 0; t -= 1) {
    const bit = (kInt >> BigInt(t)) & 1n;
    swap ^= bit;
    if (swap === 1n) {
      [x2, x3] = [x3, x2];
      [z2, z3] = [z3, z2];
    }
    swap = bit;
    const a = (x2 + z2) % p;
    const b = (x2 - z2 + p) % p;
    const aa = (a * a) % p;
    const bb = (b * b) % p;
    const e = (aa - bb + p) % p;
    const c = (x3 + z3) % p;
    const d = (x3 - z3 + p) % p;
    const da = (d * a) % p;
    const cb = (c * b) % p;
    x3 = (da + cb) ** 2n % p;
    z3 = (x1 * ((da - cb + p) % p) ** 2n) % p;
    x2 = (aa * bb) % p;
    z2 = (e * ((aa + 121665n * e) % p)) % p;
  }
  if (swap === 1n) {
    [x2, x3] = [x3, x2];
    [z2, z3] = [z3, z2];
  }
  const out = (x2 * modPow(z2, p - 2n, p)) % p;
  return Buffer.from(out.toString(16).padStart(64, "0"), "hex").reverse();
}

function modPow(base: bigint, exp: bigint, mod: bigint): bigint {
  let result = 1n;
  let b = base % mod;
  let e = exp;
  while (e > 0n) {
    if (e & 1n) result = (result * b) % mod;
    b = (b * b) % mod;
    e >>= 1n;
  }
  return result;
}

export async function loadRecord(tokenPath: string, baseUrl: string): Promise<IctrlTokenRecord | null> {
  let data: unknown;
  try {
    data = JSON.parse(await readFile(tokenPath, "utf8"));
  } catch {
    return null;
  }
  if (!isRecord(data)) return null;
  const record = data[baseUrl];
  if (!isRecord(record)) return null;
  if (typeof record.key !== "string" || typeof record.tok !== "string") return null;
  if (!/^[0-9a-f]{64}$/u.test(record.key) || !/^[0-9a-f]{8}$/u.test(record.tok)) return null;
  return {
    tok: record.tok,
    key: record.key,
    ...(typeof record.client_name === "string" ? { client_name: record.client_name } : {}),
    ...(typeof record.expires === "string" || record.expires === null
      ? { expires: record.expires as string | null }
      : {}),
  };
}

export async function saveRecord(tokenPath: string, baseUrl: string, record: IctrlTokenRecord): Promise<void> {
  let data: Record<string, unknown> = {};
  try {
    const parsed: unknown = JSON.parse(await readFile(tokenPath, "utf8"));
    if (isRecord(parsed)) data = parsed;
  } catch {
    // No store yet or a corrupt one: a fresh store is the safe rewrite.
  }
  data[baseUrl] = record;
  await mkdir(path.dirname(tokenPath), { recursive: true });
  const tmp = path.join(
    path.dirname(tokenPath),
    `.ictrl-token-${process.pid}-${randomBytes(4).toString("hex")}`,
  );
  try {
    await writeFile(tmp, JSON.stringify(data, null, 2), { encoding: "utf8", mode: 0o600 });
    await chmod(tmp, 0o600);
    await rename(tmp, tokenPath);
    await chmod(tokenPath, 0o600);
  } finally {
    await unlink(tmp).catch(() => undefined);
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function normalizeBaseUrl(baseUrl: string): string {
  return baseUrl.replace(/\/+$/u, "");
}

async function request(
  fetchImpl: typeof fetch,
  url: string,
  init: RequestInit,
  timeoutMs: number,
): Promise<Response> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await fetchImpl(url, { ...init, signal: controller.signal });
  } catch (err) {
    if (controller.signal.aborted) {
      throw new IctrlError(`request timed out after ${timeoutMs} ms`);
    }
    throw new IctrlError(`request failed: ${err instanceof Error ? err.message : String(err)}`);
  } finally {
    clearTimeout(timer);
  }
}

/** Pair through the local bridge; blocks until the phone taps Allow. */
export async function pair(
  baseUrl: string,
  clientName: string,
  options: IctrlPairOptions,
): Promise<{ deviceId: string | null; expires: string | null; fingerprint: string }> {
  const base = normalizeBaseUrl(baseUrl);
  const fetchImpl = options.fetchImpl ?? fetch;
  const timeoutMs = options.timeoutMs ?? 90_000;
  const priv = options.privateKey ?? randomBytes(32);
  if (priv.length !== 32) throw new IctrlError("pairing key must be 32 bytes");
  const pub = x25519(priv, X25519_BASE);
  const response = await request(
    fetchImpl,
    `${base}/pair`,
    {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ client_name: clientName, pub: pub.toString("base64") }),
    },
    timeoutMs,
  );
  const text = await response.text();
  if (response.status !== 200) {
    throw new IctrlError(`pair failed (${response.status}): ${text.slice(0, 200)}`);
  }
  let payload: unknown;
  try {
    payload = JSON.parse(text);
  } catch {
    throw new IctrlError("pair response is not JSON");
  }
  if (!isRecord(payload) || typeof payload.pub !== "string" || typeof payload.token_ct !== "string") {
    throw new IctrlError("pair response is missing fields");
  }
  const devicePub = Buffer.from(payload.pub, "base64");
  if (devicePub.length !== 32) throw new IctrlError("pair response has an invalid device key");
  const shared = x25519(priv, devicePub);
  const wrap = hmacSha256(shared, Buffer.concat([LABEL_PAIR, pub, devicePub]));
  const pad = hmacSha256(wrap, LABEL_WRAP);
  const wrapped = Buffer.from(payload.token_ct, "hex");
  if (wrapped.length !== pad.length) throw new IctrlError("pair response token has an invalid length");
  const key = Buffer.from(wrapped.map((byte, index) => byte ^ pad[index]!));
  const record: IctrlTokenRecord = {
    tok: createHash("sha256").update(key).digest().subarray(0, 4).toString("hex"),
    key: key.toString("hex"),
    client_name: clientName,
    ...(typeof payload.expires === "string" || payload.expires === null
      ? { expires: payload.expires as string | null }
      : {}),
  };
  await saveRecord(options.tokenPath, base, record);
  return {
    deviceId: typeof payload.device_id === "string" ? payload.device_id : null,
    expires: record.expires ?? null,
    fingerprint: createHash("sha256").update(pub).digest("hex").slice(0, 8),
  };
}

/** One encrypted JSON-RPC call through the local bridge. */
export async function call(
  baseUrl: string,
  method: string,
  params: Record<string, unknown> | undefined,
  options: IctrlRequestOptions,
): Promise<Record<string, unknown>> {
  const base = normalizeBaseUrl(baseUrl);
  const fetchImpl = options.fetchImpl ?? fetch;
  const timeoutMs = options.timeoutMs ?? 60_000;
  const record = await loadRecord(options.tokenPath, base);
  if (!record) throw new IctrlPairingRequired("no iCTRL token; run phone_pair first");
  const key = Buffer.from(record.key, "hex");
  const tok = Buffer.from(record.tok, "hex");
  const body = Buffer.from(
    JSON.stringify({ jsonrpc: "2.0", method, params: params ?? {}, id: 1 }),
    "utf8",
  );
  const nonce = randomBytes(16);
  const ts = Math.floor(Date.now() / 1000);
  const kEnc = hmacSha256(key, Buffer.concat([LABEL_ENC_REQ, nonce]));
  const kMac = hmacSha256(key, Buffer.concat([LABEL_MAC, nonce]));
  const ciphertext = keystreamXor(kEnc, nonce, body);
  const signed = Buffer.concat([Buffer.from("v1", "ascii"), tok, u64be(ts), nonce, ciphertext]);
  const tag = hmacSha256(kMac, signed);
  const envelope = {
    v: 1,
    tok: record.tok,
    ts,
    nonce: nonce.toString("hex"),
    ct: ciphertext.toString("base64"),
    tag: tag.toString("hex"),
  };
  const response = await request(
    fetchImpl,
    `${base}/rpc`,
    {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(envelope),
    },
    timeoutMs,
  );
  const text = await response.text();
  if (response.status === 401) {
    throw new IctrlPairingRequired("iCTRL rejected the token; pair again");
  }
  if (response.status !== 200) {
    throw new IctrlError(`rpc failed (${response.status}): ${text.slice(0, 200)}`);
  }
  let payload: unknown;
  try {
    payload = JSON.parse(text);
  } catch {
    throw new IctrlError("rpc response is not JSON");
  }
  if (!isRecord(payload) || typeof payload.ct !== "string" || typeof payload.tag !== "string") {
    throw new IctrlError("malformed encrypted response");
  }
  const responseCt = Buffer.from(payload.ct, "base64");
  const expected = hmacSha256(kMac, Buffer.concat([Buffer.from("resp", "ascii"), nonce, responseCt]));
  let actual: Buffer;
  try {
    actual = Buffer.from(payload.tag, "hex");
  } catch {
    throw new IctrlError("malformed encrypted response");
  }
  if (actual.length !== expected.length || !timingSafeEqual(actual, expected)) {
    throw new IctrlError("response MAC mismatch");
  }
  const kEncResp = hmacSha256(key, Buffer.concat([LABEL_ENC_RESP, nonce]));
  const plaintext = keystreamXor(kEncResp, nonce, responseCt);
  let decoded: unknown;
  try {
    decoded = JSON.parse(plaintext.toString("utf8"));
  } catch {
    throw new IctrlError("malformed encrypted response");
  }
  if (!isRecord(decoded)) throw new IctrlError("rpc response is not an object");
  return decoded;
}

/** Plain-text read of the phone's `/skill` or `/schema` through the bridge. */
export async function getText(
  baseUrl: string,
  requestPath: string,
  options: { timeoutMs?: number; fetchImpl?: typeof fetch } = {},
): Promise<string> {
  const base = normalizeBaseUrl(baseUrl);
  const fetchImpl = options.fetchImpl ?? fetch;
  const response = await request(fetchImpl, `${base}${requestPath}`, {}, options.timeoutMs ?? 10_000);
  const text = await response.text();
  if (response.status !== 200) {
    throw new IctrlError(`GET ${requestPath} failed (${response.status})`);
  }
  return text;
}
