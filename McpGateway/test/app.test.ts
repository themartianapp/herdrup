import { SELF } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  ORIGIN,
  appFetch,
  approve,
  connect,
  continueToCode,
  fakeHost,
  installDoubles,
  machineFor,
  mcp,
  redeemCode,
  registerClient,
  startAuthorization,
  type MockAccounts,
  type MockRelay,
} from "./helpers";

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
    const view = (await response.json()) as { client_name: string; redirect_host: string; device_pub: string; code: string };
    expect(view.client_name).toBe("Claude Desktop");
    expect(view.redirect_host).toBe("claude.ai");
    expect(view.code).toMatch(/^[A-HJ-NP-Z2-9]{8}$/);
    expect(pending.html).toContain(view.code);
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
  ])("refuse an approval with %s", async (_, body) => {
    const pending = await startAuthorization(await registerClient());
    const response = await appFetch(`/v1/mcp/requests/${pending.rid}/approve`, "app-a", { method: "POST", body: JSON.stringify(body(machineFor(idle()))) });
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_body" });
    expect((await appFetch(`/v1/mcp/requests/${pending.rid}`, "app-a")).status).toBe(200);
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
