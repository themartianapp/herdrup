// OAuth clients: redirect URI rules, dynamic registration (RFC 7591) with a stateless sealed
// client id, and Client ID Metadata Documents (an https client id the gateway fetches).

import { isRecord } from "./http";
import type { Keyring } from "./seal";
import type { ClientToken } from "./tokens";

export interface Client {
  client_id: string;
  name: string;
  redirect_uris: string[];
}

export const MAX_REDIRECT_URIS = 10;
export const MAX_REDIRECT_URI_LENGTH = 2048;
const MAX_CLIENT_NAME = 100;
const MAX_CLIENT_ID_LENGTH = 8192;
const CIMD_MAX_BYTES = 5 * 1024;
const CIMD_TIMEOUT_MS = 5_000;
const LOOPBACK_HOSTS: Record<string, true> = { "127.0.0.1": true, "[::1]": true, localhost: true };
const isLoopback = (host: string): boolean => Object.hasOwn(LOOPBACK_HOSTS, host);
/** RFC 8252 §7.1: a private-use scheme is a reverse domain name, so it has a dot, which also
 *  rules out javascript:, data:, file: and every other single-word scheme. */
const PRIVATE_SCHEME = /^[a-z][a-z0-9+-]*(\.[a-z0-9+-]+)+:$/;

export class ClientError extends Error {}

function parse(uri: string): URL | null {
  if (uri.length === 0 || uri.length > MAX_REDIRECT_URI_LENGTH) return null;
  try {
    return new URL(uri);
  } catch {
    return null;
  }
}

/** A redirect URI a client may register: https; http on a loopback host (any port); or a
 *  native app's private-use scheme. Never a fragment or credentials. */
export function validRedirectUri(uri: string): boolean {
  const url = parse(uri);
  if (url === null || url.hash !== "" || uri.includes("#") || url.username !== "" || url.password !== "") return false;
  if (url.protocol === "https:") return url.hostname !== "";
  if (url.protocol === "http:") return isLoopback(url.hostname);
  return PRIVATE_SCHEME.test(url.protocol);
}

/** `requested` names one of `registered` exactly, except that a loopback http redirect may
 *  use any port (RFC 8252 §7.3): native clients bind an ephemeral port per authorization. */
export function redirectMatches(registered: readonly string[], requested: string): boolean {
  if (registered.includes(requested)) return true;
  const want = parse(requested);
  if (want === null || want.protocol !== "http:" || !isLoopback(want.hostname)) return false;
  return registered.some((candidate) => {
    const have = parse(candidate);
    if (have === null || have.protocol !== "http:") return false;
    return have.hostname === want.hostname && have.pathname === want.pathname && have.search === want.search;
  });
}

function cleanName(value: unknown, fallback: string): string {
  if (typeof value !== "string") return fallback;
  const name = value.replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029\u202a-\u202e\u2066-\u2069]/g, "").trim().slice(0, MAX_CLIENT_NAME);
  return name === "" ? fallback : name;
}

/** The host a redirect URI sends the browser to, as the approval page shows it. */
export function redirectHost(uri: string): string {
  const url = parse(uri);
  if (url === null) return "";
  return url.protocol === "http:" || url.protocol === "https:" ? url.host : url.protocol.slice(0, -1);
}

function checkMetadata(body: Record<string, unknown>): { name: string; redirect_uris: string[] } {
  const uris = body.redirect_uris;
  if (!Array.isArray(uris) || uris.length === 0 || uris.length > MAX_REDIRECT_URIS) throw new ClientError("redirect_uris must list 1 to 10 URIs");
  const redirect_uris: string[] = [];
  for (const uri of uris) {
    if (typeof uri !== "string" || !validRedirectUri(uri)) throw new ClientError("a redirect URI is not allowed");
    redirect_uris.push(uri);
  }
  const method = body.token_endpoint_auth_method;
  if (method !== undefined && method !== "none") throw new ClientError("only public clients (token_endpoint_auth_method none) are supported");
  const grants = body.grant_types;
  if (grants !== undefined && (!Array.isArray(grants) || grants.some((grant) => grant !== "authorization_code" && grant !== "refresh_token"))) {
    throw new ClientError("grant_types may list only authorization_code and refresh_token");
  }
  const responses = body.response_types;
  if (responses !== undefined && (!Array.isArray(responses) || responses.some((type) => type !== "code"))) throw new ClientError("response_types may list only code");
  return { name: cleanName(body.client_name, redirectHost(redirect_uris[0]!)), redirect_uris };
}

