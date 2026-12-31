// OAuth 2.1 for MCP (authorization spec 2025-06-18 / 2025-11-25): metadata, registration,
// the authorize page, the code and refresh grants, and revocation. Authorization happens in
// HerdrUp: the browser only waits on the page while the owner picks the agents in the app.

import { accountStub } from "./accounts";
import { b64url, constantTimeEqual, ID_PATTERN, randomBytes, randomId, sha256b64 } from "./bytes";
import { ClientError, redirectHost, redirectMatches, register, resolveClient, type Client } from "./clients";
import { ACCESS_TTL_MS, CODE_TTL_MS, ISSUER, REFRESH_TTL_MS, REQUEST_TTL_MS, RESOURCE, type Env } from "./env";
import { BodyError, clientIp, json, log, readJsonObject, readText, underLimit, type Endpoint } from "./http";
import { approvalPage, errorPage, notYetPage, ownerPage } from "./pages";
import { connectionInput, type Redeemed } from "./requests";
import { Keyring } from "./seal";
import type { AccessToken, CodeToken, RefreshToken, TokenMachine } from "./tokens";

const HUMAN_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const CODE_CHALLENGE = /^[A-Za-z0-9_-]{43}$/;
const CODE_VERIFIER = /^[A-Za-z0-9._~-]{43,128}$/;
const MAX_STATE = 1024;
const MAX_FORM_BYTES = 32 * 1024;

export function protectedResourceMetadata(): Response {
  return json(200, { resource: RESOURCE, authorization_servers: [ISSUER], bearer_methods_supported: ["header"], resource_name: "HerdrUp" }, { "Cache-Control": "public, max-age=3600" });
}

export function authorizationServerMetadata(): Response {
  return json(
    200,
    {
      issuer: ISSUER,
      authorization_endpoint: `${ISSUER}/oauth/authorize`,
      token_endpoint: `${ISSUER}/oauth/token`,
      registration_endpoint: `${ISSUER}/oauth/register`,
      revocation_endpoint: `${ISSUER}/oauth/revoke`,
      response_types_supported: ["code"],
      response_modes_supported: ["query"],
      grant_types_supported: ["authorization_code", "refresh_token"],
      code_challenge_methods_supported: ["S256"],
      token_endpoint_auth_methods_supported: ["none"],
      revocation_endpoint_auth_methods_supported: ["none"],
      authorization_response_iss_parameter_supported: true,
      client_id_metadata_document_supported: true,
    },
    { "Cache-Control": "public, max-age=3600" },
  );
}

/** RFC 6749 §5.2 error. */
const oauthError = (status: number, error: string, description?: string): Response =>
  json(status, description === undefined ? { error } : { error, error_description: description });

/** A rate-limited token, revocation or registration call (RFC 6749 §5.2 shape). MCP clients
 *  treat temporarily_unavailable as transient: they keep their tokens and retry. */
const limited = (): Response =>
  json(429, { error: "temporarily_unavailable", error_description: "too many requests; retry in a minute" }, { "Retry-After": "60" });

/** The resource parameter names this server's MCP endpoint (RFC 8707); a trailing slash is
 *  tolerated because clients derive it from the URL they were given. */
const isOurResource = (resource: string): boolean => resource === RESOURCE || resource === `${RESOURCE}/`;

const cookieName = (rid: string): string => `__Host-mcp_${rid}`;

function cookieSecret(request: Request, rid: string): string | null {
  const header = request.headers.get("Cookie");
  if (header === null) return null;
  const name = cookieName(rid);
  for (const part of header.split(";")) {
    const [key, ...rest] = part.trim().split("=");
    if (key === name) return rest.join("=");
  }
  return null;
}

function humanCode(): string {
  const bytes = randomBytes(8);
  let code = "";
  for (const byte of bytes) code += HUMAN_CODE_ALPHABET[byte % HUMAN_CODE_ALPHABET.length];
  return code;
}

function keyring(env: Env, endpoint: Endpoint): Keyring | Response {
  try {
    return Keyring.fromEnv(env);
  } catch {
    log(endpoint, "config_error");
    return json(500, { error: "server_error" });
  }
}

export async function handleRegister(request: Request, env: Env): Promise<Response> {
  if (request.method !== "POST") return json(405, { error: "method_not_allowed" }, { Allow: "POST" });
  if (!(await underLimit(env.REGISTER_LIMIT, request))) return limited();
  let body: Record<string, unknown>;
  try {
    body = await readJsonObject(request, MAX_FORM_BYTES);
  } catch {
    return oauthError(400, "invalid_client_metadata", "the body must be a JSON object");
  }
  try {
    const registered = register(body, Date.now());
    log("/oauth/register", "registered");
    return json(201, registered);
  } catch (error) {
    if (!(error instanceof ClientError)) throw error;
    log("/oauth/register", "refused");
    const code = /redirect/i.test(error.message) ? "invalid_redirect_uri" : "invalid_client_metadata";
    return oauthError(400, code, error.message);
  }
}

