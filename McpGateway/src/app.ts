// The HerdrUp apps' API: show a pending request, approve or deny it with the machines the owner
// picked, and list, rename and remove the account's connections. Every call carries the app's
// account bearer, which AccountService verifies (GET /v1/account); the account it names is the
// one the connection belongs to. The app creates and revokes the herdr grants itself, so a
// connection that ends here stays listed (ended_ms) until the app has revoked them and deletes
// it. Approving needs the human code the authorize page shows, which the owner types in the app.

import { accountStub, type AddedMachine } from "./accounts";
import { b64url, fromB64url, ID_PATTERN, randomId } from "./bytes";
import { redirectHost } from "./clients";
import { APP_ORIGIN, MAX_MACHINES, RELAY_ORIGINS, type Env } from "./env";
import { BodyError, bearer, cleanText, clientIp, isRecord, json, log, readJsonObject, underLimit } from "./http";
import { DRAFT_TTL_MS, INVITE_TTL_MS, inviteIdOf, inviteStub, inviteUrls } from "./invites";
import type { ApprovedMachine } from "./requests";
import { ConfigError, Keyring, noisePublic } from "./seal";

const MAX_LABEL = 64;
const MAX_MACHINE_LABEL = 128;
const MAX_AGENT_COUNT = 1000;
const MAX_BODY = 16 * 1024;
const ACCOUNT_ID = /^[A-Za-z0-9_-]{1,128}$/;
const HUMAN_CODE = /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{8}$/;

/** The human code as the owner typed it: any case, spaces and dashes ignored. Null when it
 *  cannot be a code, which spends no attempt. */
function parseHumanCode(value: unknown): string | null {
  if (typeof value !== "string" || value.length > 32) return null;
  const code = value.toUpperCase().replace(/[\s-]/g, "");
  return HUMAN_CODE.test(code) ? code : null;
}

const REQUEST_PATH = /^\/v1\/mcp\/requests\/([^/]+)(?:\/(approve|deny))?$/;
const CONNECTION_PATH = /^\/v1\/mcp\/connections(?:\/([^/]+))?$/;
const MACHINES_PATH = /^\/v1\/mcp\/connections\/([^/]+)\/machines(?:\/([^/]+))?$/;
const INVITE_PATH = /^\/v1\/mcp\/invites(?:\/([^/]+))?$/;

function cors(request: Request): Record<string, string> {
  return request.headers.get("Origin") === APP_ORIGIN ? { "Access-Control-Allow-Origin": APP_ORIGIN, Vary: "Origin" } : { Vary: "Origin" };
}

function preflight(request: Request): Response {
  if (request.headers.get("Origin") !== APP_ORIGIN) return new Response(null, { status: 403 });
  return new Response(null, {
    status: 204,
    headers: {
      "Access-Control-Allow-Origin": APP_ORIGIN,
      "Access-Control-Allow-Methods": "GET, POST, PUT, PATCH, DELETE",
      "Access-Control-Allow-Headers": "Authorization, Content-Type",
      "Access-Control-Max-Age": "600",
      Vary: "Origin",
    },
  });
}

/** The account the bearer belongs to, per AccountService; null when it is not a valid bearer. */
async function verifyAccount(env: Env, request: Request): Promise<string | null | "unavailable"> {
  const token = bearer(request);
  if (token === null) return null;
  let response: Response;
  try {
    response = await env.ACCOUNTS_SVC.fetch("https://accounts.herdrup.app/v1/account", {
      headers: { Authorization: `Bearer ${token}`, "CF-Connecting-IP": clientIp(request) },
    });
  } catch {
    return "unavailable";
  }
  if (response.status === 401 || response.status === 403) return null;
  if (!response.ok) return "unavailable";
  const body: unknown = await response.json().catch(() => null);
  if (!isRecord(body) || typeof body.account_id !== "string" || !ACCOUNT_ID.test(body.account_id)) return "unavailable";
  return body.account_id;
}

function cleanLabel(value: unknown, max: number): string | null {
  const label = cleanText(value);
  return label === null || label.length === 0 || label.length > max ? null : label;
}

