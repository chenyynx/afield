import assert from "node:assert/strict";
import { createHash, createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  IctrlError,
  IctrlPairingRequired,
  call,
  getText,
  hmacSha256,
  keystreamXor,
  loadRecord,
  pair,
  tokenPathFor,
  x25519,
} from "../src/phone/ictrl-client.js";

const X25519_BASE = Buffer.from([9, ...new Array<number>(31).fill(0)]);
const LABEL_MAC = Buffer.from("ictrl-v1|mac", "ascii");
const LABEL_ENC_REQ = Buffer.from("ictrl-v1|enc-req", "ascii");
const LABEL_ENC_RESP = Buffer.from("ictrl-v1|enc-resp", "ascii");
const LABEL_PAIR = Buffer.from("ictrl-pair", "ascii");
const LABEL_WRAP = Buffer.from("ictrl-wrap", "ascii");

function u64be(value: number): Buffer {
  const b = Buffer.allocUnsafe(8);
  b.writeBigUInt64BE(BigInt(value), 0);
  return b;
}

function makeTempDir(t: test.TestContext): string {
  const dir = mkdtempSync(path.join(os.tmpdir(), "afield-phone-ictrl-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

interface FakeIctrlOptions {
  delayMs?: number;
  rejectRpc401?: boolean;
  tamperResponseTag?: boolean;
}

class FakeIctrlServer {
  private readonly server: http.Server;
  readonly devicePrivate = Buffer.from("202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f", "hex");
  readonly devicePublic = x25519(this.devicePrivate, X25519_BASE);
  readonly key = randomBytes(32);
  readonly tok = createHash("sha256").update(this.key).digest().subarray(0, 4).toString("hex");
  pairRequests = 0;
  rpcCalls: Array<{ method: string; params: Record<string, unknown> }> = [];
  options: FakeIctrlOptions;
  baseUrl = "";

  constructor(options: FakeIctrlOptions = {}) {
    this.options = options;
    this.server = http.createServer((req, res) => this.handle(req, res));
  }

  async start(): Promise<string> {
    await new Promise<void>((resolve) => this.server.listen(0, "127.0.0.1", () => resolve()));
    const address = this.server.address();
    assert.ok(address && typeof address === "object");
    this.baseUrl = `http://127.0.0.1:${address.port}`;
    return this.baseUrl;
  }

  async stop(): Promise<void> {
    await new Promise<void>((resolve) => {
      this.server.close(() => resolve());
      this.server.closeAllConnections();
    });
  }

  private handle(req: http.IncomingMessage, res: http.ServerResponse): void {
    const chunks: Buffer[] = [];
    req.on("data", (chunk: Buffer) => chunks.push(chunk));
    req.on("end", () => {
      const respond = (): void => this.route(req, Buffer.concat(chunks), res);
      if (this.options.delayMs) setTimeout(respond, this.options.delayMs);
      else respond();
    });
  }

  private route(req: http.IncomingMessage, body: Buffer, res: http.ServerResponse): void {
    if (req.method === "GET" && req.url === "/skill") {
      res.writeHead(200, { "content-type": "text/plain" });
      res.end("skill text");
      return;
    }
    if (req.method === "GET" && req.url === "/schema") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end('{"methods":[]}');
      return;
    }
    if (req.method === "POST" && req.url === "/pair") {
      this.pairRequests += 1;
      const payload = JSON.parse(body.toString("utf8")) as { client_name?: string; pub?: string };
      const clientPub = Buffer.from(payload.pub ?? "", "base64");
      const shared = x25519(this.devicePrivate, clientPub);
      const wrap = hmacSha256(shared, Buffer.concat([LABEL_PAIR, clientPub, this.devicePublic]));
      const pad = hmacSha256(wrap, LABEL_WRAP);
      const tokenCt = Buffer.from(this.key.map((byte, index) => byte ^ pad[index]!));
      res.writeHead(200, { "content-type": "application/json" });
      res.end(
        JSON.stringify({
          pub: this.devicePublic.toString("base64"),
          token_ct: tokenCt.toString("hex"),
          device_id: "iphone-test",
          expires: "2026-12-19T00:00:00Z",
        }),
      );
      return;
    }
    if (req.method === "POST" && req.url === "/rpc") {
      if (this.options.rejectRpc401) {
        res.writeHead(401, { "content-type": "text/plain" });
        res.end("unauthorized");
        return;
      }
      const envelope = JSON.parse(body.toString("utf8")) as {
        v: number;
        tok: string;
        ts: number;
        nonce: string;
        ct: string;
        tag: string;
      };
      if (envelope.tok !== this.tok) {
        res.writeHead(401);
        res.end("unknown token");
        return;
      }
      const nonce = Buffer.from(envelope.nonce, "hex");
      const ciphertext = Buffer.from(envelope.ct, "base64");
      const kMac = hmacSha256(this.key, Buffer.concat([LABEL_MAC, nonce]));
      const signed = Buffer.concat([
        Buffer.from("v1", "ascii"),
        Buffer.from(this.tok, "hex"),
        u64be(envelope.ts),
        nonce,
        ciphertext,
      ]);
      const expectedTag = hmacSha256(kMac, signed);
      const actualTag = Buffer.from(envelope.tag, "hex");
      if (actualTag.length !== expectedTag.length || !timingSafeEqual(actualTag, expectedTag)) {
        res.writeHead(400);
        res.end("bad MAC");
        return;
      }
      const kEnc = hmacSha256(this.key, Buffer.concat([LABEL_ENC_REQ, nonce]));
      const plaintext = keystreamXor(kEnc, nonce, ciphertext);
      const request = JSON.parse(plaintext.toString("utf8")) as {
        jsonrpc: string;
        method: string;
        params: Record<string, unknown>;
        id: number;
      };
      this.rpcCalls.push({ method: request.method, params: request.params });
      const resultBody = Buffer.from(
        JSON.stringify({ jsonrpc: "2.0", id: request.id, result: { ok: true, method: request.method, params: request.params } }),
        "utf8",
      );
      const kEncResp = hmacSha256(this.key, Buffer.concat([LABEL_ENC_RESP, nonce]));
      const responseCt = keystreamXor(kEncResp, nonce, resultBody);
      const responseTag = hmacSha256(kMac, Buffer.concat([Buffer.from("resp", "ascii"), nonce, responseCt]));
      if (this.options.tamperResponseTag) responseTag[0]! ^= 0xff;
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ct: responseCt.toString("base64"), tag: responseTag.toString("hex") }));
      return;
    }
    res.writeHead(404);
    res.end();
  }
}

