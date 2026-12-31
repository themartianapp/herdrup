import { SELF, env, listDurableObjectIds, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DRAFT_TTL_MS, MAX_INVITE_ATTEMPTS } from "../src/invites";
import { aiAppGuides } from "../src/pages";
import { ORIGIN, REDIRECT, appFetch, callTool, connect, fakeHost, installDoubles, machineFor, pkce, registerClient, tokenRequest, type FakeHost, type MockAccounts, type MockRelay, type Tokens } from "./helpers";

let relay: MockRelay;
let accounts: MockAccounts;

beforeEach(() => {
  ({ relay, accounts } = installDoubles());
});

afterEach(() => {
  vi.restoreAllMocks();
});

const agentView = (terminal: string) => ({
  terminal_id: terminal,
  pane_id: `p-${terminal}`,
  name: `agent ${terminal}`,
  agent: "claude",
  display_agent: "Claude Code",
  agent_status: "idle",
  guest_running: true,
  input_pending: false,
  hibernated: false,
});

function host(): FakeHost {
  return relay.add(fakeHost((method) => (method === "agent.list" ? { result: { type: "agent_list", agents: [agentView("t1")] } } : { result: {} })));
}

function owner(): { token: string; account: string } {
  const account = `acct-${crypto.randomUUID()}`;
  const token = `app-${account}`;
  accounts.tokens.set(token, account);
  return { token, account };
}

interface Created {
  invite_id: string;
  device_pub: string;
  expires_ms: number;
  url: string;
  secret: string;
}

async function createInvite(token: string): Promise<Created> {
  const response = await appFetch("/v1/mcp/invites", token, { method: "POST" });
  expect(response.status).toBe(200);
  const body = (await response.json()) as Omit<Created, "secret">;
  const secret = /^https:\/\/mcp\.herdrup\.app\/i\/([A-Za-z0-9_-]{43})\/mcp$/.exec(body.url)?.[1];
  expect(secret).toBeDefined();
  return { ...body, secret: secret! };
}

function finish(token: string, inviteId: string, hosts: FakeHost[], extra: Record<string, unknown> = { from: "Ada" }): Promise<Response> {
  return appFetch(`/v1/mcp/invites/${inviteId}`, token, {
    method: "PUT",
    body: JSON.stringify({ label: "Ada's agents", machines: hosts.map((one) => machineFor(one)), ...extra }),
  });
}

/** A ready invite of a fresh account, over one scripted host. */
async function readyInvite(): Promise<Created & { token: string; account: string; host: FakeHost }> {
  const who = owner();
  const one = host();
  const invite = await createInvite(who.token);
  expect((await finish(who.token, invite.invite_id, [one])).status).toBe(200);
  return { ...invite, ...who, host: one };
}

interface Opened {
  response: Response;
  html: string;
  cookie: string | null;
  connectPath: string | null;
  clientId: string;
  redirectUri: string;
  verifier: string;
}

/** The invite's authorize page, as an AI app sends the colleague's browser to it. */
async function openAuthorize(secret: string, options: { clientId?: string; cookie?: string; redirectUri?: string; resource?: string } = {}): Promise<Opened> {
  const redirectUri = options.redirectUri ?? REDIRECT;
  const clientId = options.clientId ?? (await registerClient());
  const { verifier, challenge } = await pkce();
  const params = new URLSearchParams({
    client_id: clientId,
    redirect_uri: redirectUri,
    response_type: "code",
    code_challenge: challenge,
    code_challenge_method: "S256",
    state: "st-inv",
    resource: options.resource ?? `${ORIGIN}/i/${secret}/mcp`,
  });
  const response = await SELF.fetch(`${ORIGIN}/i/${secret}/oauth/authorize?${params}`, {
    redirect: "manual",
    headers: { "CF-Connecting-IP": "203.0.113.1", ...(options.cookie === undefined ? {} : { Cookie: options.cookie }) },
  });
  const html = await response.text();
  return {
    response,
    html,
    cookie: response.headers.get("Set-Cookie")?.split(";")[0] ?? options.cookie ?? null,
    connectPath: /"(\/i\/[A-Za-z0-9_-]{43}\/oauth\/authorize\/[A-Za-z0-9_-]{22}\/connect)"/.exec(html)?.[1] ?? null,
    clientId,
    redirectUri,
    verifier,
  };
}

function pressConnect(opened: Opened, headers: Record<string, string> = {}): Promise<Response> {
  return SELF.fetch(`${ORIGIN}${opened.connectPath!}`, {
    method: "POST",
    headers: { Origin: ORIGIN, Cookie: opened.cookie!, "Content-Type": "application/json", "CF-Connecting-IP": "203.0.113.1", ...headers },
    body: "{}",
  });
}

/** Presses Connect and returns the code from the redirect it answers with. */
async function codeFrom(opened: Opened, secret: string): Promise<string> {
  const response = await pressConnect(opened);
  expect(response.status).toBe(200);
  const location = new URL(((await response.json()) as { redirect: string }).redirect);
  expect(location.origin + location.pathname).toBe(opened.redirectUri);
  expect(location.searchParams.get("state")).toBe("st-inv");
  expect(location.searchParams.get("iss")).toBe(`${ORIGIN}/i/${secret}`);
  return location.searchParams.get("code")!;
}

function redeem(opened: Opened, secret: string, code: string, overrides: Record<string, string> = {}): Promise<Response> {
  return tokenRequest({
    grant_type: "authorization_code",
    code,
    client_id: opened.clientId,
    redirect_uri: opened.redirectUri,
    code_verifier: opened.verifier,
    resource: `${ORIGIN}/i/${secret}/mcp`,
    ...overrides,
  });
}