/** The machines of an approval: 1..16, each fully formed, each host once, each reachable
 *  through the RELAY binding. */
function parseMachines(value: unknown): ApprovedMachine[] | null {
  if (!Array.isArray(value) || value.length === 0 || value.length > MAX_MACHINES) return null;
  const machines: ApprovedMachine[] = [];
  const hosts = new Set<string>();
  for (const item of value) {
    if (!isRecord(item)) return null;
    const { host_id, node_pub, relay_url, grant_id, agent_count } = item;
    const machine_label = cleanLabel(item.machine_label, MAX_MACHINE_LABEL);
    if (typeof host_id !== "string" || !ID_PATTERN.test(host_id) || hosts.has(host_id)) return null;
    if (typeof node_pub !== "string" || fromB64url(node_pub)?.length !== 32) return null;
    if (typeof relay_url !== "string" || !RELAY_ORIGINS.includes(relay_url.replace(/\/+$/, ""))) return null;
    if (typeof grant_id !== "string" || !ID_PATTERN.test(grant_id)) return null;
    if (machine_label === null) return null;
    if (typeof agent_count !== "number" || !Number.isInteger(agent_count) || agent_count < 1 || agent_count > MAX_AGENT_COUNT) return null;
    hosts.add(host_id);
    machines.push({ host_id, node_pub, relay_url: relay_url.replace(/\/+$/, ""), grant_id, machine_label, agent_count });
  }
  return machines;
}

async function requestRoute(request: Request, env: Env, account: string, rid: string, action: string | undefined): Promise<Response> {
  if (!ID_PATTERN.test(rid)) return json(404, { error: "not_found" });
  const stub = env.REQUESTS.get(env.REQUESTS.idFromName(rid));
  const now = Date.now();
  if (action === undefined) {
    if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
    const view = await stub.view(now);
    if (view === null) return json(404, { error: "not_found" });
    let keys: Keyring;
    try {
      keys = Keyring.fromEnv(env);
    } catch (error) {
      if (!(error instanceof ConfigError)) throw error;
      log("/v1/mcp", "config_error");
      return json(500, { error: "server_error" });
    }
    const secret = await keys.noiseSecret(view.kid, rid);
    if (secret === null) return json(404, { error: "not_found" });
    return json(200, {
      client_name: view.client_name,
      redirect_host: redirectHost(view.redirect_uri),
      device_pub: b64url(noisePublic(secret)),
      expires_ms: view.expires_ms,
    });
  }
  if (request.method !== "POST") return json(405, { error: "method_not_allowed" }, { Allow: "POST" });
  if (action === "deny") {
    const outcome = await stub.deny(now);
    log("/v1/mcp", outcome === "ok" ? "denied" : "not_pending");
    return outcome === "ok" ? json(200, { ok: true }) : json(409, { error: "not_pending" });
  }
  let body: Record<string, unknown>;
  try {
    body = await readJsonObject(request, MAX_BODY);
  } catch (error) {
    if (!(error instanceof BodyError)) throw error;
    return json(400, { error: "invalid_body" });
  }
  const label = cleanLabel(body.label, MAX_LABEL);
  const machines = parseMachines(body.machines);
  const code = parseHumanCode(body.code);
  if (label === null || machines === null || code === null) return json(400, { error: "invalid_body" });
  const approved = await stub.approve(account, label, machines, code, now);
  log("/v1/mcp", approved.outcome === "ok" ? "approved" : approved.outcome);
  switch (approved.outcome) {
    case "ok":
      return json(200, { ok: true });
    case "wrong_code":
      return json(403, { error: "wrong_code", attempts_left: approved.attempts_left });
    case "not_pending":
      return json(409, { error: "not_pending" });
  }
}