/** RFC 7591 registration. The client id is the sealed metadata, so nothing is stored. */
export async function register(keys: Keyring, body: Record<string, unknown>, now: number): Promise<Record<string, unknown>> {
  const { name, redirect_uris } = checkMetadata(body);
  const client: ClientToken = { name, redirect_uris, iat: Math.floor(now / 1000) };
  return {
    client_id: await keys.seal("client", client),
    client_id_issued_at: client.iat,
    client_name: name,
    redirect_uris,
    grant_types: ["authorization_code", "refresh_token"],
    response_types: ["code"],
    token_endpoint_auth_method: "none",
  };
}

/** A Client ID Metadata Document URL: https, a path, no fragment, credentials, IP literal or
 *  loopback host (the gateway must not be steered at internal addresses). */
export function cimdUrl(clientId: string): URL | null {
  if (!clientId.startsWith("https://") || clientId.length > MAX_REDIRECT_URI_LENGTH) return null;
  let url: URL;
  try {
    url = new URL(clientId);
  } catch {
    return null;
  }
  const host = url.hostname;
  if (url.hash !== "" || clientId.includes("#") || url.username !== "" || url.password !== "" || url.pathname === "/" || url.port !== "") return null;
  if (host === "localhost" || host.endsWith(".localhost") || host.startsWith("[") || /^[\d.]+$/.test(host) || !host.includes(".")) return null;
  return url;
}

async function readCapped(response: Response, max: number): Promise<string> {
  if (response.body === null) return "";
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    length += value.length;
    if (length > max) {
      await reader.cancel();
      throw new ClientError("client metadata document is too large");
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(length);
  let at = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, at);
    at += chunk.length;
  }
  return new TextDecoder().decode(bytes);
}

async function fetchMetadataDocument(url: URL): Promise<Client> {
  let response: Response;
  try {
    response = await fetch(url.href, { redirect: "manual", headers: { Accept: "application/json" }, signal: AbortSignal.timeout(CIMD_TIMEOUT_MS) });
  } catch {
    throw new ClientError("client metadata document could not be fetched");
  }
  if (response.status !== 200) {
    await response.body?.cancel();
    throw new ClientError("client metadata document could not be fetched");
  }
  let body: unknown;
  try {
    body = JSON.parse(await readCapped(response, CIMD_MAX_BYTES));
  } catch (error) {
    if (error instanceof ClientError) throw error;
    throw new ClientError("client metadata document is not JSON");
  }
  if (!isRecord(body)) throw new ClientError("client metadata document is not an object");
  if (body.client_id !== url.href) throw new ClientError("client metadata document names another client_id");
  const { name, redirect_uris } = checkMetadata(body);
  return { client_id: url.href, name, redirect_uris };
}

/** The client a client_id names: a sealed DCR id, or a metadata document URL. */
export async function resolveClient(keys: Keyring, clientId: string): Promise<Client> {
  if (clientId.length === 0 || clientId.length > MAX_CLIENT_ID_LENGTH) throw new ClientError("unknown client_id");
  if (clientId.startsWith("https://")) {
    const url = cimdUrl(clientId);
    if (url === null || url.href !== clientId) throw new ClientError("client_id is not an allowed metadata document URL");
    return fetchMetadataDocument(url);
  }
  const client = await keys.unseal<ClientToken>("client", clientId);
  if (client === null) throw new ClientError("unknown client_id");
  return { client_id: clientId, name: client.name, redirect_uris: client.redirect_uris };
}