/** An MCP call at `address`: by default the invite's /i/S/mcp. */
function inviteMcp(secret: string, token: string | null, body: unknown, address = `${ORIGIN}/i/${secret}/mcp`): Promise<Response> {
  return SELF.fetch(address, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Accept: "application/json, text/event-stream",
      "CF-Connecting-IP": "198.51.100.7",
      ...(token === null ? {} : { Authorization: `Bearer ${token}` }),
    },
    body: JSON.stringify(body),
  });
}

/** herdr's short guest codes are base64url: "-" and "_" are common. */
const CHAT = "A1b2-3d4E5f6G7h8I9j0K1l2M3n4O5p_Q7";
/** The three MCP addresses of an invite, as what follows /i/S. */
const SUFFIXES = ["", `/${CHAT}`, "/mcp"];
const listTools = { jsonrpc: "2.0", id: 9, method: "tools/list" };

/** A page's body without its per-response nonce, so two answers compare. */
const stripNonce = (html: string): string => html.replace(/nonce-?="?[A-Za-z0-9_-]+"?/g, "nonce");

async function goneAnswer(response: Response): Promise<{ status: number; body: string }> {
  return { status: response.status, body: stripNonce(await response.text()) };
}

async function setInvite(account: string, sql: string, ...values: unknown[]): Promise<void> {
  await runInDurableObject(env.ACCOUNTS.get(env.ACCOUNTS.idFromName(account)), async (_, state) => {
    state.storage.sql.exec(sql, ...values);
  });
}

describe("invite app API", () => {
  it("creates, finishes once, lists without the URL and withdraws", async () => {
    const who = owner();
    const one = host();
    const invite = await createInvite(who.token);
    expect(invite.invite_id).toMatch(/^[A-Za-z0-9_-]{22}$/);
    expect(invite.expires_ms).toBeGreaterThan(Date.now());
    // A draft is not listed.
    expect(await (await appFetch("/v1/mcp/invites", who.token)).json()).toEqual([]);
    const done = await finish(who.token, invite.invite_id, [one]);
    expect(done.status).toBe(200);
    const { expires_ms } = (await done.json()) as { expires_ms: number };
    expect(expires_ms - Date.now()).toBeGreaterThan(7 * 24 * 3600_000 - 60_000);
    expect((await finish(who.token, invite.invite_id, [one])).status).toBe(409);
    const list = await appFetch("/v1/mcp/invites", who.token);
    const text = await list.text();
    expect(text).not.toContain(invite.secret);
    expect(JSON.parse(text)).toEqual([
      {
        invite_id: invite.invite_id,
        label: "Ada's agents",
        from: "Ada",
        what: null,
        machines: [{ host_id: one.hostId, machine_label: machineFor(one).machine_label, grant_id: expect.any(String), agent_count: 2 }],
        created_ms: expect.any(Number),
        expires_ms,
      },
    ]);
    expect(await (await appFetch(`/v1/mcp/invites/${invite.invite_id}`, who.token, { method: "DELETE" })).json()).toEqual({ ok: true });
    expect((await appFetch(`/v1/mcp/invites/${invite.invite_id}`, who.token, { method: "DELETE" })).status).toBe(404);
    expect(await (await appFetch("/v1/mcp/invites", who.token)).json()).toEqual([]);
  });

  it("lists what an invite shares", async () => {
    const who = owner();
    const invite = await createInvite(who.token);
    expect((await finish(who.token, invite.invite_id, [host()], { from: "Ada", what: "  Build box " })).status).toBe(200);
    expect(await (await appFetch("/v1/mcp/invites", who.token)).json()).toEqual([expect.objectContaining({ from: "Ada", what: "Build box" })]);
  });

  it("refuses a bad body, a bad from or what and the 21st open invite", async () => {
    const who = owner();
    const one = host();
    const invite = await createInvite(who.token);
    expect((await finish(who.token, invite.invite_id, [one], { from: "" })).status).toBe(400);
    expect((await finish(who.token, invite.invite_id, [one], { from: "x".repeat(65) })).status).toBe(400);
    expect((await finish(who.token, invite.invite_id, [one], { what: "" })).status).toBe(400);
    expect((await finish(who.token, invite.invite_id, [one], { what: "x".repeat(65) })).status).toBe(400);
    expect((await finish(who.token, invite.invite_id, [one], { what: 7 })).status).toBe(400);
    expect((await finish(who.token, invite.invite_id, [], {})).status).toBe(400);
    expect((await finish(who.token, invite.invite_id, [one], { from: null })).status).toBe(200);
    for (let i = 1; i < 20; i++) await createInvite(who.token);
    const over = await appFetch("/v1/mcp/invites", who.token, { method: "POST" });
    expect(over.status).toBe(409);
    expect(await over.json()).toEqual({ error: "too_many_invites" });
  });

  it("lets no other account finish, withdraw or list an invite", async () => {
    const a = owner();
    const b = owner();
    const one = host();
    const invite = await createInvite(a.token);
    expect((await finish(b.token, invite.invite_id, [one])).status).toBe(404);
    expect((await finish(a.token, invite.invite_id, [one])).status).toBe(200);
    expect((await appFetch(`/v1/mcp/invites/${invite.invite_id}`, b.token, { method: "DELETE" })).status).toBe(404);
    expect(await (await appFetch("/v1/mcp/invites", b.token)).json()).toEqual([]);
    expect(await (await appFetch("/v1/mcp/invites", a.token)).json()).toHaveLength(1);
    expect((await appFetch("/v1/mcp/invites", "nobody", { method: "POST" })).status).toBe(401);
  });

  it("records a ready invite that expires as ended, expired_unredeemed", async () => {
    const invite = await readyInvite();
    await setInvite(invite.account, "UPDATE invite SET expires_ms = ?", Date.now() - 1000);
    expect(await (await appFetch("/v1/mcp/invites", invite.token)).json()).toEqual([]);
    const connections = (await (await appFetch("/v1/mcp/connections", invite.token)).json()) as { cid: string; end_reason: string; label: string }[];
    expect(connections).toEqual([expect.objectContaining({ cid: invite.invite_id, label: "Ada's agents", end_reason: "expired_unredeemed" })]);
  });

  it("lets a draft live 15 minutes, and not finish after", async () => {
    const who = owner();
    const invite = await createInvite(who.token);
    expect(invite.expires_ms - Date.now()).toBeGreaterThan(DRAFT_TTL_MS - 60_000);
    expect(invite.expires_ms - Date.now()).toBeLessThanOrEqual(15 * 60_000);
    await setInvite(who.account, "UPDATE invite SET expires_ms = ? WHERE invite_id = ?", Date.now() - 1, invite.invite_id);
    expect((await finish(who.token, invite.invite_id, [host()])).status).toBe(404);
  });

  it("allows PUT in the preflight", async () => {
    const response = await SELF.fetch(`${ORIGIN}/v1/mcp/invites/x`, { method: "OPTIONS", headers: { Origin: "https://guest.herdrup.app" } });
    expect(response.headers.get("Access-Control-Allow-Methods")).toContain("PUT");
  });
});