async function connectionRoute(request: Request, env: Env, account: string, cid: string | undefined): Promise<Response> {
  const stub = accountStub(env, account);
  if (cid === undefined) {
    if (request.method !== "GET") return json(405, { error: "method_not_allowed" }, { Allow: "GET" });
    return json(200, await stub.list(Date.now()));
  }
  if (!ID_PATTERN.test(cid)) return json(404, { error: "not_found" });
  if (request.method === "DELETE") {
    const removed = await stub.remove(cid);
    log("/v1/mcp", removed ? "revoked" : "not_found");
    return removed ? json(200, { ok: true }) : json(404, { error: "not_found" });
  }
  if (request.method === "PATCH") {
    let body: Record<string, unknown>;
    try {
      body = await readJsonObject(request, MAX_BODY);
    } catch (error) {
      if (!(error instanceof BodyError)) throw error;
      return json(400, { error: "invalid_body" });
    }
    const label = cleanLabel(body.label, MAX_LABEL);
    if (label === null) return json(400, { error: "invalid_body" });
    return (await stub.rename(cid, label)) ? json(200, { ok: true }) : json(404, { error: "not_found" });
  }
  return json(405, { error: "method_not_allowed" }, { Allow: "PATCH, DELETE" });
}

/** The machines to add to a connection: as an approval's, each with a grant of its own and
 *  optionally the grant whose place it takes. */
function parseAddedMachines(value: unknown): AddedMachine[] | null {
  const machines: AddedMachine[] | null = parseMachines(value);
  if (machines === null || new Set(machines.map((machine) => machine.grant_id)).size !== machines.length) return null;
  for (const [index, machine] of machines.entries()) {
    const replaces = (value as Record<string, unknown>[])[index]!.replaces_grant_id;
    if (replaces === undefined || replaces === null) continue;
    if (typeof replaces !== "string" || !ID_PATTERN.test(replaces)) return null;
    machine.replaces_grant_id = replaces;
  }
  return machines;
}

/** The machines of a live connection: the app adds some it created a grant on, or takes one off
 *  whose grant it revoked. Open AI sessions see the change at their next call. */
async function machinesRoute(request: Request, env: Env, account: string, cid: string, grantId: string | undefined): Promise<Response> {
  const method = grantId === undefined ? "POST" : "DELETE";
  if (request.method !== method) return json(405, { error: "method_not_allowed" }, { Allow: method });
  if (!ID_PATTERN.test(cid) || (grantId !== undefined && !ID_PATTERN.test(grantId))) return json(404, { error: "not_found" });
  const stub = accountStub(env, account);
  let outcome: string;
  if (grantId === undefined) {
    let body: Record<string, unknown>;
    try {
      body = await readJsonObject(request, MAX_BODY);
    } catch (error) {
      if (!(error instanceof BodyError)) throw error;
      return json(400, { error: "invalid_body" });
    }
    const machines = parseAddedMachines(body.machines);
    if (machines === null) return json(400, { error: "invalid_body" });
    outcome = await stub.addMachines(cid, machines, Date.now());
  } else {
    outcome = await stub.removeMachine(cid, grantId, Date.now());
  }
  log("/v1/mcp", outcome === "ok" ? (grantId === undefined ? "machines_added" : "machine_removed") : outcome);
  if (outcome === "ok") return json(200, { ok: true });
  return json(outcome === "not_found" ? 404 : 409, { error: outcome });
}

/** An optional name: null when absent, undefined when present but not a valid label. */
function optionalLabel(value: unknown): string | null | undefined {
  if (value === undefined || value === null) return null;
  return cleanLabel(value, MAX_LABEL) ?? undefined;
}

/** Invites: the app creates one (and gets its link once), finishes it with the label and
 *  machines, lists the open ones and withdraws them. The link's secret is never stored or logged:
 *  only its hash, the invite id, is. */
