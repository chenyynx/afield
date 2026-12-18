import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  ConnectorToPhoneFrameSchema,
  PhoneAttachRequestSchema,
  PhoneToConnectorFrameSchema,
  decodePhoneBridgeData,
  PHONE_BRIDGE_MAX_DATA_CHARS,
} from "../src/phone/phone-frames.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../..");
const CONTRACT_DIR = path.join(REPO_ROOT, "contracts", "phone-bridge", "1.0");

function readFixture(relative: string): unknown {
  return JSON.parse(readFileSync(path.join(CONTRACT_DIR, "fixtures", relative), "utf8")) as unknown;
}

test("phone-bridge/1.0 contract folder carries the frames and duplex schemas", () => {
  const frames = JSON.parse(readFileSync(path.join(CONTRACT_DIR, "frames.schema.json"), "utf8")) as {
    $defs: Record<string, unknown>;
  };
  const duplex = JSON.parse(readFileSync(path.join(CONTRACT_DIR, "duplex.schema.json"), "utf8")) as {
    $defs: Record<string, unknown>;
  };
  for (const def of [
    "PhoneToConnectorHello",
    "PhoneToConnectorReady",
    "PhoneToConnectorData",
    "PhoneToConnectorError",
    "PhoneToConnectorClose",
    "ConnectorToPhoneRegistered",
    "ConnectorToPhoneOpen",
    "ConnectorToPhoneData",
    "ConnectorToPhoneClose",
    "ConnectorToPhoneError",
    "ConnectorToPhonePing",
    "ConnectorToPhonePong",
  ]) {
    assert.ok(def in frames.$defs, `frames.schema.json has $defs.${def}`);
  }
  assert.ok("PhoneAttachRequest" in duplex.$defs);
  assert.ok("ConnectorToServerData" in frames.$defs === false);
});

test("valid phone-bridge fixtures match the frame and request schemas", () => {
  const cases: Array<[string, "input" | "output" | "request"]> = [
    ["valid/hello.json", "input"],
    ["valid/registered.json", "output"],
    ["valid/open.json", "output"],
    ["valid/data.json", "input"],
    ["valid/connector-data.json", "output"],
    ["valid/close.json", "input"],
    ["valid/connector-close.json", "output"],
    ["valid/error.json", "input"],
    ["valid/ping.json", "output"],
    ["valid/pong.json", "input"],
    ["valid/phone-attach-request.json", "request"],
  ];
  for (const [fixture, kind] of cases) {
    const value = readFixture(fixture);
    const schema =
      kind === "request"
        ? PhoneAttachRequestSchema
        : kind === "input"
          ? PhoneToConnectorFrameSchema
          : ConnectorToPhoneFrameSchema;
    const parsed = schema.safeParse(value);
    assert.equal(parsed.success, true, `${fixture} should validate as ${kind}`);
  }
  // ping/pong are channel-scoped and exist in both directions.
  assert.equal(ConnectorToPhoneFrameSchema.safeParse(readFixture("valid/ping.json")).success, true);
  assert.equal(PhoneToConnectorFrameSchema.safeParse(readFixture("valid/pong.json")).success, true);
  assert.equal(PhoneToConnectorFrameSchema.safeParse(readFixture("valid/ping.json")).success, true);
  assert.equal(ConnectorToPhoneFrameSchema.safeParse(readFixture("valid/pong.json")).success, true);
});

test("invalid phone-bridge fixtures are rejected", () => {
  const cases: Array<[string, "input" | "output" | "request"]> = [
    ["invalid/data-missing-seq.json", "input"],
    ["invalid/port-not-allowed.json", "request"],
    ["invalid/bad-bridge-id.json", "input"],
    ["invalid/close-bad-reason.json", "input"],
    ["invalid/open-wrong-port.json", "output"],
    ["invalid/error-missing-message.json", "input"],
  ];
  for (const [fixture, kind] of cases) {
    const value = readFixture(fixture);
    const schema =
      kind === "request"
        ? PhoneAttachRequestSchema
        : kind === "input"
          ? PhoneToConnectorFrameSchema
          : ConnectorToPhoneFrameSchema;
    assert.equal(schema.safeParse(value).success, false, `${fixture} must be rejected`);
  }
});

test("data frames are strict base64 within the 1 MiB limit", () => {
  assert.deepEqual(decodePhoneBridgeData("eyJqc29ucnBjIjoiMi4wIn0="), Buffer.from('{"jsonrpc":"2.0"}'));
  assert.deepEqual(decodePhoneBridgeData(""), Buffer.alloc(0));
  assert.equal(decodePhoneBridgeData("not base64!"), null);
  assert.equal(decodePhoneBridgeData("AA=A"), null);
  // Unpadded spelling is not canonical; one byte has exactly one wire form.
  assert.equal(decodePhoneBridgeData("QQ"), null);
  assert.equal(decodePhoneBridgeData("QQ==")?.toString(), "A");
  // 1 MiB decoded is the limit; one byte more is refused, never truncated.
  const max = Buffer.alloc(1024 * 1024, 0x61).toString("base64");
  assert.equal(decodePhoneBridgeData(max)?.length, 1024 * 1024);
  assert.ok(max.length <= PHONE_BRIDGE_MAX_DATA_CHARS);
  // 1 MiB + 1 byte still fits the character budget (same 4-char tail with a
  // different pad) but exceeds the decoded byte limit.
  const over = Buffer.alloc(1024 * 1024 + 1, 0x61).toString("base64");
  assert.equal(decodePhoneBridgeData(over), null);
  assert.equal(decodePhoneBridgeData("A".repeat(PHONE_BRIDGE_MAX_DATA_CHARS + 4)), null);
});
