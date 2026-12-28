// herdrup-guest: the relay between a guest's HerdrUp app and the host daemon that runs
// the shared agent (herdrup#309). One Durable Object per host_id pipes Noise_IK
// ciphertext between the host socket and its guest sockets, so it never sees plaintext.
// Log lines carry only endpoint, outcome and close code: never payloads, secrets, host ids
// or request paths (an invite link carries its secret, or a short link its key, in the
// path of /i/<payload>).
import type { HostRelay } from "./host";
import { handleInvite, type InviteBlob } from "./invite";
import { handleCrash } from "./crash";
import { handleFirstStep, handlePing } from "./ping";

export const VERSION = "1.0.0";

export interface Env {
  HOSTS: DurableObjectNamespace<HostRelay>;
  INVITES: DurableObjectNamespace<InviteBlob>;
  GUEST_CONNECT_LIMIT?: RateLimit;
  /** Guest connects from the MCP gateway (McpGatewayRelay), keyed by HerdrUp account. */
  GATEWAY_CONNECT_LIMIT?: RateLimit;
  HOST_CONNECT_LIMIT?: RateLimit;
  PING_LIMIT?: RateLimit;
  USAGE?: AnalyticsEngineDataset;
  FIRST_STEPS?: AnalyticsEngineDataset;
  CRASH_LIMIT?: RateLimit;
  /** R2 bucket `herdrup-crash-reports`: one object per accepted crash or hang report. */
  CRASHES?: R2Bucket;
  /** Secret for the admin reads of stored reports (Tools/crash/symbolicate.py). */
  CRASH_ADMIN_TOKEN?: string;
  ASSETS: Fetcher;
}

export type Endpoint = "/v1/host" | "/v1/guest" | "/v1/invite" | "/v1/ping" | "/v1/first-step" | "/v1/crash";

export interface LogLine {
  endpoint: Endpoint;
  outcome: string;
  code?: number;
}

export function log(line: LogLine): void {
  console.log(JSON.stringify(line));
}

// host_id is b64url of 16 bytes: 22 characters.
const SOCKET_PATH = /^\/v1\/(host|guest)\/[A-Za-z0-9_-]{22}$/;
// relay_secret is b64url of 32 bytes: 43 characters.
export const BEARER = /^Bearer ([A-Za-z0-9_-]{43})$/;
// An invite link: b64url of the invite JSON, or a short link's 12-character id and
// 22-character key (34 characters). A typical invite is under 1 KB; the cap leaves room for
// four 128-character labels in any script.
const INVITE_PATH = /^\/i\/[A-Za-z0-9_-]{1,4096}$/;
// A guest socket path on McpGatewayRelay, which serves nothing else.
const GUEST_PATH = /^\/v1\/guest\/([A-Za-z0-9_-]{22})$/;
/** The HerdrUp account a gateway relay upgrade is for. Only McpGatewayRelay reads it, and only
 *  a service binding reaches that entrypoint: on the public routes it means nothing. */
export const GATEWAY_ACCOUNT_HEADER = "X-Herdr-Mcp-Account";
// herdrup-accounts' account ids, as herdrup-mcp checks them.
const GATEWAY_ACCOUNT = /^[A-Za-z0-9_-]{1,128}$/;
// A short invite's blob, by id only (9 random bytes as b64url), never the key.
const INVITE_BLOB_PATH = /^\/v1\/invite\/([A-Za-z0-9_-]{12})$/;
// The browser guest (public/web, built by herdrup-desktop). Its files are served before the
// Worker runs; any other path under /web/ is a page of the app, which is its index.html.
const WEB_APP_PATH = /^\/web\/./;

export async function handleRequest(request: Request, env: Env): Promise<Response> {
  const { pathname } = new URL(request.url);
  if (request.method === "GET" && pathname === "/v1/health") {
    return json(200, { ok: true, version: VERSION });
  }
  if ((request.method === "GET" || request.method === "HEAD") && pathname === "/") {
    // The site's root is the browser app. Relative, so each custom domain stays on itself;
    // temporary like /web -> /web/, so browsers do not pin it.
    return new Response(null, { status: 307, headers: { Location: "/web/" } });
  }
  if (request.method === "GET" && INVITE_PATH.test(pathname)) {
    // The same page as /i; its script reads the payload from the path. The asset request
    // carries neither the path nor the original headers, and nothing here logs.
    return env.ASSETS.fetch(new URL("/i", request.url));
  }
  if (request.method === "GET" && WEB_APP_PATH.test(pathname)) {
    // As for /i/: the asset request carries neither the path nor the original headers, and
    // nothing here logs. /web/ gets index.html with its CSP and no-store from _headers.
    return env.ASSETS.fetch(new URL("/web/", request.url));
  }
  const invite = INVITE_BLOB_PATH.exec(pathname);
  if (invite !== null && (request.method === "PUT" || request.method === "GET" || request.method === "DELETE")) {
    return handleInvite(request, env, invite[1]);
  }
  if (pathname === "/v1/ping") return handlePing(request, env);
  if (pathname === "/v1/first-step") return handleFirstStep(request, env);
  if (pathname === "/v1/crash" || pathname.startsWith("/v1/crash/")) return handleCrash(request, env, pathname);
  const match = request.method === "GET" ? SOCKET_PATH.exec(pathname) : null;
  if (match === null) return errorResponse(404, "not_found");

  const endpoint: Endpoint = match[1] === "host" ? "/v1/host" : "/v1/guest";
  try {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      log({ endpoint, outcome: "upgrade_required" });
      return errorResponse(426, "upgrade_required", { Upgrade: "websocket" });
    }
    // Both limits run before the Durable Object, so floods neither create objects nor cost hashing.
    const limiter = endpoint === "/v1/host" ? env.HOST_CONNECT_LIMIT : env.GUEST_CONNECT_LIMIT;
    if (limiter === undefined) {
      log({ endpoint, outcome: "not_configured" });
      return errorResponse(500, "not_configured");
    }
    const ip = request.headers.get("CF-Connecting-IP") ?? "unknown";
    if (!(await limiter.limit({ key: ip })).success) {
      if (endpoint === "/v1/guest") return refuseGuest("rate_limited");
      log({ endpoint, outcome: "rate_limited" });
      return errorResponse(429, "rate_limited");
    }
    if (endpoint === "/v1/host" && !BEARER.test(request.headers.get("Authorization") ?? "")) {
      log({ endpoint, outcome: "unauthorized" });
      return errorResponse(401, "unauthorized");
    }
    const hostId = pathname.slice(pathname.lastIndexOf("/") + 1);
    return await env.HOSTS.get(env.HOSTS.idFromName(hostId)).fetch(request);
  } catch {
    // The error itself is deliberately not logged: it may echo request content.
    log({ endpoint, outcome: "internal_error" });
    return errorResponse(500, "internal_error");
  }
}

