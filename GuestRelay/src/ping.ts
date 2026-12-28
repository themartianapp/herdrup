// Anonymous usage signals:
// - Daily usage ping (POST /v1/ping, usage-ping contract 2026-11-02): dataset herdrup_usage.
// - First-steps funnel (POST /v1/first-step, first-steps contract 2026-12-28): dataset herdrup_first_steps.
// Nothing about a signal is logged: not its body, IP, headers or outcome. Only a missing
// binding or an internal error logs, and then only endpoint and outcome.
import { errorResponse, log, readCapped, type Endpoint, type Env } from "./relay";

/** Largest ping / first-step body. Both contracts' bodies are under 200 bytes. */
export const MAX_PING_BYTES = 512;

export const FIRST_STEP_APPS = [
  "ios",
  "ipados",
  "macos-catalyst",
  "android",
  "desktop-macos",
  "desktop-linux",
  "desktop-windows",
] as const;

export const PING_APPS = [...FIRST_STEP_APPS, "web"] as const;

export const FIRST_STEPS = [
  "opened",
  "connect_tried",
  "connect_failed",
  "connected",
  "agent_seen",
  "message_sent",
  "push_allowed",
] as const;

export const FIRST_STEP_HERDR = ["ordinary", "ours"] as const;

export const FIRST_STEP_REASONS = [
  "no_answer",
  "login_refused",
  "host_key",
  "herdr_missing",
  "herdr_too_old",
  "other",
] as const;

const PING_KEYS = ["app", "build", "install", "v", "version"];
const FIRST_STEP_KEYS = ["app", "build", "install", "step", "v", "version"];
const FIRST_STEP_CONNECTED_KEYS = ["app", "build", "herdr", "install", "step", "v", "version"];
const FIRST_STEP_FAILED_KEYS = ["app", "build", "install", "reason", "step", "v", "version"];

// 16 random bytes as b64url without padding.
const INSTALL = /^[A-Za-z0-9_-]{22}$/;
const VERSION_OR_BUILD = /^[0-9A-Za-z._-]{1,32}$/;

interface Ping {
  install: string;
  app: string;
  version: string;
  build: string;
}

interface FirstStep extends Ping {
  step: (typeof FIRST_STEPS)[number];
  herdr: "" | (typeof FIRST_STEP_HERDR)[number];
  reason: "" | (typeof FIRST_STEP_REASONS)[number];
}

/** `POST /v1/ping`: 204 once the data point is written, 400 for anything but the exact schema. */
export async function handlePing(request: Request, env: Env): Promise<Response> {
  return handleSignal(request, env, "/v1/ping", env.USAGE, parsePing, (ping) => ({
    indexes: [ping.install],
    blobs: [ping.app, ping.version, ping.build],
    doubles: [1],
  }));
}

/** `POST /v1/first-step`: 204 once the data point is written, 400 for anything but the exact schema. */
export async function handleFirstStep(request: Request, env: Env): Promise<Response> {
  return handleSignal(request, env, "/v1/first-step", env.FIRST_STEPS, parseFirstStep, (event) => ({
    indexes: [event.install],
    blobs: [event.app, event.version, event.build, event.step, event.herdr, event.reason],
    doubles: [1],
  }));
}

async function handleSignal<T>(
  request: Request,
  env: Env,
  endpoint: Endpoint,
  dataset: AnalyticsEngineDataset | undefined,
  parse: (body: ArrayBuffer) => T | null,
  toPoint: (value: T) => AnalyticsEngineDataPoint,
): Promise<Response> {
  if (request.method !== "POST") return errorResponse(405, "method_not_allowed", { Allow: "POST" });
  try {
    if (env.PING_LIMIT === undefined || dataset === undefined) {
      log({ endpoint, outcome: "not_configured" });
      return errorResponse(500, "not_configured");
    }
    // Shared per-IP budget for usage signals, checked before the body is read, so pings and
    // first-step signals never spend the host or guest connect limits.
    const ip = request.headers.get("CF-Connecting-IP") ?? "unknown";
    if (!(await env.PING_LIMIT.limit({ key: ip })).success) return errorResponse(429, "rate_limited");
    const body = await readCapped(request, MAX_PING_BYTES);
    const parsed = body === null ? null : parse(body);
    if (parsed === null) return errorResponse(400, "bad_request");
    dataset.writeDataPoint(toPoint(parsed));
    return new Response(null, { status: 204 });
  } catch {
    // The error itself is deliberately not logged: it may echo request content.
    log({ endpoint, outcome: "internal_error" });
    return errorResponse(500, "internal_error");
  }
}

function decodeObject(body: ArrayBuffer): Record<string, unknown> | null {
  let value: unknown;
  try {
    value = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(body));
  } catch {
    return null;
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
  return value as Record<string, unknown>;
}

function parseBase(fields: Record<string, unknown>, apps: readonly string[]): Ping | null {
  const { v, install, app, version, build } = fields;
  if (v !== 1) return null;
  if (typeof install !== "string" || !INSTALL.test(install)) return null;
  if (typeof app !== "string" || !apps.includes(app)) return null;
  if (typeof version !== "string" || !VERSION_OR_BUILD.test(version)) return null;
  if (typeof build !== "string" || !VERSION_OR_BUILD.test(build)) return null;
  return { install, app, version, build };
}

/** The ping, or null unless the body is exactly the contract's JSON object. */
function parsePing(body: ArrayBuffer): Ping | null {
  const fields = decodeObject(body);
  if (fields === null) return null;
  if (Object.keys(fields).sort().join() !== PING_KEYS.join()) return null;
  return parseBase(fields, PING_APPS);
}

/** The first-step event, or null unless the body is exactly the contract's JSON object. */
function parseFirstStep(body: ArrayBuffer): FirstStep | null {
  const fields = decodeObject(body);
  if (fields === null) return null;
  const { step } = fields;
  if (typeof step !== "string" || !(FIRST_STEPS as readonly string[]).includes(step)) return null;
  const expectedKeys =
    step === "connected"
      ? FIRST_STEP_CONNECTED_KEYS
      : step === "connect_failed"
        ? FIRST_STEP_FAILED_KEYS
        : FIRST_STEP_KEYS;
  if (Object.keys(fields).sort().join() !== expectedKeys.join()) return null;
  const base = parseBase(fields, FIRST_STEP_APPS);
  if (base === null) return null;
  if (step === "connected") {
    const { herdr } = fields;
    if (typeof herdr !== "string" || !(FIRST_STEP_HERDR as readonly string[]).includes(herdr)) return null;
    return { ...base, step, herdr: herdr as FirstStep["herdr"], reason: "" };
  }
  if (step === "connect_failed") {
    const { reason } = fields;
    if (typeof reason !== "string" || !(FIRST_STEP_REASONS as readonly string[]).includes(reason)) return null;
    return { ...base, step, herdr: "", reason: reason as FirstStep["reason"] };
  }
  return { ...base, step: step as FirstStep["step"], herdr: "", reason: "" };
}