/** A redirect to the client with an OAuth error, once its redirect URI is validated. */
function redirectError(redirectUri: string, error: string, state: string | null): Response {
  const url = new URL(redirectUri);
  url.searchParams.set("error", error);
  if (state !== null) url.searchParams.set("state", state);
  url.searchParams.set("iss", ISSUER);
  return new Response(null, { status: 302, headers: { Location: url.href, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" } });
}

export async function handleAuthorize(request: Request, env: Env): Promise<Response> {
  if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
  if (!(await underLimit(env.OAUTH_LIMIT, request))) return errorPage(429, "Too many attempts. Wait a minute and try again.");
  const keys = keyring(env, "/oauth/authorize");
  if (keys instanceof Response) return keys;
  const params = new URL(request.url).searchParams;
  const clientId = params.get("client_id");
  const redirectUri = params.get("redirect_uri");
  // Until the redirect URI is checked against the client's own, nothing redirects.
  if (clientId === null) return errorPage(400, "The request has no client_id.");
  let client: Client;
  try {
    client = await resolveClient(clientId);
  } catch (error) {
    if (!(error instanceof ClientError)) throw error;
    log("/oauth/authorize", "bad_client");
    return errorPage(400, "The app connecting is not registered here, or its registration could not be read.");
  }
  if (redirectUri === null || !redirectMatches(client.redirect_uris, redirectUri)) {
    log("/oauth/authorize", "bad_redirect");
    return errorPage(400, "The app asked to return to an address it did not register.");
  }
  const state = params.get("state");
  if (state !== null && state.length > MAX_STATE) return redirectError(redirectUri, "invalid_request", null);
  if (params.get("response_type") !== "code") return redirectError(redirectUri, "unsupported_response_type", state);
  const challenge = params.get("code_challenge");
  if (challenge === null || !CODE_CHALLENGE.test(challenge) || params.get("code_challenge_method") !== "S256") {
    return redirectError(redirectUri, "invalid_request", state);
  }
  const resource = params.get("resource");
  if (resource !== null && !isOurResource(resource)) return redirectError(redirectUri, "invalid_target", state);

  const now = Date.now();
  const rid = randomId();
  const secret = randomId(32);
  const code = humanCode();
  await env.REQUESTS.get(env.REQUESTS.idFromName(rid)).init({
    rid,
    kid: keys.current,
    client_id: client.client_id,
    client_name: client.name,
    redirect_uri: redirectUri,
    code_challenge: challenge,
    state,
    resource: RESOURCE,
    cookie_hash: await sha256b64(secret),
    human_code: code,
    created_ms: now,
    expires_ms: now + REQUEST_TTL_MS,
  });
  log("/oauth/authorize", "pending");
  const page = approvalPage({ rid, clientName: client.name, redirectHost: redirectHost(redirectUri), humanCode: code });
  page.headers.append("Set-Cookie", `${cookieName(rid)}=${secret}; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=${REQUEST_TTL_MS / 1000}`);
  return page;
}

export async function handleOwnerPage(request: Request, env: Env, rid: string): Promise<Response> {
  if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
  if (!(await underLimit(env.OAUTH_LIMIT, request))) return errorPage(429, "Too many attempts. Wait a minute and try again.");
  if (!ID_PATTERN.test(rid)) return errorPage(404, "This link is not complete. Ask for it again.");
  return ownerPage(rid);
}

export async function handleAuthorizeStatus(request: Request, env: Env, rid: string): Promise<Response> {
  if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
  if (!(await underLimit(env.STATUS_LIMIT, request))) return json(429, { error: "rate_limited" });
  const secret = cookieSecret(request, rid);
  if (!ID_PATTERN.test(rid) || secret === null) return json(200, { status: "forbidden" });
  const status = await env.REQUESTS.get(env.REQUESTS.idFromName(rid)).status(await sha256b64(secret), Date.now());
  return json(200, { status });
}

export async function handleAuthorizeContinue(request: Request, env: Env, rid: string): Promise<Response> {
  if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
  if (!(await underLimit(env.OAUTH_LIMIT, request))) return errorPage(429, "Too many attempts. Wait a minute and try again.");
  const keys = keyring(env, "/oauth/continue");
  if (keys instanceof Response) return keys;
  const secret = cookieSecret(request, rid);
  if (!ID_PATTERN.test(rid) || secret === null) return errorPage(403, "This browser did not start the connection, or it expired.");
  const now = Date.now();
  const jti = randomId();
  const codeExp = now + CODE_TTL_MS;
  const outcome = await env.REQUESTS.get(env.REQUESTS.idFromName(rid)).issueCode(await sha256b64(secret), jti, codeExp, now);
  const clearCookie = `${cookieName(rid)}=; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=0`;
  switch (outcome.outcome) {
    case "expired":
      log("/oauth/continue", "expired");
      return errorPage(410, "This connection request expired.");
    case "forbidden":
      log("/oauth/continue", "forbidden");
      return errorPage(403, "This browser did not start the connection, or it expired.");
    case "pending":
      return notYetPage(rid);
    case "denied": {
      log("/oauth/continue", "denied");
      const response = redirectError(outcome.redirect_uri, "access_denied", outcome.state);
      response.headers.append("Set-Cookie", clearCookie);
      return response;
    }
    case "issued": {
      const code: CodeToken = { rid, jti, exp: codeExp };
      const url = new URL(outcome.redirect_uri);
      url.searchParams.set("code", await keys.seal("code", code));
      if (outcome.state !== null) url.searchParams.set("state", outcome.state);
      url.searchParams.set("iss", ISSUER);
      log("/oauth/continue", "issued");
      return new Response(null, { status: 302, headers: { Location: url.href, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer", "Set-Cookie": clearCookie } });
    }
  }
}

async function readForm(request: Request): Promise<URLSearchParams | null> {
  const type = request.headers.get("Content-Type") ?? "";
  if (!type.toLowerCase().startsWith("application/x-www-form-urlencoded")) return null;
  try {
    return new URLSearchParams(await readText(request, MAX_FORM_BYTES));
  } catch (error) {
    if (error instanceof BodyError) return null;
    throw error;
  }
}

async function tokenResponse(keys: Keyring, base: Omit<AccessToken, "exp">, gen: number, clientHash: string, now: number): Promise<Response> {
  const access: AccessToken = { ...base, exp: now + ACCESS_TTL_MS };
  const refresh: RefreshToken = { ...base, exp: now + REFRESH_TTL_MS, gen, ch: clientHash };
  return json(200, {
    access_token: await keys.seal("at", access),
    token_type: "Bearer",
    expires_in: ACCESS_TTL_MS / 1000,
    refresh_token: await keys.seal("rt", refresh),
  });
}

/** Verifies everything the code grant must match; the code is already consumed. */
async function checkRedeemed(redeemed: Redeemed, form: URLSearchParams): Promise<string | null> {
  if (form.get("client_id") !== redeemed.client_id) return "client_id does not match the authorization";
  if (form.get("redirect_uri") !== redeemed.redirect_uri) return "redirect_uri does not match the authorization";
  const resource = form.get("resource");
  if (resource !== null && !isOurResource(resource)) return "resource does not match the authorization";
  const verifier = form.get("code_verifier");
  if (verifier === null || !CODE_VERIFIER.test(verifier)) return "code_verifier is missing or malformed";
  if (!constantTimeEqual(await sha256b64(verifier), redeemed.code_challenge)) return "code_verifier does not match the code_challenge";
  return null;
}

/** The token's rate-limit key: the connection or request it names, so every user behind one AI
 *  app's shared address has a budget of their own. A token that doesn't open spends the
 *  caller's per-IP OAUTH_LIMIT instead. */
async function tokenUnderLimit(env: Env, request: Request, key: string | null): Promise<boolean> {
  return key === null ? underLimit(env.OAUTH_LIMIT, clientIp(request)) : underLimit(env.TOKEN_LIMIT, key);
}

async function codeGrant(env: Env, keys: Keyring, code: CodeToken | null, form: URLSearchParams, now: number): Promise<Response> {
  if (code === null || code.exp <= now || !ID_PATTERN.test(code.rid)) {
    log("/oauth/token", "bad_code");
    return oauthError(400, "invalid_grant", "the code is invalid or expired");
  }
  const redeemed = await env.REQUESTS.get(env.REQUESTS.idFromName(code.rid)).redeem(code.jti, now);
  if (redeemed === null) {
    log("/oauth/token", "code_used");
    return oauthError(400, "invalid_grant", "the code is invalid, expired or already used");
  }
  // The request is gone now, so from here every refusal records the approval as an ended
  // connection: the app created herdr grants for it.
  const input = await connectionInput(redeemed);
  const account = accountStub(env, redeemed.account);
  const mismatch = await checkRedeemed(redeemed, form);
  if (mismatch !== null) {
    log("/oauth/token", "code_mismatch");
    await account.recordEnded(redeemed.rid, input, "redemption_failed", now);
    return oauthError(400, "invalid_grant", mismatch);
  }
  const secret = await keys.noiseSecret(redeemed.kid, redeemed.rid);
  if (secret === null) {
    log("/oauth/token", "kid_retired");
    await account.recordEnded(redeemed.rid, input, "redemption_failed", now);
    return oauthError(400, "invalid_grant", "the authorization expired");
  }
  const created = await account.create(redeemed.rid, input, now);
  if (created === null) {
    log("/oauth/token", "too_many_connections");
    return oauthError(400, "invalid_grant", "this HerdrUp account has too many AI app connections; remove one in HerdrUp");
  }
  const machines: TokenMachine[] = redeemed.machines.map(({ host_id, node_pub, relay_url, grant_id, machine_label }) => ({ host_id, node_pub, relay_url, grant_id, machine_label }));
  log("/oauth/token", "issued");
  return tokenResponse(keys, { cid: created.cid, acct: redeemed.account, priv: b64url(secret), machines }, created.gen, input.client_hash, now);
}

async function refreshGrant(env: Env, keys: Keyring, refresh: RefreshToken | null, form: URLSearchParams, now: number): Promise<Response> {
  if (refresh === null || refresh.exp <= now) {
    log("/oauth/token", "bad_refresh");
    return oauthError(400, "invalid_grant", "the refresh token is invalid or expired");
  }
  const resource = form.get("resource");
  if (resource !== null && !isOurResource(resource)) return oauthError(400, "invalid_target");
  // A public client authenticates nothing but its id (RFC 6749 §6), so the refresh token is
  // bound to the id it was issued to and the id is required.
  const clientId = form.get("client_id");
  if (clientId === null) return oauthError(400, "invalid_request", "client_id is required");
  const clientHash = await sha256b64(clientId);
  if (!constantTimeEqual(clientHash, refresh.ch)) {
    log("/oauth/token", "refresh_wrong_client");
    return oauthError(400, "invalid_grant", "the refresh token was issued to another client");
  }
  const gen = await accountStub(env, refresh.acct).rotate(refresh.cid, refresh.gen, clientHash, now);
  if (gen === null) {
    log("/oauth/token", "refresh_refused");
    return oauthError(400, "invalid_grant", "the connection was revoked or the refresh token was already used");
  }
  log("/oauth/token", "refreshed");
  return tokenResponse(keys, { cid: refresh.cid, acct: refresh.acct, priv: refresh.priv, machines: refresh.machines }, gen, clientHash, now);
}

export async function handleToken(request: Request, env: Env): Promise<Response> {
  if (request.method !== "POST") return json(405, { error: "method_not_allowed" }, { Allow: "POST" });
  const keys = keyring(env, "/oauth/token");
  if (keys instanceof Response) return keys;
  const form = await readForm(request);
  if (form === null) {
    if (!(await underLimit(env.OAUTH_LIMIT, request))) return limited();
    return oauthError(400, "invalid_request", "the body must be application/x-www-form-urlencoded");
  }
  const now = Date.now();
  switch (form.get("grant_type")) {
    case "authorization_code": {
      const text = form.get("code");
      const code = text === null ? null : await keys.unseal<CodeToken>("code", text);
      if (!(await tokenUnderLimit(env, request, code === null ? null : `rid:${code.rid}`))) return limited();
      return codeGrant(env, keys, code, form, now);
    }
    case "refresh_token": {
      const text = form.get("refresh_token");
      const refresh = text === null ? null : await keys.unseal<RefreshToken>("rt", text);
      if (!(await tokenUnderLimit(env, request, refresh === null ? null : `cid:${refresh.cid}`))) return limited();
      return refreshGrant(env, keys, refresh, form, now);
    }
    default:
      if (!(await underLimit(env.OAUTH_LIMIT, request))) return limited();
      return oauthError(400, "unsupported_grant_type");
  }
}

/** RFC 7009: revokes the connection a valid access or refresh token belongs to. Always 200, so
 *  the answer says nothing about the token. */
export async function handleRevoke(request: Request, env: Env): Promise<Response> {
  if (request.method !== "POST") return json(405, { error: "method_not_allowed" }, { Allow: "POST" });
  const keys = keyring(env, "/oauth/revoke");
  if (keys instanceof Response) return keys;
  const form = await readForm(request);
  const token = form?.get("token") ?? null;
  let payload: AccessToken | null = null;
  if (token !== null) {
    const hint = form?.get("token_type_hint");
    const order: ("at" | "rt")[] = hint === "access_token" ? ["at", "rt"] : ["rt", "at"];
    for (const typ of order) {
      payload = await keys.unseal<AccessToken>(typ, token);
      if (payload !== null) break;
    }
  }
  if (!(await tokenUnderLimit(env, request, payload === null ? null : `cid:${payload.cid}`))) return limited();
  if (form === null) return oauthError(400, "invalid_request", "the body must be application/x-www-form-urlencoded");
  if (payload !== null) {
    await accountStub(env, payload.acct).end(payload.cid, "revoked_by_client", Date.now());
    log("/oauth/revoke", "revoked");
  }
  return new Response(null, { status: 200, headers: { "Cache-Control": "no-store" } });
}
