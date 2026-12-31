// Shared HTTP plumbing. Every log line is {endpoint, outcome, code?}: never a URL, header,
// token, code, request id, account id or IP.

export type Endpoint = "/.well-known" | "/oauth/register" | "/oauth/authorize" | "/oauth/status" | "/oauth/continue" | "/oauth/token" | "/oauth/revoke" | "/v1/mcp" | "/mcp" | "/i" | "relay" | "worker";

export function log(endpoint: Endpoint, outcome: string, code?: number): void {
  console.log(JSON.stringify(code === undefined ? { endpoint, outcome } : { endpoint, outcome, code }));
}

/** Responses here may carry tokens or describe a pending authorization: never cached. */
export const NO_STORE: Record<string, string> = { "Cache-Control": "no-store", Pragma: "no-cache", "Referrer-Policy": "no-referrer" };

export function json(status: number, body: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", ...NO_STORE, ...headers } });
}

export const clientIp = (request: Request): string => request.headers.get("CF-Connecting-IP") ?? "unknown";

/** True when the caller is under `limiter`'s limit for `key` (the caller's IP unless the
 *  endpoint has a better key); checked before any Durable Object or service call. */
export async function underLimit(limiter: RateLimit, key: Request | string): Promise<boolean> {
  const { success } = await limiter.limit({ key: typeof key === "string" ? key : clientIp(key) });
  return success;
}

// Controls, C1 controls, line and paragraph separators, and bidi overrides and isolates.
const UNSAFE_TEXT = /[\u0000-\u001f\u007f-\u009f\u2028\u2029\u202a-\u202e\u2066-\u2069]/g;

/** Text a client or the app chose, as the gateway shows or stores it: unsafe characters
 *  removed and trimmed. Null when it is not a string. Callers cap the length. */
export function cleanText(value: unknown): string | null {
  return typeof value === "string" ? value.replace(UNSAFE_TEXT, "").trim() : null;
}

export class BodyError extends Error {}

/** Reads at most `max` bytes of a stream; cancels it and throws BodyError past that. */
export async function readCapped(body: ReadableStream<Uint8Array> | null, max: number): Promise<Uint8Array<ArrayBuffer>> {
  if (body === null) return new Uint8Array(0);
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    length += value.length;
    if (length > max) {
      await reader.cancel();
      throw new BodyError("body too large");
    }
    chunks.push(value);
  }
  const out = new Uint8Array(length);
  let at = 0;
  for (const chunk of chunks) {
    out.set(chunk, at);
    at += chunk.length;
  }
  return out;
}

/** Reads at most `max` bytes of the body as text; throws BodyError past that. */
export async function readText(request: Request, max: number): Promise<string> {
  const declared = Number(request.headers.get("Content-Length") ?? "0");
  if (declared > max) throw new BodyError("body too large");
  const bytes = await readCapped(request.body, max);
  try {
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes);
  } catch {
    throw new BodyError("body is not UTF-8");
  }
}

/** A JSON object body of at most `max` bytes; throws BodyError otherwise. */
export async function readJsonObject(request: Request, max: number): Promise<Record<string, unknown>> {
  let parsed: unknown;
  try {
    parsed = JSON.parse(await readText(request, max));
  } catch (error) {
    if (error instanceof BodyError) throw error;
    throw new BodyError("body is not JSON");
  }
  if (!isRecord(parsed)) throw new BodyError("body is not an object");
  return parsed;
}

export function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function bearer(request: Request): string | null {
  const header = request.headers.get("Authorization");
  const match = header === null ? null : /^Bearer ([\x21-\x7e]+)$/i.exec(header.trim());
  return match?.[1] ?? null;
}