describe("invite connection", () => {
  it("goes from the invite to a tool call through /i/S/mcp, as the invite's device key", async () => {
    const invite = await readyInvite();
    const unauthorized = await inviteMcp(invite.secret, null, { jsonrpc: "2.0", id: 1, method: "ping" });
    expect(unauthorized.status).toBe(401);
    expect(unauthorized.headers.get("WWW-Authenticate")).toContain(`resource_metadata="${ORIGIN}/.well-known/oauth-protected-resource/i/${invite.secret}/mcp"`);

    const opened = await openAuthorize(invite.secret);
    expect(opened.response.status).toBe(200);
    expect(opened.html).toContain("<h1>Connect Claude to HerdrUp</h1>");
    expect(opened.html).toContain("<strong>Ada</strong> invited you to use 2 agents.");
    // The label is the owner's name for the person: never theirs to see.
    expect(opened.html).not.toContain("Ada&#39;s agents");
    expect(opened.html).toContain("claude.ai");
    expect(opened.cookie).toMatch(/^__Host-mcpi_[A-Za-z0-9_-]{22}=[A-Za-z0-9_-]{43}$/);
    expect(opened.response.headers.get("Referrer-Policy")).toBe("no-referrer");
    const code = await codeFrom(opened, invite.secret);
    const response = await redeem(opened, invite.secret, code);
    expect(response.status).toBe(200);
    const tokens = (await response.json()) as Tokens;

    const call = await inviteMcp(invite.secret, tokens.access_token, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "list_agents", arguments: {} } });
    expect(call.status).toBe(200);
    const result = ((await call.json()) as { result: { structuredContent: { agents: { agent: string }[] } } }).result;
    expect(result.structuredContent.agents.map((agent) => agent.agent)).toEqual([`${invite.host.hostId}/t1`]);
    expect(invite.host.hellos.at(-1)!.guestPublic).toBe(invite.device_pub);

    // The connection is the invite's, under its label; the invite is no longer listed.
    const connections = (await (await appFetch("/v1/mcp/connections", invite.token)).json()) as { cid: string; label: string; client_name: string; ended_ms: number | null }[];
    expect(connections).toEqual([expect.objectContaining({ cid: invite.invite_id, label: "Ada's agents", client_name: "Claude", ended_ms: null })]);
    expect(await (await appFetch("/v1/mcp/invites", invite.token)).json()).toEqual([]);

    // Refreshing names the invite's resource too.
    const refreshed = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: opened.clientId, resource: invite.url });
    expect(refreshed.status).toBe(200);
  });

  it("loses nothing when making the connection fails, and the same token call then works", async () => {
    const invite = await readyInvite();
    const opened = await openAuthorize(invite.secret);
    const code = await codeFrom(opened, invite.secret);
    await setInvite(invite.account, "CREATE TRIGGER fail_connection BEFORE INSERT ON connection BEGIN SELECT RAISE(ABORT, 'test'); END");
    expect((await redeem(opened, invite.secret, code)).status).toBe(500);
    // The invite and its code are as they were.
    expect(await (await appFetch("/v1/mcp/invites", invite.token)).json()).toEqual([expect.objectContaining({ invite_id: invite.invite_id })]);
    expect(await (await appFetch("/v1/mcp/connections", invite.token)).json()).toEqual([]);
    await setInvite(invite.account, "DROP TRIGGER fail_connection");
    expect((await redeem(opened, invite.secret, code)).status).toBe(200);
    expect(await (await appFetch("/v1/mcp/connections", invite.token)).json()).toEqual([expect.objectContaining({ cid: invite.invite_id, ended_ms: null })]);
    expect(await (await appFetch("/v1/mcp/invites", invite.token)).json()).toEqual([]);
    expect((await redeem(opened, invite.secret, code)).status).toBe(400);
  });

  it("refuses another client's id or another invite's resource at redemption, and keeps the invite", async () => {
    const invite = await readyInvite();
    const other = await readyInvite();
    const cases: Record<string, string>[] = [{ client_id: await registerClient() }, { resource: other.url }];
    for (const overrides of cases) {
      const opened = await openAuthorize(invite.secret);
      const response = await redeem(opened, invite.secret, await codeFrom(opened, invite.secret), overrides);
      expect(response.status).toBe(400);
      expect(((await response.json()) as { error: string }).error).toBe("invalid_grant");
      expect(await (await appFetch("/v1/mcp/invites", invite.token)).json()).toEqual([expect.objectContaining({ invite_id: invite.invite_id })]);
    }
  });

  it("refuses another invite's resource on the authorize page and at refresh", async () => {
    const invite = await readyInvite();
    const other = await readyInvite();
    const refused = await openAuthorize(invite.secret, { resource: other.url });
    expect(refused.response.status).toBe(302);
    expect(new URL(refused.response.headers.get("Location")!).searchParams.get("error")).toBe("invalid_target");
    const opened = await openAuthorize(invite.secret);
    const tokens = (await (await redeem(opened, invite.secret, await codeFrom(opened, invite.secret))).json()) as Tokens;
    const refresh = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: opened.clientId, resource: other.url });
    expect(refresh.status).toBe(400);
    expect(((await refresh.json()) as { error: string }).error).toBe("invalid_target");
  });

  it("never evicts the authorization holding the live code, however often the page opens", async () => {
    const invite = await readyInvite();
    const first = await openAuthorize(invite.secret);
    const code = await codeFrom(first, invite.secret);
    // The claimed authorization is the oldest, the first to go if it were not protected.
    await setInvite(invite.account, "UPDATE invite_attempt SET expires_ms = expires_ms - 60000 WHERE jti IS NOT NULL");
    for (let i = 0; i < MAX_INVITE_ATTEMPTS; i++) expect((await openAuthorize(invite.secret, { cookie: first.cookie! })).response.status).toBe(200);
    expect((await redeem(first, invite.secret, code)).status).toBe(200);
  });

  it("connects nobody before the app finishes the invite", async () => {
    const who = owner();
    const invite = await createInvite(who.token);
    const opened = await openAuthorize(invite.secret);
    expect(opened.response.status).toBe(410);
    expect(opened.connectPath).toBeNull();
    expect((await SELF.fetch(`${ORIGIN}/i/${invite.secret}`)).status).toBe(410);
  });

  it("accepts loopback redirects on any port, as the ordinary flow does", async () => {
    const invite = await readyInvite();
    const clientId = await registerClient(["http://127.0.0.1:3000/cb"]);
    const refused = await openAuthorize(invite.secret, { clientId, redirectUri: "http://localhost:3000/cb" });
    expect(refused.response.status).toBe(400);
    const opened = await openAuthorize(invite.secret, { clientId, redirectUri: "http://127.0.0.1:61000/cb" });
    expect(opened.response.status).toBe(200);
    expect(opened.html).toContain("127.0.0.1:61000");
    const code = await codeFrom(opened, invite.secret);
    expect((await redeem(opened, invite.secret, code)).status).toBe(200);
  });

  it("refuses a second browser while the first holds the code, and after the invite is used", async () => {
    const invite = await readyInvite();
    const first = await openAuthorize(invite.secret);
    const second = await openAuthorize(invite.secret);
    expect(second.response.status).toBe(200);
    const code = await codeFrom(first, invite.secret);
    // The second browser can neither open nor connect while the first's code is live.
    expect((await openAuthorize(invite.secret, { cookie: second.cookie! })).response.status).toBe(410);
    expect((await pressConnect(second)).status).toBe(410);
    expect((await redeem(first, invite.secret, code)).status).toBe(200);
    // Used: no one gets in again, not even the browser that used it.
    expect((await openAuthorize(invite.secret, { cookie: first.cookie! })).response.status).toBe(410);
    expect((await pressConnect(second)).status).toBe(410);
    expect((await redeem(first, invite.secret, code)).status).toBe(400);
  });

  it("lets only one of two racing Connects and one of two racing redemptions through", async () => {
    const invite = await readyInvite();
    const a = await openAuthorize(invite.secret);
    const b = await openAuthorize(invite.secret);
    const presses = await Promise.all([pressConnect(a), pressConnect(b)]);
    expect(presses.map((response) => response.status).sort()).toEqual([200, 410]);
    const winner = presses[0]!.status === 200 ? a : b;
    const { redirect } = (await (presses[0]!.status === 200 ? presses[0]! : presses[1]!).json()) as { redirect: string };
    const code = new URL(redirect).searchParams.get("code")!;
    const redemptions = await Promise.all([redeem(winner, invite.secret, code), redeem(winner, invite.secret, code)]);
    expect(redemptions.map((response) => response.status).sort()).toEqual([200, 400]);
    const connections = (await (await appFetch("/v1/mcp/connections", invite.token)).json()) as unknown[];
    expect(connections).toHaveLength(1);
  });

  it("lets the colleague retry with the same link when the client did not redeem the code", async () => {
    const invite = await readyInvite();
    const first = await openAuthorize(invite.secret);
    const lost = await codeFrom(first, invite.secret);
    // The same browser starts again: its new code replaces the old one.
    const again = await openAuthorize(invite.secret, { cookie: first.cookie! });
    expect(again.response.status).toBe(200);
    const code = await codeFrom(again, invite.secret);
    expect((await redeem(first, invite.secret, lost)).status).toBe(400);
    // A redemption that doesn't match spends the code but leaves the invite.
    expect((await redeem(again, invite.secret, code, { code_verifier: (await pkce()).verifier })).status).toBe(400);
    expect((await redeem(again, invite.secret, code)).status).toBe(400);
    const third = await openAuthorize(invite.secret, { cookie: first.cookie! });
    expect((await redeem(third, invite.secret, await codeFrom(third, invite.secret))).status).toBe(200);
  });

  it("lets another browser in once the first one's code expired unredeemed", async () => {
    const invite = await readyInvite();
    const first = await openAuthorize(invite.secret);
    const stale = await codeFrom(first, invite.secret);
    await setInvite(invite.account, "UPDATE invite_attempt SET code_exp = ? WHERE jti IS NOT NULL", Date.now() - 1);
    const other = await openAuthorize(invite.secret);
    expect(other.response.status).toBe(200);
    const code = await codeFrom(other, invite.secret);
    expect((await redeem(first, invite.secret, stale)).status).toBe(400);
    expect((await redeem(other, invite.secret, code)).status).toBe(200);
  });

  it("requires the page's own origin and cookie to press Connect", async () => {
    const invite = await readyInvite();
    const opened = await openAuthorize(invite.secret);
    expect((await pressConnect(opened, { Origin: "https://evil.example" })).status).toBe(403);
    expect((await pressConnect(opened, { Cookie: `${opened.cookie!.split("=")[0]}=${"A".repeat(43)}` })).status).toBe(403);
    expect((await pressConnect(opened)).status).toBe(200);
  });

  it("answers used, expired, withdrawn and unknown links the same", async () => {
    const used = await readyInvite();
    const opened = await openAuthorize(used.secret);
    expect((await redeem(opened, used.secret, await codeFrom(opened, used.secret))).status).toBe(200);
    const expired = await readyInvite();
    const expiredPage = await openAuthorize(expired.secret);
    await setInvite(expired.account, "UPDATE invite SET expires_ms = ?", Date.now() - 1000);
    const withdrawn = await readyInvite();
    const withdrawnPage = await openAuthorize(withdrawn.secret);
    expect((await appFetch(`/v1/mcp/invites/${withdrawn.invite_id}`, withdrawn.token, { method: "DELETE" })).status).toBe(200);
    const unknown = "Q".repeat(43);

    const authorize = await Promise.all(
      [used.secret, expired.secret, withdrawn.secret, unknown].map(async (secret) => {
        const page = await openAuthorize(secret);
        return { status: page.response.status, body: stripNonce(page.html) };
      }),
    );
    const links = await Promise.all([used.secret, expired.secret, withdrawn.secret, unknown, "short"].map(async (secret) => goneAnswer(await SELF.fetch(`${ORIGIN}/i/${secret}`))));
    for (const answer of [...authorize, ...links]) expect(answer).toEqual(authorize[0]);
    expect(authorize[0]!.status).toBe(410);
    expect(authorize[0]!.body).toContain("This link no longer works");

    const connects = await Promise.all(
      [
        [opened, used.secret],
        [expiredPage, expired.secret],
        [withdrawnPage, withdrawn.secret],
      ].map(async ([page, secret]) => {
        const response = await pressConnect(page as Opened);
        return { status: response.status, body: await response.text(), secret };
      }),
    );
    for (const answer of connects) expect({ status: answer.status, body: answer.body }).toEqual({ status: connects[0]!.status, body: connects[0]!.body });
    expect(connects[0]!.status).toBe(410);
  });
});

