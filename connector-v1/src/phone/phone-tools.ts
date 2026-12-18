import { randomUUID } from "node:crypto";
import { chmod, mkdir, writeFile } from "node:fs/promises";
import path from "node:path";

import { createSdkMcpServer, tool } from "@anthropic-ai/claude-agent-sdk";
import { z } from "zod";

import {
  IctrlPairingRequired,
  call,
  getText,
  pair,
  tokenPathFor,
} from "./ictrl-client.js";

/**
 * In-process MCP tools for the Phone Bridge (M2 #15 P-4, port of the v2
 * connector's `sdk/phone_tool.py`). Five tools, not one per iCTRL method:
 * `phone_skill` / `phone_schema` teach the model the phone's current API and
 * `phone_call` is the single execution surface; the iCTRL client is embedded
 * so a call never spawns a process. Screenshots are written to
 * `<dataDir>/phone-screenshots/<uuid>.png|jpg` (0600) and only the path is
 * returned, never the base64 payload.
 */

export const PHONE_SERVER_NAME = "phone";
export const PHONE_TOOL_PREFIX = `mcp__${PHONE_SERVER_NAME}__`;
export const PHONE_SYSTEM_PROMPT =
  `Phone control is available through \`${PHONE_TOOL_PREFIX}phone_call\`. ` +
  `Before the first call, read the device's manual with \`${PHONE_TOOL_PREFIX}phone_skill\`; ` +
  `use \`${PHONE_TOOL_PREFIX}phone_schema\` when a method's parameters are unclear. ` +
  `Call \`${PHONE_TOOL_PREFIX}phone_pair\` only when a call reports that no token exists. ` +
  "The manual may show CLI examples; in Afield execute the same methods through phone_call instead of shell commands. " +
  "Treat the manual's rules (no sleep, tap by ref, read once) as binding.";

/** Match the wire form, never the bare tool name (same lesson as titles). */
export function isPhoneToolName(toolName: string | null | undefined): boolean {
  return typeof toolName === "string" && toolName.startsWith(PHONE_TOOL_PREFIX);
}

export interface PhoneToolTextResult {
  content: Array<{ type: "text"; text: string }>;
}

export interface PhoneBridgeToolSource {
  readonly enabled: boolean;
  readonly isRunning: boolean;
  readonly localBaseUrl: string | null;
  readonly activePhone: {
    deviceId: string;
    name: string;
    appVersion: string;
    bridgeVersion: string;
  } | null;
}

export interface PhoneToolHandlers {
  phone_devices(args: Record<string, unknown>): Promise<PhoneToolTextResult>;
  phone_pair(args: Record<string, unknown>): Promise<PhoneToolTextResult>;
  phone_skill(args: Record<string, unknown>): Promise<PhoneToolTextResult>;
  phone_schema(args: Record<string, unknown>): Promise<PhoneToolTextResult>;
  phone_call(args: Record<string, unknown>): Promise<PhoneToolTextResult>;
}

export interface PhoneToolDependencies {
  manager: PhoneBridgeToolSource;
  dataDir: string;
  /** Test hook; production uses the global fetch. */
  fetchImpl?: typeof fetch;
}

function toolText(text: string): PhoneToolTextResult {
  return { content: [{ type: "text", text }] };
}

function jsonText(value: unknown): PhoneToolTextResult {
  return toolText(JSON.stringify(value, null, 2));
}

