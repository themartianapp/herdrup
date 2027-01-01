import { SELF, env, listDurableObjectIds, runDurableObjectAlarm } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { redirectMatches, validRedirectUri } from "../src/clients";
import {
  ORIGIN,
  REDIRECT,
  appFetch,
  approve,
  authorizeUrl,
  connect,
  continueToCode,
  fakeHost,
  installDoubles,
  mcp,
  pkce,
  redeemCode,
  registerClient,
  startAuthorization,
  tokenRequest,
  type MockAccounts,
  type MockRelay,
} from "./helpers";

let relay: MockRelay;
let accounts: MockAccounts;

beforeEach(() => {
  ({ relay, accounts } = installDoubles());
});

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
});

const ping = { jsonrpc: "2.0", id: 1, method: "ping" };
const idle = () => relay.add(fakeHost(() => ({ result: { type: "agent_list", agents: [] } })));

function register(body: Record<string, unknown>): Promise<Response> {
  return SELF.fetch(`${ORIGIN}/oauth/register`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
}

describe("metadata", () => {
  it("serves the protected resource metadata at both well-known paths", async () => {
    for (const path of ["/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"]) {
      const response = await SELF.fetch(`${ORIGIN}${path}`);
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({ resource: `${ORIGIN}/mcp`, authorization_servers: [ORIGIN] });
    }
  });

  it("serves the authorization server metadata", async () => {
    const response = await SELF.fetch(`${ORIGIN}/.well-known/oauth-authorization-server`);
    expect(await response.json()).toMatchObject({
      issuer: ORIGIN,
      authorization_endpoint: `${ORIGIN}/oauth/authorize`,
      token_endpoint: `${ORIGIN}/oauth/token`,
      registration_endpoint: `${ORIGIN}/oauth/register`,
      code_challenge_methods_supported: ["S256"],
      token_endpoint_auth_methods_supported: ["none"],
      client_id_metadata_document_supported: true,
    });
  });
});

describe("dynamic client registration", () => {
  it("accepts public clients with https, loopback and private-use redirects", async () => {
    const response = await register({
      client_name: "Claude",
      redirect_uris: [REDIRECT, "http://127.0.0.1:33418/callback", "com.example.app:/oauth"],
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      token_endpoint_auth_method: "none",
    });
    expect(response.status).toBe(201);
    const body = (await response.json()) as Record<string, unknown>;
    expect(body).toMatchObject({ client_name: "Claude", token_endpoint_auth_method: "none" });
    expect(String(body.client_id).startsWith("c1.")).toBe(true);
  });

  it("issues client_ids that outlive the seal key current at registration", async () => {
    const bindings = env as unknown as Record<string, string>;
    const saved = { keys: bindings.MCP_SEAL_KEYS!, kid: bindings.MCP_SEAL_KID! };
    const clientId = await registerClient();
    try {
      // Rotate twice: the key that was current at registration is gone.
      bindings.MCP_SEAL_KEYS = JSON.stringify({ k2: "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8" });
      bindings.MCP_SEAL_KID = "k2";
      const host = idle();
      accounts.tokens.set("app-a", crypto.randomUUID());
      const pending = await startAuthorization(clientId);
      expect((await approve(pending, "app-a", [host])).status).toBe(200);
      expect((await redeemCode(pending, await continueToCode(pending))).status).toBe(200);
    } finally {
      bindings.MCP_SEAL_KEYS = saved.keys;
      bindings.MCP_SEAL_KID = saved.kid;
    }
  });

  it("has its own per-IP budget, apart from the token endpoint", async () => {
    const ip = { "Content-Type": "application/json", "CF-Connecting-IP": "192.0.2.44" };
    const body = JSON.stringify({ redirect_uris: [REDIRECT] });
    for (let i = 0; i < 300; i++) {
      const response = await SELF.fetch(`${ORIGIN}/oauth/register`, { method: "POST", headers: ip, body });
      expect(response.status).toBe(201);
    }
    const limited = await SELF.fetch(`${ORIGIN}/oauth/register`, { method: "POST", headers: ip, body });
    expect(limited.status).toBe(429);
    expect(limited.headers.get("Retry-After")).toBe("60");
    expect(await limited.json()).toMatchObject({ error: "temporarily_unavailable" });
  });

  it.each([
    ["no redirect", { redirect_uris: [] }, "invalid_redirect_uri"],
    ["plain http", { redirect_uris: ["http://claude.ai/cb"] }, "invalid_redirect_uri"],
    ["a fragment", { redirect_uris: ["https://claude.ai/cb#x"] }, "invalid_redirect_uri"],
    ["credentials", { redirect_uris: ["https://u:p@claude.ai/cb"] }, "invalid_redirect_uri"],
    ["javascript", { redirect_uris: ["javascript:alert(1)"] }, "invalid_redirect_uri"],
    ["eleven redirects", { redirect_uris: Array.from({ length: 11 }, (_, i) => `https://claude.ai/${i}`) }, "invalid_redirect_uri"],
    ["a client secret", { redirect_uris: [REDIRECT], token_endpoint_auth_method: "client_secret_basic" }, "invalid_client_metadata"],
    ["implicit grant", { redirect_uris: [REDIRECT], grant_types: ["implicit"] }, "invalid_client_metadata"],
    ["token response", { redirect_uris: [REDIRECT], response_types: ["token"] }, "invalid_client_metadata"],
  ])("refuses %s", async (_, body, error) => {
    const response = await register(body);
    expect(response.status).toBe(400);
    expect(await response.json()).toMatchObject({ error });
  });

  it("refuses a body that is not JSON", async () => {
    const response = await SELF.fetch(`${ORIGIN}/oauth/register`, { method: "POST", body: "nope" });
    expect(response.status).toBe(400);
  });
});

describe("redirect URI matching", () => {
  it("matches exactly, except the port of a loopback http redirect", () => {
    expect(redirectMatches([REDIRECT], REDIRECT)).toBe(true);
    expect(redirectMatches([REDIRECT], `${REDIRECT}/`)).toBe(false);
    expect(redirectMatches([REDIRECT], `${REDIRECT}?x=1`)).toBe(false);
    expect(redirectMatches([REDIRECT], REDIRECT.toUpperCase())).toBe(false);
    expect(redirectMatches(["https://claude.ai:443/api/mcp/auth_callback"], "https://claude.ai:8443/api/mcp/auth_callback")).toBe(false);
    expect(redirectMatches(["http://127.0.0.1:3000/cb"], "http://127.0.0.1:51234/cb")).toBe(true);
    expect(redirectMatches(["http://127.0.0.1/cb"], "http://127.0.0.1:51234/cb")).toBe(true);
    expect(redirectMatches(["http://[::1]:3000/cb"], "http://[::1]:4000/cb")).toBe(true);
    expect(redirectMatches(["http://127.0.0.1:3000/cb"], "http://127.0.0.1:51234/other")).toBe(false);
    expect(redirectMatches(["http://127.0.0.1:3000/cb"], "http://localhost:3000/cb")).toBe(false);
    expect(validRedirectUri("http://192.168.1.2/cb")).toBe(false);
  });

  it("starts an authorization only for a registered redirect", async () => {
    const clientId = await registerClient(["http://127.0.0.1:3000/cb"]);
    const pending = await startAuthorization(clientId, "http://127.0.0.1:61000/cb");
    expect(pending.html).toContain("127.0.0.1:61000");
    for (const redirectUri of ["http://127.0.0.1:61000/cb/", "http://localhost:3000/cb", "https://evil.example/cb"]) {
      const { challenge } = await pkce();
      const response = await SELF.fetch(
        authorizeUrl({ client_id: clientId, redirect_uri: redirectUri, response_type: "code", code_challenge: challenge, code_challenge_method: "S256" }),
        { redirect: "manual" },
      );
      expect(response.status).toBe(400);
      expect(response.headers.get("Location")).toBeNull();
    }
  });
});

describe("authorize errors", () => {
  it("never redirects before the client and redirect URI are validated", async () => {
    const clientId = await registerClient();
    const cases: Record<string, string>[] = [
      {},
      { client_id: "garbage", redirect_uri: REDIRECT },
      { client_id: clientId },
      { client_id: clientId, redirect_uri: "https://evil.example/cb" },
      { client_id: clientId.slice(0, -2) + "AA", redirect_uri: REDIRECT },
    ];
    for (const params of cases) {
      const response = await SELF.fetch(authorizeUrl({ response_type: "code", ...params }), { redirect: "manual" });
      expect(response.status).toBe(400);
      expect(response.headers.get("Location")).toBeNull();
      expect(response.headers.get("Content-Type")).toContain("text/html");
      expect(response.headers.get("Content-Security-Policy")).toContain("default-src 'none'");
    }
  });

  it("redirects later errors to the validated redirect URI with state and iss", async () => {
    const clientId = await registerClient();
    const { challenge } = await pkce();
    const base = { client_id: clientId, redirect_uri: REDIRECT, state: "s1" };
    const cases: [Record<string, string>, string][] = [
      [{ response_type: "token", code_challenge: challenge, code_challenge_method: "S256" }, "unsupported_response_type"],
      [{ response_type: "code" }, "invalid_request"],
      [{ response_type: "code", code_challenge: challenge, code_challenge_method: "plain" }, "invalid_request"],
      [{ response_type: "code", code_challenge: challenge, code_challenge_method: "S256", resource: "https://other.example/mcp" }, "invalid_target"],
    ];
    for (const [params, error] of cases) {
      const response = await SELF.fetch(authorizeUrl({ ...base, ...params }), { redirect: "manual" });
      expect(response.status).toBe(302);
      const location = new URL(response.headers.get("Location")!);
      expect(location.origin + location.pathname).toBe(REDIRECT);
      expect(Object.fromEntries(location.searchParams)).toEqual({ error, state: "s1", iss: ORIGIN });
    }
  });
});

describe("client ID metadata documents", () => {
  const documentUrl = "https://app.example.com/oauth/client.json";

  it("uses a document whose client_id is its own URL", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json({ client_id: documentUrl, client_name: "Example", redirect_uris: [REDIRECT] }));
    const pending = await startAuthorization(documentUrl);
    expect(pending.html).toContain("Example");
    expect(fetchSpy).toHaveBeenCalledWith(documentUrl, expect.objectContaining({ redirect: "manual" }));
  });

  it("rejects a document that names another client_id", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json({ client_id: "https://other.example.com/client.json", redirect_uris: [REDIRECT] }));
    const { challenge } = await pkce();
    const response = await SELF.fetch(
      authorizeUrl({ client_id: documentUrl, redirect_uri: REDIRECT, response_type: "code", code_challenge: challenge, code_challenge_method: "S256" }),
      { redirect: "manual" },
    );
    expect(response.status).toBe(400);
    expect(response.headers.get("Location")).toBeNull();
  });

  it("does not fetch internal or redirected documents", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(async () => new Response(null, { status: 302, headers: { Location: "https://x.example/" } }));
    for (const clientId of ["https://localhost/c.json", "https://127.0.0.1/c.json", "https://app.example.com/", "https://app.example.com:8443/c.json"]) {
      const response = await SELF.fetch(authorizeUrl({ client_id: clientId, redirect_uri: REDIRECT, response_type: "code" }), { redirect: "manual" });
      expect(response.status).toBe(400);
    }
    expect(fetchSpy).not.toHaveBeenCalled();
    const response = await SELF.fetch(authorizeUrl({ client_id: documentUrl, redirect_uri: REDIRECT, response_type: "code" }), { redirect: "manual" });
    expect(response.status).toBe(400);
    expect(fetchSpy).toHaveBeenCalledTimes(1);
  });
});