async function inviteRoute(request: Request, env: Env, account: string, inviteId: string | undefined): Promise<Response> {
  const stub = accountStub(env, account);
  const now = Date.now();
  if (inviteId === undefined) {
    if (request.method === "GET") return json(200, await stub.listInvites(now));
    if (request.method !== "POST") return json(405, { error: "method_not_allowed" }, { Allow: "GET, POST" });
    let keys: Keyring;
    try {
      keys = Keyring.fromEnv(env);
    } catch (error) {
      if (!(error instanceof ConfigError)) throw error;
      log("/v1/mcp", "config_error");
      return json(500, { error: "server_error" });
    }
    const secret = randomId(32);
    const id = await inviteIdOf(secret);
    const expires = await stub.createInvite(id, keys.current, now);
    if (expires === null) {
      log("/v1/mcp", "too_many_invites");
      return json(409, { error: "too_many_invites" });
    }
    // The pointer outlives any ready invite: a draft finished at its last moment lives 7 more days.
    await inviteStub(env, id).init(account, now + DRAFT_TTL_MS + INVITE_TTL_MS);
    const noise = await keys.noiseSecret(keys.current, id);
    if (noise === null) throw new Error("current key missing");
    log("/v1/mcp", "invite_created");
    return json(200, { invite_id: id, device_pub: b64url(noisePublic(noise)), expires_ms: expires, url: inviteUrls(secret).resource });
  }
  if (!ID_PATTERN.test(inviteId)) return json(404, { error: "not_found" });
  if (request.method === "DELETE") {
    const withdrawn = await stub.withdrawInvite(inviteId, now);
    log("/v1/mcp", withdrawn ? "invite_withdrawn" : "not_found");
    return withdrawn ? json(200, { ok: true }) : json(404, { error: "not_found" });
  }
  if (request.method !== "PUT") return json(405, { error: "method_not_allowed" }, { Allow: "PUT, DELETE" });
  let body: Record<string, unknown>;
  try {
    body = await readJsonObject(request, MAX_BODY);
  } catch (error) {
    if (!(error instanceof BodyError)) throw error;
    return json(400, { error: "invalid_body" });
  }
  const label = cleanLabel(body.label, MAX_LABEL);
  const machines = parseMachines(body.machines);
  const from = optionalLabel(body.from);
  const what = optionalLabel(body.what);
  if (label === null || machines === null || from === undefined || what === undefined) return json(400, { error: "invalid_body" });
  const finished = await stub.finishInvite(inviteId, label, from, what, machines, now);
  log("/v1/mcp", finished.outcome === "ok" ? "invite_ready" : finished.outcome);
  switch (finished.outcome) {
    case "ok":
      return json(200, { ok: true, expires_ms: finished.expires_ms });
    case "not_found":
      return json(404, { error: "not_found" });
    case "not_draft":
      return json(409, { error: "not_draft" });
  }
}

export async function handleApp(request: Request, env: Env, path: string): Promise<Response> {
  if (request.method === "OPTIONS") return preflight(request);
  const headers = cors(request);
  const respond = (response: Response): Response => {
    for (const [name, value] of Object.entries(headers)) response.headers.set(name, value);
    return response;
  };
  if (!(await underLimit(env.APP_LIMIT, request))) return respond(json(429, { error: "rate_limited" }));
  const requestMatch = REQUEST_PATH.exec(path);
  const connectionMatch = requestMatch === null ? CONNECTION_PATH.exec(path) : null;
  const machinesMatch = requestMatch === null && connectionMatch === null ? MACHINES_PATH.exec(path) : null;
  const inviteMatch = requestMatch === null && connectionMatch === null && machinesMatch === null ? INVITE_PATH.exec(path) : null;
  if (requestMatch === null && connectionMatch === null && machinesMatch === null && inviteMatch === null) return respond(json(404, { error: "not_found" }));
  const account = await verifyAccount(env, request);
  if (account === "unavailable") {
    log("/v1/mcp", "accounts_unavailable");
    return respond(json(503, { error: "accounts_unavailable" }));
  }
  if (account === null) return respond(json(401, { error: "invalid_token" }, { "WWW-Authenticate": "Bearer" }));
  if (requestMatch !== null) return respond(await requestRoute(request, env, account, requestMatch[1]!, requestMatch[2]));
  if (machinesMatch !== null) return respond(await machinesRoute(request, env, account, machinesMatch[1]!, machinesMatch[2]));
  if (inviteMatch !== null) return respond(await inviteRoute(request, env, account, inviteMatch[1]));
  return respond(await connectionRoute(request, env, account, connectionMatch![1]));
}