/**
 * A guest upgrade from the MCP gateway (herdrup-mcp), through its RELAY service binding to the
 * McpGatewayRelay entrypoint. The gateway calls from the AI apps' shared server addresses, so
 * the per-IP guest limit would make every user of one app share one budget. Here the limit is
 * GATEWAY_CONNECT_LIMIT keyed by the HerdrUp account the gateway names, which it can do
 * because nothing but a service binding reaches this entrypoint. The session itself is the
 * same as a browser guest's: Noise end to end, admitted by the host.
 */
export async function handleGatewayRequest(request: Request, env: Env): Promise<Response> {
  const endpoint: Endpoint = "/v1/guest";
  const match = request.method === "GET" ? GUEST_PATH.exec(new URL(request.url).pathname) : null;
  if (match === null) return errorResponse(404, "not_found");
  try {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      log({ endpoint, outcome: "upgrade_required" });
      return errorResponse(426, "upgrade_required", { Upgrade: "websocket" });
    }
    const account = request.headers.get(GATEWAY_ACCOUNT_HEADER);
    if (account === null || !GATEWAY_ACCOUNT.test(account)) {
      log({ endpoint, outcome: "bad_request" });
      return errorResponse(400, "bad_request");
    }
    const limiter = env.GATEWAY_CONNECT_LIMIT;
    if (limiter === undefined) {
      log({ endpoint, outcome: "not_configured" });
      return errorResponse(500, "not_configured");
    }
    if (!(await limiter.limit({ key: account })).success) return refuseGuest("rate_limited");
    return await env.HOSTS.get(env.HOSTS.idFromName(match[1]!)).fetch(request);
  } catch {
    log({ endpoint, outcome: "internal_error" });
    return errorResponse(500, "internal_error");
  }
}

export function json(status: number, body: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", ...headers },
  });
}

/**
 * An error before the WebSocket upgrade. The code also goes in X-Herdr-Guest-Error, because
 * URLSessionWebSocketTask cannot read the body of a failed upgrade.
 */
export function errorResponse(status: number, code: string, headers: Record<string, string> = {}): Response {
  return json(status, { error: code }, { ...headers, "X-Herdr-Guest-Error": code });
}

/** Close codes for a refused guest upgrade: 4000 plus the HTTP status it replaces. */
export const GUEST_REFUSAL_CLOSE = { rate_limited: 4429, host_offline: 4503, host_busy: 4504 } as const;

/**
 * Refuses a guest WebSocket upgrade by accepting it and closing at once with a
 * GUEST_REFUSAL_CLOSE code and the refusal as its reason. A browser can't read the status
 * of a failed upgrade, but it does see the close code. The socket is never attached to a
 * host, so it opens no session.
 */
export function refuseGuest(outcome: keyof typeof GUEST_REFUSAL_CLOSE): Response {
  const code = GUEST_REFUSAL_CLOSE[outcome];
  log({ endpoint: "/v1/guest", outcome, code });
  const [client, server] = Object.values(new WebSocketPair());
  server.accept();
  server.close(code, outcome);
  return new Response(null, { status: 101, webSocket: client });
}

/** The request body, or null once it passes `max` bytes (declared or streamed). */
export async function readCapped(request: Request, max: number): Promise<ArrayBuffer | null> {
  if (Number(request.headers.get("Content-Length") ?? 0) > max) return null;
  if (request.body === null) return new ArrayBuffer(0);
  const body = new Uint8Array(max);
  let length = 0;
  const reader = request.body.getReader();
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return body.slice(0, length).buffer;
    if (length + value.byteLength > max) {
      await reader.cancel();
      return null;
    }
    body.set(value, length);
    length += value.byteLength;
  }
}