describe("invite link page", () => {
  it("shows a live invite without using it up", async () => {
    const invite = await readyInvite();
    for (let i = 0; i < 2; i++) {
      const response = await SELF.fetch(`${ORIGIN}/i/${invite.secret}`);
      expect(response.status).toBe(200);
      expect(response.headers.get("Referrer-Policy")).toBe("no-referrer");
      const html = await response.text();
      expect(html).toContain("<h1>Ada shared 2 agents with you</h1>");
      expect(html).not.toContain("Ada&#39;s agents");
      expect(html).not.toContain("<p>2 agents</p>");
      expect(html).toContain(`<code class="value" id="address">${ORIGIN}/i/${invite.secret}</code><button class="copy" type="button" data-copy="address">Copy</button>`);
      expect(html).toContain("Works with any app that takes an MCP server address.");
      expect(html.match(/<summary>([^<]+)<\/summary>/g)).toEqual(["Claude", "ChatGPT", "Orca", "Claude Code", "Codex", "Another app"].map((title) => `<summary>${title}</summary>`));
      expect(html).toContain(`codex mcp add herdrup --url ${ORIGIN}/i/${invite.secret}\n`);
      expect(html).not.toContain(invite.url);
      expect(html).not.toContain("Chat in the browser");
      for (const link of html.match(/<a [^>]*href="https:\/\/(?!mcp\.herdrup\.app)[^"]*"[^>]*>/g) ?? []) expect(link).toContain('rel="noreferrer noopener"');
    }
    // Still connects.
    const opened = await openAuthorize(invite.secret);
    expect((await redeem(opened, invite.secret, await codeFrom(opened, invite.secret))).status).toBe(200);
  });

  it("says who shared it only when the app said so", async () => {
    const who = owner();
    const invite = await createInvite(who.token);
    expect((await finish(who.token, invite.invite_id, [host()], {})).status).toBe(200);
    expect(await (await SELF.fetch(`${ORIGIN}/i/${invite.secret}`)).text()).toContain("<h1>2 agents were shared with you</h1>");
  });

  it("names what was shared, and never the label", async () => {
    const cases: { extra: Record<string, unknown>; agents?: number; heading: string; lead: string | null; uses: string; connector: string }[] = [
      { extra: { from: "Ada", what: "Build & box" }, heading: "Ada shared Build &amp; box with you", lead: "<p>2 agents</p>", uses: "<strong>Ada</strong> invited you to use <strong>Build &amp; box</strong>.", connector: "HerdrUp%20Build%20%26%20box" },
      { extra: { what: "Build & box" }, agents: 1, heading: "Build &amp; box was shared with you", lead: null, uses: "Someone invited you to use <strong>Build &amp; box</strong>.", connector: "HerdrUp%20Build%20%26%20box" },
      { extra: { from: "Ada" }, agents: 1, heading: "Ada shared an agent with you", lead: null, uses: "<strong>Ada</strong> invited you to use an agent.", connector: "HerdrUp&amp;" },
      { extra: {}, agents: 1, heading: "An agent was shared with you", lead: null, uses: "Someone invited you to use an agent.", connector: "HerdrUp&amp;" },
    ];
    for (const one of cases) {
      const who = owner();
      const machine = host();
      const invite = await createInvite(who.token);
      const extra = { ...one.extra, ...(one.agents === undefined ? {} : { machines: [machineFor(machine, one.agents)] }) };
      expect((await finish(who.token, invite.invite_id, [machine], extra)).status).toBe(200);
      const html = await (await SELF.fetch(`${ORIGIN}/i/${invite.secret}`)).text();
      expect(html).toContain(`<h1>${one.heading}</h1>`);
      if (one.lead === null) expect(html).not.toMatch(/<p>\d+ agents?<\/p>/);
      else expect(html).toContain(one.lead);
      expect(html).toContain(`connectorName=${one.connector}`);
      const opened = await openAuthorize(invite.secret);
      expect(opened.html).toContain(one.uses);
      for (const page of [html, opened.html]) expect(page).not.toContain("Ada&#39;s agents");
    }
  });

  it("offers the browser chat first with a chat code, live or dead", async () => {
    const invite = await readyInvite();
    const code = CHAT;
    const live = await (await SELF.fetch(`${ORIGIN}/i/${invite.secret}/${code}`)).text();
    expect(live).toContain(`<a class="btn primary" href="https://guest.herdrup.app/i/${code}" rel="noreferrer noopener">Chat in the browser</a>`);
    expect(live.indexOf("Chat in the browser")).toBeLessThan(live.indexOf("In an AI app"));
    // The link itself is the address to give an AI app.
    expect(live).toContain(`<code class="value" id="address">${ORIGIN}/i/${invite.secret}/${code}</code>`);

    expect((await appFetch(`/v1/mcp/invites/${invite.invite_id}`, invite.token, { method: "DELETE" })).status).toBe(200);
    const deadResponse = await SELF.fetch(`${ORIGIN}/i/${invite.secret}/${code}`);
    expect(deadResponse.status).toBe(200);
    const dead = await deadResponse.text();
    expect(dead).toContain(`https://guest.herdrup.app/i/${code}`);
    expect(dead).toContain("It was already used, or it is no longer valid.");
    expect(dead).not.toContain('id="address"');
  });

  it("is not found for anything but a 34-character code", async () => {
    const invite = await readyInvite();
    for (const rest of ["A".repeat(33), "A".repeat(35), `${"A".repeat(33)}.`, `${"A".repeat(33)}~`, "mcp/x", "oauth"]) {
      expect((await SELF.fetch(`${ORIGIN}/i/${invite.secret}/${rest}`)).status).toBe(404);
    }
  });

  it("builds the Claude link with the label and the address encoded", () => {
    const claude = aiAppGuides("https://mcp.herdrup.app/i/x/mcp", "A & B")[0]!;
    expect(claude.link!.href).toBe("https://claude.ai/customize/connectors?modal=add-custom-connector&connectorName=HerdrUp%20A%20%26%20B&connectorUrl=https%3A%2F%2Fmcp.herdrup.app%2Fi%2Fx%2Fmcp");
  });
});

describe("invite metadata", () => {
  it("names the invite's resource and issuer", async () => {
    const secret = "S".repeat(43);
    const issuer = `${ORIGIN}/i/${secret}`;
    const resource = await (await SELF.fetch(`${ORIGIN}/.well-known/oauth-protected-resource/i/${secret}/mcp`)).json();
    expect(resource).toMatchObject({ resource: `${issuer}/mcp`, authorization_servers: [issuer] });
    for (const path of [
      `/.well-known/oauth-authorization-server/i/${secret}`,
      `/i/${secret}/.well-known/oauth-authorization-server`,
      `/.well-known/openid-configuration/i/${secret}`,
      `/i/${secret}/.well-known/openid-configuration`,
    ]) {
      const response = await SELF.fetch(`${ORIGIN}${path}`);
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({ issuer, authorization_endpoint: `${issuer}/oauth/authorize`, token_endpoint: `${ORIGIN}/oauth/token` });
    }
    expect((await SELF.fetch(`${ORIGIN}/.well-known/oauth-authorization-server/i/short`)).status).toBe(404);
    // The ordinary documents are untouched.
    expect(await (await SELF.fetch(`${ORIGIN}/.well-known/oauth-authorization-server`)).json()).toMatchObject({ issuer: ORIGIN, authorization_endpoint: `${ORIGIN}/oauth/authorize` });
  });

  // Every address rmcp, the MCP TypeScript SDK and the Python SDK derive from one of the invite's
  // three addresses or from its issuer (/i/S), inserted before the path or appended to it. Each
  // address's resource document names exactly that address.
  it("answers every client's candidate address with the invite's own documents", async () => {
    const secret = "S".repeat(43);
    const issuer = `${ORIGIN}/i/${secret}`;
    const server = { issuer, authorization_endpoint: `${issuer}/oauth/authorize` };
    const candidates: [string, object][] = SUFFIXES.flatMap((suffix): [string, object][] => {
      const resource = { resource: `${issuer}${suffix}`, authorization_servers: [issuer] };
      return [
        [`/.well-known/oauth-protected-resource/i/${secret}${suffix}`, resource],
        [`/i/${secret}${suffix}/.well-known/oauth-protected-resource`, resource],
        ...["oauth-authorization-server", "openid-configuration"].flatMap((name): [string, object][] => [
          [`/.well-known/${name}/i/${secret}${suffix}`, server],
          [`/i/${secret}${suffix}/.well-known/${name}`, server],
        ]),
      ];
    });
    for (const [path, document] of candidates) {
      const response = await SELF.fetch(`${ORIGIN}${path}`);
      expect(response.status, path).toBe(200);
      expect(await response.json(), path).toMatchObject(document);
    }
    for (const path of [
      `/.well-known/oauth-authorization-server/i/${secret}/other`,
      `/.well-known/openid-configuration/i/${secret}/mcp/x`,
      `/.well-known/oauth-protected-resource/i/${secret}/${CHAT}/mcp`,
      `/i/${secret}/mcp/.well-known/other`,
      `/i/${secret}/${CHAT}/mcp`,
      `/i/${secret}/${CHAT}/.well-known/other`,
    ]) {
      expect((await SELF.fetch(`${ORIGIN}${path}`)).status, path).toBe(404);
    }
  });

  it("sends a client that reached the ordinary issuer with an invite's resource back with an error", async () => {
    const invite = await readyInvite();
    const clientId = await registerClient();
    const { challenge } = await pkce();
    const params = new URLSearchParams({ client_id: clientId, redirect_uri: REDIRECT, response_type: "code", code_challenge: challenge, code_challenge_method: "S256", state: "s", resource: invite.url });
    const response = await SELF.fetch(`${ORIGIN}/oauth/authorize?${params}`, { redirect: "manual", headers: { "CF-Connecting-IP": "203.0.113.1" } });
    expect(response.status).toBe(302);
    expect(new URL(response.headers.get("Location")!).searchParams.get("error")).toBe("invalid_target");
  });
});

describe("the link itself as the MCP address", () => {
  for (const suffix of SUFFIXES) {
    const name = suffix === "" ? "/i/S" : suffix === "/mcp" ? "/i/S/mcp" : "/i/S/CODE";
    it(`connects through ${name}, and the token works at the invite's three addresses only`, async () => {
      const invite = await readyInvite();
      const other = await readyInvite();
      const address = `${ORIGIN}/i/${invite.secret}${suffix}`;
      const otherAddress = `${ORIGIN}/i/${other.secret}${suffix}`;
      const metadataUrl = `${ORIGIN}/.well-known/oauth-protected-resource/i/${invite.secret}${suffix}`;

      const unauthorized = await inviteMcp(invite.secret, null, listTools, address);
      expect(unauthorized.status).toBe(401);
      expect(unauthorized.headers.get("WWW-Authenticate")).toBe(`Bearer resource_metadata="${metadataUrl}"`);
      expect(await (await SELF.fetch(metadataUrl)).json()).toMatchObject({ resource: address, authorization_servers: [`${ORIGIN}/i/${invite.secret}`] });

      // Another invite's address, or the ordinary resource, is refused on the page.
      for (const resource of [otherAddress, `${ORIGIN}/mcp`]) {
        const refused = await openAuthorize(invite.secret, { resource });
        expect(new URL(refused.response.headers.get("Location")!).searchParams.get("error"), resource).toBe("invalid_target");
      }
      const opened = await openAuthorize(invite.secret, { resource: address });
      expect(opened.response.status).toBe(200);
      const code = await codeFrom(opened, invite.secret);
      // ... and at redemption, which spends the code but keeps the invite.
      expect((await redeem(opened, invite.secret, code, { resource: otherAddress })).status).toBe(400);
      const again = await openAuthorize(invite.secret, { resource: address, cookie: opened.cookie! });
      const response = await redeem(again, invite.secret, await codeFrom(again, invite.secret), { resource: address });
      expect(response.status).toBe(200);
      const tokens = (await response.json()) as Tokens;

      for (const at of SUFFIXES.map((one) => `${ORIGIN}/i/${invite.secret}${one}`)) {
        const listed = await inviteMcp(invite.secret, tokens.access_token, listTools, at);
        expect(listed.status, at).toBe(200);
        expect(((await listed.json()) as { result: { tools: unknown[] } }).result.tools.length, at).toBeGreaterThan(0);
      }
      for (const at of [`${ORIGIN}/mcp`, ...SUFFIXES.map((one) => `${ORIGIN}/i/${other.secret}${one}`)]) {
        expect((await inviteMcp(invite.secret, tokens.access_token, listTools, at)).status, at).toBe(401);
      }

      // Refresh names an address of the same invite; another invite's or the ordinary one is refused.
      for (const resource of [otherAddress, `${ORIGIN}/mcp`]) {
        const refused = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: again.clientId, resource });
        expect(((await refused.json()) as { error: string }).error, resource).toBe("invalid_target");
      }
      const refreshed = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: again.clientId, resource: address });
      expect(refreshed.status).toBe(200);
      const fresh = (await refreshed.json()) as Tokens;
      expect((await inviteMcp(invite.secret, fresh.access_token, listTools, address)).status).toBe(200);
      expect((await inviteMcp(invite.secret, fresh.access_token, listTools, `${ORIGIN}/mcp`)).status).toBe(401);

      // Once used, the address answers a call without a token exactly as /i/S/mcp does.
      const used = await inviteMcp(invite.secret, null, listTools, address);
      const plain = await inviteMcp(invite.secret, null, listTools);
      expect([used.status, await used.json()]).toEqual([plain.status, await plain.json()]);
    });
  }

  it("shows browsers, link previews and HEAD the page, and uses nothing up", async () => {
    const invite = await readyInvite();
    const browserLike: RequestInit[] = [
      { headers: { Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" } },
      { headers: { Accept: "*/*" } },
      {},
      { headers: { Accept: "text/html, text/event-stream" } },
      { method: "HEAD" },
    ];
    for (const suffix of ["", `/${CHAT}`]) {
      for (const init of browserLike) {
        const response = await SELF.fetch(`${ORIGIN}/i/${invite.secret}${suffix}`, init);
        expect(response.status, JSON.stringify(init)).toBe(200);
        expect(response.headers.get("Content-Type")).toContain("text/html");
      }
      // An AI app's event stream GET, discovery GET and DELETE are MCP: refused as /mcp refuses them.
      const discovery = { headers: { Accept: "*/*", "MCP-Protocol-Version": "2025-06-18" } };
      for (const init of [{ headers: { Accept: "text/event-stream" } }, discovery, { method: "DELETE" }]) {
        const response = await SELF.fetch(`${ORIGIN}/i/${invite.secret}${suffix}`, init);
        expect(response.status, JSON.stringify(init)).toBe(405);
        expect(response.headers.get("Allow")).toBe("POST");
      }
    }
    expect(await (await appFetch("/v1/mcp/invites", invite.token)).json()).toEqual([expect.objectContaining({ invite_id: invite.invite_id })]);
    const opened = await openAuthorize(invite.secret);
    expect((await redeem(opened, invite.secret, await codeFrom(opened, invite.secret))).status).toBe(200);
  });
});

