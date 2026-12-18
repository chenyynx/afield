import { z } from "zod";

/**
 * Phone Bridge 1.0 wire contract (contracts/phone-bridge/1.0): the duplex
 * `afield.v1.Device/phone_attach` stream frames and its request input. The
 * phone→connector direction is the stream input; connector→phone is the
 * stream output. Frames are validated by the bridge manager itself (MeshCall
 * passes stream items through as values), so a malformed frame becomes a
 * `phone_bridge` error frame instead of a crashed stream.
 */

export const PHONE_ICT_CTRL_PORT = 8200 as const;
export const PHONE_BRIDGE_LOCAL_HOST = "127.0.0.1";
export const PHONE_BRIDGE_LOCAL_PORT = 18200;
export const PHONE_BRIDGE_CHUNK_BYTES = 64 * 1024;
export const PHONE_BRIDGE_MAX_FRAME_BYTES = 1024 * 1024;
/** base64 length of one maximum-size frame (1 MiB decoded). */
export const PHONE_BRIDGE_MAX_DATA_CHARS = 1_398_104;
export const PHONE_BRIDGE_MAX_BRIDGES = 4;
export const PHONE_BRIDGE_IDLE_MS = 300_000;
export const PHONE_BRIDGE_READY_MS = 10_000;
export const PHONE_BRIDGE_HEARTBEAT_MS = 30_000;
export const PHONE_BRIDGE_LIVENESS_MS = 90_000;

export const PhoneBridgeIdSchema = z
  .string()
  .regex(/^pb_[A-Za-z0-9_-]{8,64}$/u, "bridgeId must be pb_ followed by 8-64 URL-safe characters");

const PhoneBridgePortSchema = z.literal(PHONE_ICT_CTRL_PORT);
const PhoneBridgeSeqSchema = z.number().int().nonnegative();
const PhoneBridgeDataSchema = z.string().max(PHONE_BRIDGE_MAX_DATA_CHARS);
const PhoneBridgeReasonSchema = z.enum(["eof", "timeout", "error", "revoked"]);

export const PhoneToConnectorFrameSchema = z
  .discriminatedUnion("type", [
    z.object({
      type: z.literal("hello"),
      deviceId: z.string().min(1).max(128),
      name: z.string().max(128),
      appVersion: z.string().max(64),
      bridgeVersion: z.string().max(16),
    }),
    z.object({
      type: z.literal("ready"),
      bridgeId: PhoneBridgeIdSchema,
      port: PhoneBridgePortSchema,
    }),
    z.object({
      type: z.literal("data"),
      bridgeId: PhoneBridgeIdSchema,
      seq: PhoneBridgeSeqSchema,
      data: PhoneBridgeDataSchema,
    }),
    z.object({
      type: z.literal("error"),
      bridgeId: PhoneBridgeIdSchema.optional(),
      code: z.string().max(64),
      message: z.string().max(512),
    }),
    z.object({
      type: z.literal("close"),
      bridgeId: PhoneBridgeIdSchema,
      reason: PhoneBridgeReasonSchema,
    }),
    z.object({ type: z.literal("ping") }),
    z.object({ type: z.literal("pong") }),
  ])
  .meta({ id: "PhoneToConnectorFrame" });

export const ConnectorToPhoneFrameSchema = z
  .discriminatedUnion("type", [
    z.object({
      type: z.literal("registered"),
      deviceId: z.string().min(1).max(128),
    }),
    z.object({
      type: z.literal("open"),
      bridgeId: PhoneBridgeIdSchema,
      port: PhoneBridgePortSchema,
      connectorName: z.string().max(128).optional(),
    }),
    z.object({
      type: z.literal("data"),
      bridgeId: PhoneBridgeIdSchema,
      seq: PhoneBridgeSeqSchema,
      data: PhoneBridgeDataSchema,
    }),
    z.object({
      type: z.literal("close"),
      bridgeId: PhoneBridgeIdSchema,
      reason: PhoneBridgeReasonSchema,
    }),
    z.object({
      type: z.literal("error"),
      bridgeId: PhoneBridgeIdSchema.optional(),
      code: z.string().max(64),
      message: z.string().max(512),
    }),
    z.object({ type: z.literal("ping") }),
    z.object({ type: z.literal("pong") }),
  ])
  .meta({ id: "ConnectorToPhoneFrame" });

export const PhoneAttachRequestSchema = z
  .object({
    port: PhoneBridgePortSchema.optional(),
    purpose: z.string().max(64).optional(),
  })
  .meta({ id: "PhoneAttachRequest" });

export type PhoneToConnectorFrame = z.output<typeof PhoneToConnectorFrameSchema>;
export type ConnectorToPhoneFrame = z.input<typeof ConnectorToPhoneFrameSchema>;
export type PhoneAttachRequest = { port?: number; purpose?: string };
export type PhoneBridgeReason = z.output<typeof PhoneBridgeReasonSchema>;

/**
 * Strict base64 → bytes. Node's `Buffer.from(s, "base64")` silently drops
 * invalid characters, which would corrupt the relayed byte stream instead of
 * rejecting it; a bad frame must fail loudly. Returns null on any mismatch.
 */
export function decodePhoneBridgeData(data: unknown): Buffer | null {
  if (typeof data !== "string") return null;
  if (data.length > PHONE_BRIDGE_MAX_DATA_CHARS) return null;
  if (data.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/u.test(data)) return null;
  const bytes = Buffer.from(data, "base64");
  if (bytes.length > PHONE_BRIDGE_MAX_FRAME_BYTES) return null;
  // Canonical base64 only: reject unpadded/alternate spellings so the same
  // bytes always have exactly one wire representation across ends.
  if (bytes.toString("base64") !== data) return null;
  return bytes;
}
