import { SELF, env, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  ORIGIN,
  appFetch,
  approve,
  connect,
  continueToCode,
  fakeHost,
  humanCodeOf,
  installDoubles,
  machineFor,
  mcp,
  redeemCode,
  registerClient,
  startAuthorization,
  tokenRequest,
  type MockAccounts,
  type MockRelay,
} from "./helpers";

import type { McpAccount } from "../src/accounts";

const APP = "https://guest.herdrup.app";
const ping = { jsonrpc: "2.0", id: 1, method: "ping" };

let relay: MockRelay;
let accounts: MockAccounts;
/** Durable Object storage outlives a test, so every test has its own accounts. */
let accountA: string;

beforeEach(() => {
  ({ relay, accounts } = installDoubles());
  accountA = `acct-a-${crypto.randomUUID()}`;
  accounts.tokens.set("app-a", accountA);
  accounts.tokens.set("app-b", `acct-b-${crypto.randomUUID()}`);
});

afterEach(() => {
  vi.restoreAllMocks();
});

const idle = () => relay.add(fakeHost(() => ({ result: { type: "agent_list", agents: [] } })));

describe("pending requests", () => {
  it("require the account bearer", async () => {
    const pending = await startAuthorization(await registerClient());
    const path = `/v1/mcp/requests/${pending.rid}`;
    expect((await SELF.fetch(`${ORIGIN}${path}`)).status).toBe(401);
    expect((await appFetch(path, "not-a-token")).status).toBe(401);
    expect((await approve(pending, "not-a-token", [idle()])).status).toBe(401);
    expect((await appFetch(`${path}/deny`, "not-a-token", { method: "POST" })).status).toBe(401);
    const status = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/status`, { headers: { Cookie: pending.cookie } });
    expect(await status.json()).toEqual({ status: "pending" });
  });

  it("answer 503 when the account service fails, without approving", async () => {
    const pending = await startAuthorization(await registerClient());
    vi.spyOn(accounts, "fetch").mockResolvedValue(new Response("down", { status: 500 }));
    expect((await approve(pending, "app-a", [idle()])).status).toBe(503);
  });

  it("shows the request the browser shows", async () => {
    const pending = await startAuthorization(await registerClient(undefined, "Claude Desktop"));
    const response = await appFetch(`/v1/mcp/requests/${pending.rid}`, "app-a");
    expect(response.status).toBe(200);
    const view = (await response.json()) as Record<string, unknown>;
    expect(view.client_name).toBe("Claude Desktop");
    expect(view.redirect_host).toBe("claude.ai");
    // The human code is the owner's proof of seeing the page: the app never gets it.
    expect(Object.keys(view).sort()).toEqual(["client_name", "device_pub", "expires_ms", "redirect_host"]);
    expect(JSON.stringify(view)).not.toContain(humanCodeOf(pending));
    expect(view.device_pub).toMatch(/^[A-Za-z0-9_-]{43}$/);
    expect((await appFetch(`/v1/mcp/requests/${"A".repeat(22)}`, "app-a")).status).toBe(404);
  });

  it("bind the connection to the approving account", async () => {
    const host = idle();
    const { tokens } = await connect(accounts, [host], accountA);
    const mine = (await (await appFetch("/v1/mcp/connections", "app-a")).json()) as { cid: string; label: string; client_name: string; machines: { host_id: string }[] }[];
    expect(mine).toHaveLength(1);
    expect(mine[0]).toMatchObject({ label: "Claude on Mac", client_name: "Claude", machines: [{ host_id: host.hostId, agent_count: 2 }] });
    expect(await (await appFetch("/v1/mcp/connections", "app-b")).json()).toEqual([]);
    // Another account cannot remove it.
    expect((await appFetch(`/v1/mcp/connections/${mine[0]!.cid}`, "app-b", { method: "DELETE" })).status).toBe(404);
    expect((await mcp(tokens.access_token, ping)).status).toBe(200);
  });

  it("can be decided once", async () => {
    const host = idle();
    const pending = await startAuthorization(await registerClient());
    expect((await approve(pending, "app-a", [host])).status).toBe(200);
    expect((await approve(pending, "app-b", [host])).status).toBe(409);
    expect((await appFetch(`/v1/mcp/requests/${pending.rid}/deny`, "app-b", { method: "POST" })).status).toBe(409);
    expect((await appFetch(`/v1/mcp/requests/${pending.rid}`, "app-a")).status).toBe(404);
    const code = await continueToCode(pending);
    expect((await redeemCode(pending, code)).status).toBe(200);
    expect(await (await appFetch("/v1/mcp/connections", "app-b")).json()).toEqual([]);
  });

  it.each([
    ["no label", (machine: Record<string, unknown>) => ({ label: "", machines: [machine] })],
    ["no machines", () => ({ label: "x", machines: [] })],
    ["seventeen machines", (machine: Record<string, unknown>) => ({ label: "x", machines: Array.from({ length: 17 }, () => machine) })],
    ["a duplicate host", (machine: Record<string, unknown>) => ({ label: "x", machines: [machine, machine] })],
    ["a short node key", (machine: Record<string, unknown>) => ({ label: "x", machines: [{ ...machine, node_pub: "AAAA" }] })],
    ["another relay", (machine: Record<string, unknown>) => ({ label: "x", machines: [{ ...machine, relay_url: "https://evil.example" }] })],
    ["a bad host id", (machine: Record<string, unknown>) => ({ label: "x", machines: [{ ...machine, host_id: "../x" }] })],
    ["a bad grant id", (machine: Record<string, unknown>) => ({ label: "x", machines: [{ ...machine, grant_id: "g" }] })],
    ["no agents", (machine: Record<string, unknown>) => ({ label: "x", machines: [{ ...machine, agent_count: 0 }] })],
    ["a long label", (machine: Record<string, unknown>) => ({ label: "x".repeat(65), machines: [machine] })],
    ["no code", (machine: Record<string, unknown>) => ({ label: "x", machines: [machine], code: undefined })],
    ["a code that cannot be one", (machine: Record<string, unknown>) => ({ label: "x", machines: [machine], code: "0O1I0O1I" })],
  ])("refuse an approval with %s", async (_, body) => {
    const pending = await startAuthorization(await registerClient());
    const response = await appFetch(`/v1/mcp/requests/${pending.rid}/approve`, "app-a", {
      method: "POST",
      body: JSON.stringify({ code: humanCodeOf(pending), ...body(machineFor(idle())) }),
    });
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_body" });
    expect((await appFetch(`/v1/mcp/requests/${pending.rid}`, "app-a")).status).toBe(200);
  });
});

describe("the human code", () => {
  // Someone who starts an authorization and sends its herdrup:// link to the owner must not get
  // a connection by the owner tapping approve: only the person looking at the page knows the code.
  it("is required to approve, and typed loosely", async () => {
    const host = idle();
    const pending = await startAuthorization(await registerClient());
    const code = humanCodeOf(pending);
    const wrong = code === "AAAAAAAA" ? "BBBBBBBB" : "AAAAAAAA";
    const refused = await approve(pending, "app-a", [host], "Claude", wrong);
    expect(refused.status).toBe(403);
    expect(await refused.json()).toEqual({ error: "wrong_code", attempts_left: 4 });
    const status = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/status`, { headers: { Cookie: pending.cookie } });
    expect(await status.json()).toEqual({ status: "pending" });

    const typed = `${code.slice(0, 4).toLowerCase()} - ${code.slice(4)}`;
    expect((await approve(pending, "app-a", [host], "Claude", typed)).status).toBe(200);
    expect((await redeemCode(pending, await continueToCode(pending))).status).toBe(200);
  });

  it("denies the request after five wrong codes", async () => {
    const host = idle();
    const pending = await startAuthorization(await registerClient());
    const code = humanCodeOf(pending);
    const wrong = code === "AAAAAAAA" ? "BBBBBBBB" : "AAAAAAAA";
    for (const left of [4, 3, 2, 1, 0]) {
      const response = await approve(pending, "app-a", [host], "Claude", wrong);
      expect(response.status).toBe(403);
      expect(await response.json()).toEqual({ error: "wrong_code", attempts_left: left });
    }
    expect((await approve(pending, "app-a", [host], "Claude", code)).status).toBe(409);
    const continued = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/continue`, { redirect: "manual", headers: { Cookie: pending.cookie } });
    expect(new URL(continued.headers.get("Location")!).searchParams.get("error")).toBe("access_denied");
  });
});

interface Listed {
  cid: string;
  label: string;
  machines: { grant_id: string }[];
  ended_ms: number | null;
  end_reason: string | null;
}

const MAX_CONNECTIONS = 50;

const runInAccount = (body: (account: McpAccount, state: DurableObjectState) => Promise<void>) =>
  runInDurableObject(env.ACCOUNTS.get(env.ACCOUNTS.idFromName(accountA)), body);

const listed = async (token = "app-a"): Promise<Listed[]> => (await (await appFetch("/v1/mcp/connections", token)).json()) as Listed[];

describe("connections that end outside the app", () => {
  // The app created a herdr grant for every approval; each of these paths must leave it a row
  // to revoke the grant from, until the app deletes it.
  it("keep a connection the client revoked, ended, until the app deletes it", async () => {
    const host = idle();
    const { tokens } = await connect(accounts, [host], accountA);
    const revoke = await SELF.fetch(`${ORIGIN}/oauth/revoke`, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ token: tokens.refresh_token }).toString(),
    });
    expect(revoke.status).toBe(200);
    expect((await mcp(tokens.access_token, ping)).status).toBe(401);
    const [connection] = await listed();
    expect(connection).toMatchObject({ end_reason: "revoked_by_client", machines: [{ grant_id: expect.any(String) }] });
    expect(connection!.ended_ms).toEqual(expect.any(Number));
    expect((await appFetch(`/v1/mcp/connections/${connection!.cid}`, "app-a", { method: "DELETE" })).status).toBe(200);
    expect(await listed()).toEqual([]);
  });

  it("keep a connection whose refresh token was reused, ended", async () => {
    const host = idle();
    const { tokens, pending } = await connect(accounts, [host], accountA);
    const refresh = () => tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: pending.clientId });
    expect((await refresh()).status).toBe(200);
    expect((await refresh()).status).toBe(400);
    expect(await listed()).toMatchObject([{ end_reason: "refresh_reused" }]);
  });

  it("record an approval whose code redemption failed", async () => {
    const host = idle();
    const pending = await startAuthorization(await registerClient());
    expect((await approve(pending, "app-a", [host])).status).toBe(200);
    const code = await continueToCode(pending);
    expect((await redeemCode(pending, code, { redirect_uri: "https://claude.ai/other" })).status).toBe(400);
    expect(await listed()).toMatchObject([{ cid: pending.rid, end_reason: "redemption_failed", ended_ms: expect.any(Number) }]);
  });

  it("record an approval that expired unredeemed", async () => {
    const host = idle();
    const pending = await startAuthorization(await registerClient());
    expect((await approve(pending, "app-a", [host])).status).toBe(200);
    expect(await runDurableObjectAlarm(env.REQUESTS.get(env.REQUESTS.idFromName(pending.rid)))).toBe(true);
    expect(await listed()).toMatchObject([{ cid: pending.rid, label: "Claude on Mac", end_reason: "expired_unredeemed" }]);
    // A pending request nobody approved has no grants and leaves nothing.
    const unapproved = await startAuthorization(await registerClient());
    expect(await runDurableObjectAlarm(env.REQUESTS.get(env.REQUESTS.idFromName(unapproved.rid)))).toBe(true);
    expect(await listed()).toHaveLength(1);
  });

  it("record an approval refused for the connection cap, and only live connections count", async () => {
    const host = idle();
    await connect(accounts, [host], accountA); // creates the table
    await runInAccount(async (_, state) => {
      for (let i = 1; i < MAX_CONNECTIONS; i++) {
        state.storage.sql.exec(
          "INSERT INTO connection (cid, label, client_name, client_hash, machines, created_ms, last_used_ms, gen) VALUES (?, 'Earlier', 'Claude', 'h', '[]', ?, ?, 1)",
          `cap-${String(i).padStart(18, "0")}`,
          Date.now(),
          Date.now(),
        );
      }
    });
    const pending = await startAuthorization(await registerClient());
    expect((await approve(pending, "app-a", [host])).status).toBe(200);
    const response = await redeemCode(pending, await continueToCode(pending));
    expect(response.status).toBe(400);
    const rows = await listed();
    expect(rows).toHaveLength(MAX_CONNECTIONS + 1);
    expect(rows.find((row) => row.cid === pending.rid)).toMatchObject({ end_reason: "too_many_connections" });

    // An ended row frees its place.
    await runInAccount(async (account) => {
      expect(account.end(`cap-${"1".padStart(18, "0")}`, "revoked_by_client", Date.now())).toBe(true);
    });
    expect((await connect(accounts, [host], accountA)).tokens.access_token).toEqual(expect.any(String));
  });

  it("mark a connection idle for 90 days as ended instead of forgetting it", async () => {
    const host = idle();
    const { tokens } = await connect(accounts, [host], accountA);
    const later = Date.now() + 91 * 24 * 60 * 60_000;
    await runInAccount(async (account) => {
      expect(account.list(later)).toMatchObject([{ end_reason: "idle", ended_ms: later }]);
    });
    expect((await mcp(tokens.access_token, ping)).status).toBe(401);
  });
});

describe("connections", () => {
  it("renames and removes, and a removed connection's tokens stop working", async () => {
    const host = idle();
    const { tokens } = await connect(accounts, [host], accountA);
    const [connection] = (await (await appFetch("/v1/mcp/connections", "app-a")).json()) as { cid: string }[];
    const path = `/v1/mcp/connections/${connection!.cid}`;
    expect((await appFetch(path, "app-a", { method: "PATCH", body: JSON.stringify({ label: "Work Claude" }) })).status).toBe(200);
    expect(await (await appFetch("/v1/mcp/connections", "app-a")).json()).toMatchObject([{ label: "Work Claude" }]);
    expect((await appFetch(path, "app-a", { method: "PATCH", body: JSON.stringify({ label: "" }) })).status).toBe(400);

    expect((await appFetch(path, "app-a", { method: "DELETE" })).status).toBe(200);
    expect(await (await appFetch("/v1/mcp/connections", "app-a")).json()).toEqual([]);
    expect((await appFetch(path, "app-a", { method: "DELETE" })).status).toBe(404);
    const response = await mcp(tokens.access_token, ping);
    expect(response.status).toBe(401);
    expect(response.headers.get("WWW-Authenticate")).toContain("resource_metadata=");
  });
});

describe("CORS", () => {
  it("allows only the HerdrUp web app", async () => {
    const preflight = await SELF.fetch(`${ORIGIN}/v1/mcp/connections`, {
      method: "OPTIONS",
      headers: { Origin: APP, "Access-Control-Request-Method": "GET", "Access-Control-Request-Headers": "authorization" },
    });
    expect(preflight.status).toBe(204);
    expect(preflight.headers.get("Access-Control-Allow-Origin")).toBe(APP);
    expect(preflight.headers.get("Access-Control-Allow-Headers")).toContain("Authorization");

    const evil = await SELF.fetch(`${ORIGIN}/v1/mcp/connections`, { method: "OPTIONS", headers: { Origin: "https://evil.example" } });
    expect(evil.status).toBe(403);
    expect(evil.headers.get("Access-Control-Allow-Origin")).toBeNull();

    const allowed = await appFetch("/v1/mcp/connections", "app-a", { headers: { Origin: APP } });
    expect(allowed.headers.get("Access-Control-Allow-Origin")).toBe(APP);
    const other = await appFetch("/v1/mcp/connections", "app-a", { headers: { Origin: "https://evil.example" } });
    expect(other.headers.get("Access-Control-Allow-Origin")).toBeNull();
  });
});