describe("ordinary flow beside invites", () => {
  it("does not take an invite's token at /mcp, nor an ordinary token at an invite", async () => {
    const one = host();
    const { tokens } = await connect(accounts, [one]);
    const invite = await readyInvite();
    expect((await inviteMcp(invite.secret, tokens.access_token, listTools)).status).toBe(401);
    expect((await inviteMcp(invite.secret, tokens.access_token, listTools, `${ORIGIN}/i/${invite.secret}`)).status).toBe(401);
  });
  it("still connects through /mcp", async () => {
    const one = host();
    const { tokens } = await connect(accounts, [one]);
    const result = await callTool(tokens.access_token, "list_agents");
    expect(result.isError).toBeUndefined();
  });
});

async function dumpAll<T extends Rpc.DurableObjectBranded>(namespace: DurableObjectNamespace<T>): Promise<string[]> {
  const dumps: string[] = [];
  for (const id of await listDurableObjectIds(namespace)) {
    dumps.push(
      await runInDurableObject(namespace.get(id), async (_, state) => {
        const tables = state.storage.sql
          .exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE '\\_cf\\_%' ESCAPE '\\' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'")
          .toArray()
          .map(({ name }) => ({ name, rows: state.storage.sql.exec(`SELECT * FROM "${name}"`).toArray() }));
        return JSON.stringify({ tables, kv: [...(await state.storage.list()).entries()] });
      }),
    );
  }
  return dumps;
}