test("x25519 matches the RFC 7748 vectors and a fixed scalar pair", () => {
  const alicePriv = Buffer.from("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a", "hex");
  const alicePub = x25519(alicePriv, X25519_BASE);
  assert.equal(alicePub.toString("hex"), "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a");
  const bobPub = Buffer.from("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f", "hex");
  assert.equal(
    x25519(alicePriv, bobPub).toString("hex"),
    "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742",
  );
  const fixedPriv = Buffer.from("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "hex");
  assert.equal(x25519(fixedPriv, X25519_BASE).toString("hex"), "8f40c5adb68f25624ae5b214ea767a6ec94d829d3d7b5e1ad1ba6f3e2138285f");
});

test("pair + call + getText round-trip through a loopback fake iCTRL", async (t) => {
  const dir = makeTempDir(t);
  const server = new FakeIctrlServer();
  const baseUrl = await server.start();
  t.after(() => server.stop());
  const tokenPath = tokenPathFor(dir);
  const fixedPriv = Buffer.from("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "hex");
  const paired = await pair(baseUrl, "Test Mac", { tokenPath, privateKey: fixedPriv });
  assert.equal(paired.deviceId, "iphone-test");
  assert.equal(paired.fingerprint, createHash("sha256").update(x25519(fixedPriv, X25519_BASE)).digest("hex").slice(0, 8));
  assert.equal(server.pairRequests, 1);
  // Token store: mode 0600, keyed by the local bridge base URL, holds the unwrapped key.
  assert.equal(statSync(tokenPath).mode & 0o777, 0o600);
  const record = await loadRecord(tokenPath, baseUrl);
  assert.ok(record);
  assert.equal(record.key, server.key.toString("hex"));
  assert.equal(record.tok, server.tok);
  assert.equal(
    (JSON.parse(readFileSync(tokenPath, "utf8")) as Record<string, unknown>)[baseUrl] !== undefined,
    true,
  );

  const result = await call(baseUrl, "device.info", { nested: { a: 1 } }, { tokenPath });
  assert.equal(result.jsonrpc, "2.0");
  assert.deepEqual(result.result, { ok: true, method: "device.info", params: { nested: { a: 1 } } });
  assert.deepEqual(server.rpcCalls, [{ method: "device.info", params: { nested: { a: 1 } } }]);

  assert.equal(await getText(baseUrl, "/skill"), "skill text");
  assert.equal(await getText(baseUrl, "/schema"), '{"methods":[]}');
});

test("pairing is required when no token exists and when the phone rejects the token", async (t) => {
  const dir = makeTempDir(t);
  const server = new FakeIctrlServer();
  const baseUrl = await server.start();
  t.after(() => server.stop());
  const tokenPath = tokenPathFor(dir);
  await assert.rejects(() => call(baseUrl, "x", undefined, { tokenPath }), (err: unknown) => err instanceof IctrlPairingRequired);
  await pair(baseUrl, "Test Mac", { tokenPath });
  server.options.rejectRpc401 = true;
  await assert.rejects(() => call(baseUrl, "x", undefined, { tokenPath }), (err: unknown) => err instanceof IctrlPairingRequired);
});

test("a tampered response MAC is rejected", async (t) => {
  const dir = makeTempDir(t);
  const server = new FakeIctrlServer({ tamperResponseTag: true });
  const baseUrl = await server.start();
  t.after(() => server.stop());
  const tokenPath = tokenPathFor(dir);
  await pair(baseUrl, "Test Mac", { tokenPath });
  await assert.rejects(
    () => call(baseUrl, "x", undefined, { tokenPath }),
    (err: unknown) => err instanceof IctrlError && err.message.includes("MAC mismatch"),
  );
});

test("pair reports a timeout instead of hanging", async (t) => {
  const dir = makeTempDir(t);
  const server = new FakeIctrlServer({ delayMs: 200 });
  const baseUrl = await server.start();
  t.after(() => server.stop());
  await assert.rejects(
    () => pair(baseUrl, "Test Mac", { tokenPath: tokenPathFor(dir), timeoutMs: 30 }),
    (err: unknown) => err instanceof IctrlError && err.message.includes("timed out"),
  );
});

test("loopback calls ignore HTTP_PROXY environment settings", async (t) => {
  const dir = makeTempDir(t);
  const server = new FakeIctrlServer();
  const baseUrl = await server.start();
  t.after(() => server.stop());
  const prevProxy = process.env.HTTP_PROXY;
  const prevLower = process.env.http_proxy;
  process.env.HTTP_PROXY = "http://127.0.0.1:1";
  process.env.http_proxy = "http://127.0.0.1:1";
  t.after(() => {
    if (prevProxy === undefined) delete process.env.HTTP_PROXY;
    else process.env.HTTP_PROXY = prevProxy;
    if (prevLower === undefined) delete process.env.http_proxy;
    else process.env.http_proxy = prevLower;
  });
  const tokenPath = tokenPathFor(dir);
  await pair(baseUrl, "Test Mac", { tokenPath });
  const result = await call(baseUrl, "ping", {}, { tokenPath });
  assert.equal(result.result !== undefined, true);
});

test("hmac and keystream primitives match their reference layout", () => {
  const key = Buffer.from("00".repeat(32), "hex");
  const nonce = Buffer.from("01".repeat(16), "hex");
  const h = createHmac("sha256", key).update("abc").digest();
  assert.deepEqual(hmacSha256(key, Buffer.from("abc")), h);
  const plain = Buffer.from("hello world");
  const cipher = keystreamXor(key, nonce, plain);
  assert.equal(cipher.equals(plain), false);
  assert.deepEqual(keystreamXor(key, nonce, cipher), plain);
});