describe("the authorization flow", () => {
  it("issues tokens after approval in the app, with PKCE S256", async () => {
    const host = idle();
    accounts.tokens.set("app-a", crypto.randomUUID());
    const pending = await startAuthorization(await registerClient());
    expect(pending.html).toMatch(/herdrup:\/\/mcp-connect\?gateway=[^"&]+&amp;request=/);
    expect(pending.cookie.startsWith(`__Host-mcp_${pending.rid}=`)).toBe(true);

    // The message for the owner of someone else's agents: its link opens this same request.
    const message = /<pre [^>]*id="message">([^<]*)<\/pre>/.exec(pending.html)![1]!;
    expect(message).toContain(/class="code">([^<]+)</.exec(pending.html)![1]!);
    const link = /https:\S+/.exec(message)![0];
    const owner = await SELF.fetch(link);
    expect(owner.status).toBe(200);
    const ownerHtml = await owner.text();
    expect(ownerHtml).toContain(`herdrup://mcp-connect?gateway=${encodeURIComponent(ORIGIN)}&amp;request=${pending.rid}"`);
    expect(ownerHtml).not.toContain("Claude");

    const status = (cookie?: string) =>
      SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/status`, { headers: cookie === undefined ? {} : { Cookie: cookie } }).then((r) => r.json());
    expect(await status(pending.cookie)).toEqual({ status: "pending" });
    expect(await status()).toEqual({ status: "forbidden" });
    expect(await status(`__Host-mcp_${pending.rid}=wrong`)).toEqual({ status: "forbidden" });

    const early = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/continue`, { redirect: "manual", headers: { Cookie: pending.cookie } });
    expect(early.status).toBe(200);
    expect(early.headers.get("Location")).toBeNull();

    expect((await approve(pending, "app-a", [host])).status).toBe(200);
    expect(await status(pending.cookie)).toEqual({ status: "approved" });
    const stolen = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/continue`, { redirect: "manual" });
    expect(stolen.status).toBe(403);

    const code = await continueToCode(pending);
    const response = await redeemCode(pending, code);
    expect(response.status).toBe(200);
    expect(response.headers.get("Cache-Control")).toContain("no-store");
    const tokens = (await response.json()) as Record<string, unknown>;
    expect(tokens).toMatchObject({ token_type: "Bearer", expires_in: 3600 });
    expect((await mcp(String(tokens.access_token), ping)).status).toBe(200);
  });

  it("shows the owner's page for any well-formed id alike, and nothing for another", async () => {
    const pending = await startAuthorization(await registerClient());
    const html = async (rid: string) => {
      const response = await SELF.fetch(`${ORIGIN}/approve/${rid}`);
      return { status: response.status, body: (await response.text()).replaceAll(rid, "R").replace(/nonce="[^"]+"/g, "") };
    };
    const real = await html(pending.rid);
    expect(real.status).toBe(200);
    expect(await html("A".repeat(22))).toEqual(real);
    expect((await html("%22%3E%3Cscript%3E")).status).toBe(404);
  });

  it("refuses a wrong code_verifier, and the code is spent", async () => {
    const host = idle();
    accounts.tokens.set("app-a", crypto.randomUUID());
    const pending = await startAuthorization(await registerClient());
    await approve(pending, "app-a", [host]);
    const code = await continueToCode(pending);
    const { verifier } = await pkce();
    const wrong = await redeemCode(pending, code, { code_verifier: verifier });
    expect(wrong.status).toBe(400);
    expect(await wrong.json()).toMatchObject({ error: "invalid_grant" });
    expect((await redeemCode(pending, code)).status).toBe(400);
  });

  it.each([
    ["client_id", (clientId: string) => ({ client_id: clientId })],
    ["redirect_uri", () => ({ redirect_uri: "https://claude.ai/other" })],
    ["resource", () => ({ resource: "https://other.example/mcp" })],
    ["missing verifier", () => ({ code_verifier: "" })],
  ])("refuses a code redeemed with another %s", async (_, override) => {
    const host = idle();
    accounts.tokens.set("app-a", crypto.randomUUID());
    const pending = await startAuthorization(await registerClient());
    await approve(pending, "app-a", [host]);
    const code = await continueToCode(pending);
    const response = await redeemCode(pending, code, override(await registerClient()));
    expect(response.status).toBe(400);
    expect(await response.json()).toMatchObject({ error: "invalid_grant" });
  });

  it("uses a code once", async () => {
    const host = idle();
    accounts.tokens.set("app-a", crypto.randomUUID());
    const pending = await startAuthorization(await registerClient());
    await approve(pending, "app-a", [host]);
    const code = await continueToCode(pending);
    expect((await redeemCode(pending, code)).status).toBe(200);
    const again = await redeemCode(pending, code);
    expect(again.status).toBe(400);
    expect(await again.json()).toMatchObject({ error: "invalid_grant" });
  });

  it("expires a code after 60 seconds", async () => {
    const host = idle();
    accounts.tokens.set("app-a", crypto.randomUUID());
    const pending = await startAuthorization(await registerClient());
    await approve(pending, "app-a", [host]);
    const code = await continueToCode(pending);
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(Date.now() + 61_000);
    const response = await redeemCode(pending, code);
    expect(response.status).toBe(400);
    expect(await response.json()).toMatchObject({ error: "invalid_grant" });
  });

  it("redirects a denied request with access_denied", async () => {
    accounts.tokens.set("app-a", crypto.randomUUID());
    const pending = await startAuthorization(await registerClient());
    expect((await appFetch(`/v1/mcp/requests/${pending.rid}/deny`, "app-a", { method: "POST" })).status).toBe(200);
    const response = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/continue`, { redirect: "manual", headers: { Cookie: pending.cookie } });
    expect(response.status).toBe(302);
    const location = new URL(response.headers.get("Location")!);
    expect(location.searchParams.get("error")).toBe("access_denied");
    expect(location.searchParams.get("state")).toBe("st-123");
  });

  it("expires a pending request after 15 minutes", async () => {
    const host = idle();
    accounts.tokens.set("app-a", crypto.randomUUID());
    const pending = await startAuthorization(await registerClient());
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(Date.now() + 15 * 60_000 + 1);
    const status = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/status`, { headers: { Cookie: pending.cookie } });
    expect(await status.json()).toEqual({ status: "expired" });
    expect((await appFetch(`/v1/mcp/requests/${pending.rid}`, "app-a")).status).toBe(404);
    expect((await approve(pending, "app-a", [host])).status).toBe(409);
    const continued = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/continue`, { redirect: "manual", headers: { Cookie: pending.cookie } });
    expect(continued.status).toBe(410);
  });

  it("erases an expired request when its alarm fires", async () => {
    accounts.tokens.set("app-a", crypto.randomUUID());
    const pending = await startAuthorization(await registerClient());
    const id = env.REQUESTS.idFromName(pending.rid);
    expect((await listDurableObjectIds(env.REQUESTS)).some((other) => other.equals(id))).toBe(true);
    expect(await runDurableObjectAlarm(env.REQUESTS.get(id))).toBe(true);
    expect((await appFetch(`/v1/mcp/requests/${pending.rid}`, "app-a")).status).toBe(404);
  });
});