describe("invite secrets", () => {
  it("are neither stored nor logged", async () => {
    const logged: string[] = [];
    vi.spyOn(console, "log").mockImplementation((...args: unknown[]) => void logged.push(args.map(String).join(" ")));
    const invite = await readyInvite();
    const pending = await readyInvite();
    await SELF.fetch(`${ORIGIN}/i/${pending.secret}`);
    // The chat code travels in the link, the page, the resource and every call: it stays out of
    // storage, logs and every error.
    const address = `${ORIGIN}/i/${invite.secret}/${CHAT}`;
    expect(await (await SELF.fetch(address)).text()).toContain(CHAT);
    const unauthorized = await inviteMcp(invite.secret, null, listTools, address);
    expect(await unauthorized.text()).not.toContain(CHAT);
    const refused = await openAuthorize(pending.secret, { resource: address });
    expect(refused.response.headers.get("Location")).not.toContain(CHAT);
    const opened = await openAuthorize(invite.secret, { resource: address });
    const code = await codeFrom(opened, invite.secret);
    const mismatch = await redeem(opened, invite.secret, code, { resource: `${ORIGIN}/i/${pending.secret}/${CHAT}` });
    expect(await mismatch.text()).not.toContain(CHAT);
    const again = await openAuthorize(invite.secret, { resource: address, cookie: opened.cookie! });
    const tokens = (await (await redeem(again, invite.secret, await codeFrom(again, invite.secret), { resource: address })).json()) as Tokens;
    expect((await inviteMcp(invite.secret, tokens.access_token, listTools, address)).status).toBe(200);
    expect((await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: again.clientId, resource: address })).status).toBe(200);
    const browser = opened.cookie!.split("=")[1]!;
    const forbidden = [invite.secret, pending.secret, code, browser, tokens.access_token, tokens.refresh_token, CHAT];

    expect(logged.some((line) => line.includes('"/i"'))).toBe(true);
    for (const line of logged) for (const secret of forbidden) expect(line).not.toContain(secret);
    const dumps = [...(await dumpAll(env.ACCOUNTS)), ...(await dumpAll(env.REQUESTS)), ...(await dumpAll(env.INVITES))];
    expect(dumps.some((dump) => dump.includes(pending.invite_id))).toBe(true);
    for (const dump of dumps) for (const secret of forbidden) expect(dump).not.toContain(secret);
  });
});
