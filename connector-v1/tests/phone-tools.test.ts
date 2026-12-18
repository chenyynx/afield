import assert from "node:assert/strict";
import { createHash, createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, statSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import {
  hmacSha256,
  keystreamXor,
  x25519,
} from "../src/phone/ictrl-client.js";
import {
  PHONE_SERVER_NAME,
  PHONE_SYSTEM_PROMPT,
  PHONE_TOOL_PREFIX,
  buildPhoneToolHandlers,
  buildPhoneTools,
  isPhoneToolName,
  type PhoneBridgeToolSource,
} from "../src/phone/phone-tools.js";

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
  const dir = mkdtempSync(path.join(os.tmpdir(), "afield-phone-tools-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

class FakeIctrlFetch {
  readonly key = randomBytes(32);
  readonly tok = createHash("sha256").update(this.key).digest().subarray(0, 4).toString("hex");
  readonly devicePrivate = Buffer.from("202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f", "hex");
  readonly devicePublic = x25519(this.devicePrivate, X25519_BASE);
  requests: string[] = [];
  rpcMethods: Array<{ method: string; params: Record<string, unknown> }> = [];
  screenshotBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a]);

  readonly fetchImpl: typeof fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const raw = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    const url = new URL(raw);
    this.requests.push(`${url.pathname}${url.search}`);
    if (url.pathname === "/skill") return new Response("skill manual", { status: 200 });
    if (url.pathname === "/schema") {
      return new Response(`schema:${url.searchParams.get("method") ?? "all"}`, { status: 200 });
    }
    if (url.pathname === "/pair") {
      const payload = JSON.parse(String(init?.body ?? "{}")) as { pub?: string };
      const clientPub = Buffer.from(payload.pub ?? "", "base64");
      const shared = x25519(this.devicePrivate, clientPub);
      const wrap = hmacSha256(shared, Buffer.concat([LABEL_PAIR, clientPub, this.devicePublic]));
      const pad = hmacSha256(wrap, LABEL_WRAP);
      const tokenCt = Buffer.from(this.key.map((byte, index) => byte ^ pad[index]!));
      return new Response(
        JSON.stringify({
          pub: this.devicePublic.toString("base64"),
          token_ct: tokenCt.toString("hex"),
          device_id: "iphone-tools",
          expires: "2026-12-19T00:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.pathname === "/rpc") {
      const envelope = JSON.parse(String(init?.body ?? "{}")) as {
        tok: string;
        ts: number;
        nonce: string;
        ct: string;
        tag: string;
      };
      if (envelope.tok !== this.tok) return new Response("unknown token", { status: 401 });
      const nonce = Buffer.from(envelope.nonce, "hex");
      const ciphertext = Buffer.from(envelope.ct, "base64");
      const kMac = hmacSha256(this.key, Buffer.concat([LABEL_MAC, nonce]));
      const expectedTag = hmacSha256(
        kMac,
        Buffer.concat([
          Buffer.from("v1", "ascii"),
          Buffer.from(this.tok, "hex"),
          u64be(envelope.ts),
          nonce,
          ciphertext,
        ]),
      );
      const actualTag = Buffer.from(envelope.tag, "hex");
      if (actualTag.length !== expectedTag.length || !timingSafeEqual(actualTag, expectedTag)) {
        return new Response("bad MAC", { status: 400 });
      }
      const kEnc = hmacSha256(this.key, Buffer.concat([LABEL_ENC_REQ, nonce]));
      const request = JSON.parse(keystreamXor(kEnc, nonce, ciphertext).toString("utf8")) as {
        id: number;
        method: string;
        params: Record<string, unknown>;
      };
      this.rpcMethods.push({ method: request.method, params: request.params });
      const result =
        request.method === "screenshot"
          ? { result: { data: this.screenshotBytes.toString("base64"), format: "png" } }
          : { result: { ok: true, method: request.method, params: request.params } };
      const body = Buffer.from(JSON.stringify({ jsonrpc: "2.0", id: request.id, ...result }), "utf8");
      const kEncResp = hmacSha256(this.key, Buffer.concat([LABEL_ENC_RESP, nonce]));
      const responseCt = keystreamXor(kEncResp, nonce, body);
      const responseTag = hmacSha256(kMac, Buffer.concat([Buffer.from("resp", "ascii"), nonce, responseCt]));
      return new Response(JSON.stringify({ ct: responseCt.toString("base64"), tag: responseTag.toString("hex") }), {
        status: 200,
      });
    }
    return new Response("not found", { status: 404 });
  };
}

function toolSource(overrides: Partial<PhoneBridgeToolSource> = {}): PhoneBridgeToolSource {
  return {
    enabled: true,
    isRunning: true,
    localBaseUrl: "http://127.0.0.1:18200",
    activePhone: null,
    ...overrides,
  };
}

test("phone tools are gated on a running bridge and match only the phone wire prefix", () => {
  const base = toolSource();
  assert.equal(
    buildPhoneTools({ manager: toolSource({ enabled: false }), dataDir: "/tmp/x" }),
    null,
  );
  assert.equal(
    buildPhoneTools({ manager: toolSource({ isRunning: false }), dataDir: "/tmp/x" }),
    null,
  );
  assert.equal(
    buildPhoneTools({ manager: toolSource({ localBaseUrl: null }), dataDir: "/tmp/x" }),
    null,
  );
  const built = buildPhoneTools({ manager: base, dataDir: "/tmp/x" });
  assert.ok(built);
  assert.equal(built.serverName, PHONE_SERVER_NAME);
  assert.equal(built.serverName, "phone");
  assert.equal(built.systemPrompt, PHONE_SYSTEM_PROMPT);
  assert.ok(built.systemPrompt.includes(`${PHONE_TOOL_PREFIX}phone_call`));
  assert.equal(built.autoAllowToolName(`${PHONE_TOOL_PREFIX}phone_call`), true);
  assert.equal(built.autoAllowToolName("mcp__change-title__change_title"), false);
  assert.equal(built.autoAllowToolName("phone_call"), false);
  assert.equal(isPhoneToolName("mcp__phone__phone_skill"), true);
  assert.equal(isPhoneToolName(null), false);
  // The SDK server is an in-process `phone` server instance.
  assert.equal((built.server as { name?: string }).name, "phone");
});

test("phone_devices reports the attached phone or a clear online message", async () => {
  const offline = buildPhoneToolHandlers({ manager: toolSource(), dataDir: "/tmp/x" });
  const none = await offline.phone_devices({});
  assert.match(none.content[0]!.text, /No phone is online/u);

  const online = buildPhoneToolHandlers({
    manager: toolSource({
      activePhone: { deviceId: "iphone-1", name: "pp iPhone", appVersion: "1.0", bridgeVersion: "1" },
    }),
    dataDir: "/tmp/x",
  });
  const result = await online.phone_devices({});
  const parsed = JSON.parse(result.content[0]!.text) as {
    devices: Array<{ deviceId: string; online: boolean }>;
  };
  assert.equal(parsed.devices[0]!.deviceId, "iphone-1");
  assert.equal(parsed.devices[0]!.online, true);
});

test("phone_pair, phone_call, phone_skill and phone_schema round-trip through the bridge base URL", async (t) => {
  const dir = makeTempDir(t);
  const fake = new FakeIctrlFetch();
  const handlers = buildPhoneToolHandlers({ manager: toolSource(), dataDir: dir, fetchImpl: fake.fetchImpl });

  // Without a token a call teaches the model to pair first.
  const unpaired = await handlers.phone_call({ method: "device.info", params: {} });
  assert.match(unpaired.content[0]!.text, /Call phone_pair first/u);

  const paired = await handlers.phone_pair({});
  const pairJson = JSON.parse(paired.content[0]!.text) as { paired: boolean; deviceId: string };
  assert.equal(pairJson.paired, true);
  assert.equal(pairJson.deviceId, "iphone-tools");
  assert.equal(statSync(path.join(dir, "ictrl-token.json")).mode & 0o777, 0o600);

  const skill = await handlers.phone_skill({});
  assert.equal(skill.content[0]!.text, "skill manual");
  const schema = await handlers.phone_schema({ method: "tap" });
  assert.equal(schema.content[0]!.text, "schema:tap");
  assert.ok(fake.requests.includes("/schema?method=tap"));
  const allSchema = await handlers.phone_schema({});
  assert.equal(allSchema.content[0]!.text, "schema:all");

  const called = await handlers.phone_call({ method: "device.info", params: { verbose: true } });
  const callJson = JSON.parse(called.content[0]!.text) as { result: { ok: boolean; method: string } };
  assert.equal(callJson.result.ok, true);
  assert.equal(callJson.result.method, "device.info");
  assert.deepEqual(fake.rpcMethods.at(-1), { method: "device.info", params: { verbose: true } });

  // Invalid arguments are text errors, never crashes.
  assert.match((await handlers.phone_call({})).content[0]!.text, /requires a method/u);
  assert.match((await handlers.phone_call({ method: "x", params: [] })).content[0]!.text, /params must be an object/u);
});

test("screenshot results are written once with 0600 and only the path is returned", async (t) => {
  const dir = makeTempDir(t);
  const fake = new FakeIctrlFetch();
  const handlers = buildPhoneToolHandlers({ manager: toolSource(), dataDir: dir, fetchImpl: fake.fetchImpl });
  await handlers.phone_pair({});
  const result = await handlers.phone_call({ method: "screenshot", params: {} });
  const text = result.content[0]!.text;
  const parsed = JSON.parse(text) as { saved: string; bytes: number; format: string; hint: string };
  assert.ok(parsed.saved.startsWith(path.join(dir, "phone-screenshots")));
  assert.ok(parsed.saved.endsWith(".png"));
  assert.equal(parsed.bytes, fake.screenshotBytes.length);
  assert.equal(parsed.format, "png");
  assert.equal(statSync(parsed.saved).mode & 0o777, 0o600);
  assert.deepEqual(readFileSync(parsed.saved), fake.screenshotBytes);
  assert.equal(text.includes(fake.screenshotBytes.toString("base64")), false);
});

test("bridge-disabled handlers return a readable error instead of calling fetch", async () => {
  const fake = new FakeIctrlFetch();
  const handlers = buildPhoneToolHandlers({
    manager: toolSource({ enabled: false }),
    dataDir: "/tmp/x",
    fetchImpl: fake.fetchImpl,
  });
  const result = await handlers.phone_call({ method: "x" });
  assert.match(result.content[0]!.text, /not running/u);
  assert.equal(fake.requests.length, 0);
});