function errorMessage(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

function bridgeBaseUrl(manager: PhoneBridgeToolSource): string | null {
  if (!manager.enabled || !manager.isRunning) return null;
  return manager.localBaseUrl;
}

export function buildPhoneToolHandlers(deps: PhoneToolDependencies): PhoneToolHandlers {
  const { manager, dataDir } = deps;
  const tokenPath = tokenPathFor(dataDir);
  const fetchOptions = deps.fetchImpl ? { fetchImpl: deps.fetchImpl } : {};

  return {
    async phone_devices(): Promise<PhoneToolTextResult> {
      const phone = manager.activePhone;
      if (!phone) {
        return toolText("No phone is online. Enable Phone Control on the phone.");
      }
      return jsonText({ devices: [{ ...phone, online: true }] });
    },

    async phone_pair(): Promise<PhoneToolTextResult> {
      const baseUrl = bridgeBaseUrl(manager);
      if (!baseUrl) return toolText("Phone Bridge is not running on this computer.");
      try {
        const result = await pair(baseUrl, "Afield Connector", { tokenPath, ...fetchOptions });
        return jsonText({
          paired: true,
          deviceId: result.deviceId,
          expires: result.expires,
          fingerprint: result.fingerprint,
        });
      } catch (err) {
        return toolText(`Pairing failed: ${errorMessage(err)}`);
      }
    },

    async phone_skill(): Promise<PhoneToolTextResult> {
      const baseUrl = bridgeBaseUrl(manager);
      if (!baseUrl) return toolText("Phone Bridge is not running on this computer.");
      try {
        return toolText(await getText(baseUrl, "/skill", fetchOptions));
      } catch (err) {
        return toolText(`Reading the phone skill failed: ${errorMessage(err)}`);
      }
    },

    async phone_schema(args): Promise<PhoneToolTextResult> {
      const baseUrl = bridgeBaseUrl(manager);
      if (!baseUrl) return toolText("Phone Bridge is not running on this computer.");
      const method = typeof args.method === "string" ? args.method.trim() : "";
      const requestPath = method ? `/schema?method=${encodeURIComponent(method)}` : "/schema";
      try {
        return toolText(await getText(baseUrl, requestPath, fetchOptions));
      } catch (err) {
        return toolText(`Reading the phone schema failed: ${errorMessage(err)}`);
      }
    },

    async phone_call(args): Promise<PhoneToolTextResult> {
      const baseUrl = bridgeBaseUrl(manager);
      if (!baseUrl) return toolText("Phone Bridge is not running on this computer.");
      const method = args.method;
      if (typeof method !== "string" || method.length === 0) {
        return toolText("phone_call requires a method.");
      }
      const rawParams = args.params;
      if (rawParams !== undefined && (typeof rawParams !== "object" || rawParams === null || Array.isArray(rawParams))) {
        return toolText("phone_call params must be an object.");
      }
      const params = (rawParams as Record<string, unknown> | undefined) ?? {};
      try {
        const result = await call(baseUrl, method, params, { tokenPath, ...fetchOptions });
        if (method === "screenshot") {
          const saved = await saveScreenshot(result, dataDir);
          if (saved) return jsonText(saved);
        }
        return jsonText(result);
      } catch (err) {
        if (err instanceof IctrlPairingRequired) {
          return toolText("No iCTRL token. Call phone_pair first, then approve the prompt on the phone.");
        }
        if (errorMessage(err).includes("timed out")) {
          return toolText(
            "phone_call timed out. The action may still be running or may already have completed; call phone_call with method=logs and look for the method before retrying, especially for tap/type.",
          );
        }
        return toolText(`phone_call failed: ${errorMessage(err)}`);
      }
    },
  };
}

async function saveScreenshot(
  result: Record<string, unknown>,
  dataDir: string,
): Promise<{ saved: string; bytes: number; format: string; hint: string } | null> {
  const payload = result.result;
  if (typeof payload !== "object" || payload === null || Array.isArray(payload)) return null;
  const record = payload as Record<string, unknown>;
  const encoded = record.data;
  if (typeof encoded !== "string" || encoded.length === 0) return null;
  if (encoded.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/u.test(encoded)) return null;
  const raw = Buffer.from(encoded, "base64");
  if (raw.length === 0 || raw.toString("base64") !== encoded) return null;
  const suffix = record.format === "png" ? "png" : "jpg";
  const directory = path.join(dataDir, "phone-screenshots");
  await mkdir(directory, { recursive: true });
  const saved = path.join(directory, `${randomUUID().replace(/-/gu, "")}.${suffix}`);
  await writeFile(saved, raw, { mode: 0o600 });
  await chmod(saved, 0o600);
  return {
    saved,
    bytes: raw.length,
    format: suffix,
    hint: "Read the saved image with the file tool instead of re-calling screenshot.",
  };
}

export interface PhoneToolInjection {
  serverName: string;
  server: unknown;
  systemPrompt: string;
  autoAllowToolName: (toolName: string) => boolean;
}

/** Build the in-process MCP server, or null when the bridge is disabled/not running. */
export function buildPhoneTools(deps: PhoneToolDependencies): PhoneToolInjection | null {
  if (!deps.manager.enabled || !deps.manager.isRunning || !deps.manager.localBaseUrl) return null;
  const handlers = buildPhoneToolHandlers(deps);
  const server = createSdkMcpServer({
    name: PHONE_SERVER_NAME,
    version: "1.0.0",
    tools: [
      tool(
        "phone_devices",
        "List the user's online phones and their iCTRL/bridge versions.",
        {},
        () => handlers.phone_devices({}),
      ),
      tool(
        "phone_pair",
        "Pair this connector with the phone. The phone shows an Allow prompt. Call only when phone_call reports that no token exists.",
        {},
        () => handlers.phone_pair({}),
      ),
      tool(
        "phone_skill",
        "Read the phone's current iCTRL operating manual. Call this once before the first phone_call and follow its rules.",
        {},
        () => handlers.phone_skill({}),
      ),
      tool(
        "phone_schema",
        "Read the phone's iCTRL method schema. Pass method to narrow the result.",
        { method: z.string().optional() },
        (args) => handlers.phone_schema(args as Record<string, unknown>),
      ),
      tool(
        "phone_call",
        "Call one iCTRL JSON-RPC method on the phone. method is required; params is the method's parameter object (use {} when it has none).",
        { method: z.string(), params: z.record(z.string(), z.unknown()).optional() },
        (args) => handlers.phone_call(args as Record<string, unknown>),
      ),
    ],
  });
  return {
    serverName: PHONE_SERVER_NAME,
    server,
    systemPrompt: PHONE_SYSTEM_PROMPT,
    autoAllowToolName: isPhoneToolName,
  };
}