describe("refresh tokens", () => {
  it("rotates, and reuse of a spent refresh token revokes the connection", async () => {
    const host = idle();
    const { tokens, pending } = await connect(accounts, [host]);
    const refresh = (token: string, clientId = pending.clientId) => tokenRequest({ grant_type: "refresh_token", refresh_token: token, client_id: clientId });

    const first = await refresh(tokens.refresh_token);
    expect(first.status).toBe(200);
    const rotated = (await first.json()) as { access_token: string; refresh_token: string };
    expect(rotated.refresh_token).not.toBe(tokens.refresh_token);
    expect((await mcp(rotated.access_token, ping)).status).toBe(200);

    const second = await refresh(rotated.refresh_token);
    expect(second.status).toBe(200);
    const latest = (await second.json()) as { access_token: string; refresh_token: string };

    const reuse = await refresh(tokens.refresh_token);
    expect(reuse.status).toBe(400);
    expect(await reuse.json()).toMatchObject({ error: "invalid_grant" });
    expect((await refresh(latest.refresh_token)).status).toBe(400);
    expect((await mcp(latest.access_token, ping)).status).toBe(401);
  });

  it("refuses another client's refresh without revoking", async () => {
    const host = idle();
    const { tokens, pending } = await connect(accounts, [host]);
    const other = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: await registerClient() });
    expect(other.status).toBe(400);
    const own = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: pending.clientId });
    expect(own.status).toBe(200);
  });

  it("requires the client_id, without spending the refresh token", async () => {
    const host = idle();
    const { tokens, pending } = await connect(accounts, [host]);
    const missing = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token });
    expect(missing.status).toBe(400);
    expect(await missing.json()).toMatchObject({ error: "invalid_request" });
    const other = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: await registerClient() });
    expect(await other.json()).toMatchObject({ error: "invalid_grant" });
    const own = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: pending.clientId });
    expect(own.status).toBe(200);
    const rotated = (await own.json()) as { refresh_token: string };
    // The rotated token stays bound to the same client.
    const stolen = await tokenRequest({ grant_type: "refresh_token", refresh_token: rotated.refresh_token, client_id: await registerClient() });
    expect(await stolen.json()).toMatchObject({ error: "invalid_grant" });
    expect((await tokenRequest({ grant_type: "refresh_token", refresh_token: rotated.refresh_token, client_id: pending.clientId })).status).toBe(200);
  });

  it("limits each connection, not the IP every user of one AI app shares", async () => {
    const host = idle();
    const a = await connect(accounts, [host]);
    const b = await connect(accounts, [host]);
    const stranger = await registerClient();
    for (let i = 0; i < 10; i++) {
      const response = await tokenRequest({ grant_type: "refresh_token", refresh_token: a.tokens.refresh_token, client_id: stranger });
      expect(response.status).toBe(400);
    }
    const limited = await tokenRequest({ grant_type: "refresh_token", refresh_token: a.tokens.refresh_token, client_id: a.pending.clientId });
    expect(limited.status).toBe(429);
    expect(limited.headers.get("Retry-After")).toBe("60");
    expect(await limited.json()).toMatchObject({ error: "temporarily_unavailable" });
    // Same IP, another connection: unaffected.
    expect((await tokenRequest({ grant_type: "refresh_token", refresh_token: b.tokens.refresh_token, client_id: b.pending.clientId })).status).toBe(200);
  });

  it("refuses an access token as a refresh token", async () => {
    const host = idle();
    const { tokens } = await connect(accounts, [host]);
    const response = await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.access_token });
    expect(response.status).toBe(400);
  });
});

describe("revocation", () => {
  it("revokes the connection of an access or refresh token, and answers 200 to anything", async () => {
    const host = idle();
    const { tokens } = await connect(accounts, [host]);
    const revoke = (token: string) =>
      SELF.fetch(`${ORIGIN}/oauth/revoke`, { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" }, body: new URLSearchParams({ token }).toString() });
    expect((await revoke("garbage")).status).toBe(200);
    expect((await mcp(tokens.access_token, ping)).status).toBe(200);
    expect((await revoke(tokens.refresh_token)).status).toBe(200);
    expect((await mcp(tokens.access_token, ping)).status).toBe(401);
    expect((await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token })).status).toBe(400);
  });
});
