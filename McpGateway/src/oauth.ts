// OAuth 2.1 for MCP (authorization spec 2025-06-18 / 2025-11-25): metadata, registration,
// the authorize page, the code and refresh grants, and revocation. Authorization happens in
// HerdrUp: the browser only waits on the page while the owner picks the agents in the app.

import { accountStub } from "./accounts";
import { b64url, constantTimeEqual, ID_PATTERN, randomBytes, randomId, sha256b64 } from "./bytes";
import { ClientError, redirectHost, redirectMatches, register, resolveClient, type Client } from "./clients";
import { ACCESS_TTL_MS, CODE_TTL_MS, ISSUER, REFRESH_TTL_MS, REQUEST_TTL_MS, RESOURCE, type Env } from "./env";
import { BodyError, clientIp, json, log, readJsonObject, readText, underLimit, type Endpoint } from "./http";
import { INVITE_SECRET, inviteCookieName, inviteIdOf, inviteStub, inviteUrls, isInviteResource, type InviteProof, type InviteUrls } from "./invites";
import {
  approvalPage,
  errorPage,
  INVITE_GONE_MESSAGE,
  INVITE_RESTART_MESSAGE,
  inviteAuthorizePage,
  inviteGonePage,
  inviteLinkPage,
  notYetPage,
  ownerPage,
} from "./pages";
import { connectionInput, type ApprovedMachine, type Redeemed } from "./requests";
import { Keyring } from "./seal";
import type { AccessToken, CodeToken, InviteCodeToken, RefreshToken, TokenMachine } from "./tokens";

const HUMAN_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const CODE_CHALLENGE = /^[A-Za-z0-9_-]{43}$/;
const CODE_VERIFIER = /^[A-Za-z0-9._~-]{43,128}$/;
const MAX_STATE = 1024;
const MAX_FORM_BYTES = 32 * 1024;

/** The documents of /mcp, or of an invite: its URL is its own resource and it is its own issuer,
 *  so a client that sends no resource still authorizes in the invite. An invite's documents name
 *  its secret, so no cache keeps them. */
export function protectedResourceMetadata(invite?: InviteUrls): Response {
  const cache: Record<string, string> = invite === undefined ? { "Cache-Control": "public, max-age=3600" } : {};
  return json(200, { resource: invite?.resource ?? RESOURCE, authorization_servers: [invite?.issuer ?? ISSUER], bearer_methods_supported: ["header"], resource_name: "HerdrUp" }, cache);
}

/** Registration, token and revocation are shared; only the issuer and the authorize page are the
 *  invite's own. */
export function authorizationServerMetadata(invite?: InviteUrls): Response {
  const issuer = invite?.issuer ?? ISSUER;
  return json(
    200,
    {
      issuer,
      authorization_endpoint: `${issuer}/oauth/authorize`,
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
    invite === undefined ? { "Cache-Control": "public, max-age=3600" } : {},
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

const cookieSecret = (request: Request, rid: string): string | null => cookieValue(request, cookieName(rid));

function cookieValue(request: Request, name: string): string | null {
  const header = request.headers.get("Cookie");
  if (header === null) return null;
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

/** A redirect to the client with an OAuth error, once its redirect URI is validated. `iss` is
 *  the issuer the client authorizes with: this server's, or an invite's. */
function redirectError(redirectUri: string, error: string, state: string | null, iss = ISSUER): Response {
  const url = new URL(redirectUri);
  url.searchParams.set("error", error);
  if (state !== null) url.searchParams.set("state", state);
  url.searchParams.set("iss", iss);
  return new Response(null, { status: 302, headers: { Location: url.href, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" } });
}

interface AuthorizationRequest {
  client: Client;
  redirectUri: string;
  state: string | null;
  challenge: string;
}

/** Checks an authorization request's parameters, rendering errors until the redirect URI is
 *  validated and redirecting them (with `iss`) after. `resourceOk` judges the resource
 *  parameter when there is one. */
async function readAuthorization(request: Request, iss: string, resourceOk: (resource: string) => boolean | Promise<boolean>): Promise<AuthorizationRequest | Response> {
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
  if (state !== null && state.length > MAX_STATE) return redirectError(redirectUri, "invalid_request", null, iss);
  if (params.get("response_type") !== "code") return redirectError(redirectUri, "unsupported_response_type", state, iss);
  const challenge = params.get("code_challenge");
  if (challenge === null || !CODE_CHALLENGE.test(challenge) || params.get("code_challenge_method") !== "S256") {
    return redirectError(redirectUri, "invalid_request", state, iss);
  }
  const resource = params.get("resource");
  if (resource !== null && !(await resourceOk(resource))) return redirectError(redirectUri, "invalid_target", state, iss);
  return { client, redirectUri, state, challenge };
}

export async function handleAuthorize(request: Request, env: Env): Promise<Response> {
  if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
  if (!(await underLimit(env.OAUTH_LIMIT, request))) return errorPage(429, "Too many attempts. Wait a minute and try again.");
  const keys = keyring(env, "/oauth/authorize");
  if (keys instanceof Response) return keys;
  const authorization = await readAuthorization(request, ISSUER, isOurResource);
  if (authorization instanceof Response) return authorization;
  const { client, redirectUri, state, challenge } = authorization;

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

/** The link a person opens in a browser: /i/S, or /i/S/CODE when it also carries a guest chat
 *  invitation. It only reads the invite, so opening it never uses it up. */
export async function handleInviteLink(request: Request, env: Env, secret: string, chatCode: string | null): Promise<Response> {
  if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
  if (!(await underLimit(env.OAUTH_LIMIT, request))) return errorPage(429, "Too many attempts. Wait a minute and try again.");
  const view = INVITE_SECRET.test(secret) ? await inviteView(env, await inviteIdOf(secret)) : null;
  if (view === null) {
    log("/i", "gone");
    return chatCode === null ? inviteGonePage() : inviteLinkPage({ address: null, label: "", from: null, agentCount: 0, chatCode });
  }
  return inviteLinkPage({ address: inviteUrls(secret).resource, label: view.label, from: view.from, agentCount: view.agent_count, chatCode });
}

async function inviteView(env: Env, inviteId: string): Promise<{ label: string; from: string | null; agent_count: number } | null> {
  const account = await inviteStub(env, inviteId).account();
  return account === null ? null : accountStub(env, account).viewInvite(inviteId, Date.now());
}

/** An invite's authorize page: the same checks as /oauth/authorize, then one Connect button. A
 *  link that cannot connect (used, expired, withdrawn, unknown, or another browser holds its
 *  live code) gets the one answer for all of them. */
export async function handleInviteAuthorize(request: Request, env: Env, secret: string): Promise<Response> {
  if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
  if (!(await underLimit(env.OAUTH_LIMIT, request))) return errorPage(429, "Too many attempts. Wait a minute and try again.");
  if (!INVITE_SECRET.test(secret)) return inviteGonePage();
  const inviteId = await inviteIdOf(secret);
  const urls = inviteUrls(secret);
  const authorization = await readAuthorization(request, urls.issuer, (resource) => isInviteResource(resource, inviteId));
  if (authorization instanceof Response) return authorization;
  const account = await inviteStub(env, inviteId).account();
  if (account === null) {
    log("/i", "gone");
    return inviteGonePage();
  }
  // One cookie per invite, kept across attempts: the same browser starting again is recognised.
  const existing = cookieValue(request, inviteCookieName(inviteId));
  const browser = existing !== null && INVITE_SECRET.test(existing) ? existing : randomId(32);
  const now = Date.now();
  const aid = randomId();
  const view = await accountStub(env, account).openInvite(
    inviteId,
    {
      aid,
      cookie_hash: await sha256b64(browser),
      client_id: authorization.client.client_id,
      client_name: authorization.client.name,
      redirect_uri: authorization.redirectUri,
      code_challenge: authorization.challenge,
      state: authorization.state,
      expires_ms: now + REQUEST_TTL_MS,
    },
    now,
  );
  if (view === null) {
    log("/i", "gone");
    return inviteGonePage();
  }
  log("/i", "pending");
  const page = inviteAuthorizePage({
    clientName: authorization.client.name,
    redirectHost: redirectHost(authorization.redirectUri),
    label: view.label,
    from: view.from,
    connectPath: `/i/${secret}/oauth/authorize/${aid}/connect`,
  });
  page.headers.append("Set-Cookie", `${inviteCookieName(inviteId)}=${browser}; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=${REQUEST_TTL_MS / 1000}`);
  return page;
}

/** The Connect button. A same-origin POST carrying the invite's __Host- cookie (SameSite=Lax:
 *  no other site's page sends it on a POST), which claims the invite's one live code. */
export async function handleInviteConnect(request: Request, env: Env, secret: string, aid: string): Promise<Response> {
  if (request.method !== "POST") return json(405, { error: "method_not_allowed" }, { Allow: "POST" });
  if (!(await underLimit(env.OAUTH_LIMIT, request))) return json(429, { error: "rate_limited", message: "Too many attempts. Wait a minute and try again." });
  const forbidden = json(403, { error: "forbidden", message: INVITE_RESTART_MESSAGE });
  if (request.headers.get("Origin") !== ISSUER) return forbidden;
  const keys = keyring(env, "/i");
  if (keys instanceof Response) return keys;
  const gone = json(410, { error: "gone", message: INVITE_GONE_MESSAGE });
  if (!INVITE_SECRET.test(secret)) return gone;
  const inviteId = await inviteIdOf(secret);
  const browser = cookieValue(request, inviteCookieName(inviteId));
  if (browser === null || !ID_PATTERN.test(aid)) return forbidden;
  const account = await inviteStub(env, inviteId).account();
  if (account === null) {
    log("/i", "gone");
    return gone;
  }
  const now = Date.now();
  const jti = randomId();
  const codeExp = now + CODE_TTL_MS;
  const claimed = await accountStub(env, account).claimInvite(inviteId, aid, await sha256b64(browser), jti, codeExp, now);
  switch (claimed.outcome) {
    case "gone":
      log("/i", "gone");
      return gone;
    case "forbidden":
      log("/i", "forbidden");
      return forbidden;
    case "issued": {
      const code: InviteCodeToken = { inv: inviteId, acct: account, aid, jti, exp: codeExp };
      const url = new URL(claimed.redirect_uri);
      url.searchParams.set("code", await keys.seal("icode", code));
      if (claimed.state !== null) url.searchParams.set("state", claimed.state);
      url.searchParams.set("iss", inviteUrls(secret).issuer);
      log("/i", "issued");
      return json(200, { redirect: url.href });
    }
  }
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
  log("/oauth/token", "issued");
  return tokenResponse(keys, { cid: created.cid, acct: redeemed.account, priv: b64url(secret), machines: tokenMachines(redeemed.machines) }, created.gen, input.client_hash, now);
}

/** An invite's code: the account redeems it in one step, so of two token calls (or two codes)
 *  at most one uses the invite up. The connection is then an ordinary one, named by the invite
 *  id, with the Noise key the app granted as the invite's device_pub. */
async function inviteCodeGrant(env: Env, keys: Keyring, code: InviteCodeToken, form: URLSearchParams, now: number): Promise<Response> {
  if (code.exp <= now || !ID_PATTERN.test(code.inv) || !ID_PATTERN.test(code.aid)) {
    log("/oauth/token", "bad_code");
    return oauthError(400, "invalid_grant", "the code is invalid or expired");
  }
  const resource = form.get("resource");
  const verifier = form.get("code_verifier");
  const proof: InviteProof = {
    client_id: form.get("client_id"),
    redirect_uri: form.get("redirect_uri"),
    verifier_hash: verifier !== null && CODE_VERIFIER.test(verifier) ? await sha256b64(verifier) : null,
    resource_ok: resource === null || (await isInviteResource(resource, code.inv)),
  };
  const account = accountStub(env, code.acct);
  const redeemed = await account.redeemInvite(code.inv, code.aid, code.jti, proof, now);
  switch (redeemed.outcome) {
    case "invalid":
      log("/oauth/token", "code_used");
      return oauthError(400, "invalid_grant", "the code is invalid, expired or already used");
    case "mismatch":
      log("/oauth/token", "code_mismatch");
      return oauthError(400, "invalid_grant", redeemed.reason);
    case "ok":
      break;
  }
  const input = await connectionInput(redeemed);
  const secret = await keys.noiseSecret(redeemed.kid, code.inv);
  if (secret === null) {
    log("/oauth/token", "kid_retired");
    await account.recordEnded(code.inv, input, "redemption_failed", now);
    return oauthError(400, "invalid_grant", "the authorization expired");
  }
  const created = await account.create(code.inv, input, now);
  if (created === null) {
    log("/oauth/token", "too_many_connections");
    return oauthError(400, "invalid_grant", "this HerdrUp account has too many AI app connections; remove one in HerdrUp");
  }
  log("/oauth/token", "issued");
  return tokenResponse(keys, { cid: created.cid, acct: code.acct, priv: b64url(secret), machines: tokenMachines(redeemed.machines) }, created.gen, input.client_hash, now);
}

const tokenMachines = (machines: ApprovedMachine[]): TokenMachine[] =>
  machines.map(({ host_id, node_pub, relay_url, grant_id, machine_label }) => ({ host_id, node_pub, relay_url, grant_id, machine_label }));

async function refreshGrant(env: Env, keys: Keyring, refresh: RefreshToken | null, form: URLSearchParams, now: number): Promise<Response> {
  if (refresh === null || refresh.exp <= now) {
    log("/oauth/token", "bad_refresh");
    return oauthError(400, "invalid_grant", "the refresh token is invalid or expired");
  }
  // A connection made through an invite (its id is the invite's) also names the invite's URL.
  const resource = form.get("resource");
  if (resource !== null && !isOurResource(resource) && !(await isInviteResource(resource, refresh.cid))) return oauthError(400, "invalid_target");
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
      const invite = text === null || code !== null ? null : await keys.unseal<InviteCodeToken>("icode", text);
      const key = code !== null ? `rid:${code.rid}` : invite !== null ? `inv:${invite.inv}` : null;
      if (!(await tokenUnderLimit(env, request, key))) return limited();
      return invite !== null ? inviteCodeGrant(env, keys, invite, form, now) : codeGrant(env, keys, code, form, now);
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
