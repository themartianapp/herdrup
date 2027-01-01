// Changing the machines of a connection that already exists.

import { env, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { appFetch, callTool, connect, fakeHost, installDoubles, machineFor, mcp, tokenRequest, type FakeHost, type MockAccounts, type MockRelay } from "./helpers";

interface Listed {
  cid: string;
  machines: { host_id: string; grant_id: string }[];
  device_pub: string | null;
  can_edit_machines: boolean;
}

let relay: MockRelay;
let accounts: MockAccounts;

beforeEach(() => {
  ({ relay, accounts } = installDoubles());
});

afterEach(() => {
  vi.restoreAllMocks();
});

const host = (): FakeHost => relay.add(fakeHost(() => ({ result: { type: "agent_list", agents: [{ terminal_id: "t1", name: "agent", guest_running: true }] } })));

const add = (appToken: string, cid: string, machines: unknown) =>
  appFetch(`/v1/mcp/connections/${cid}/machines`, appToken, { method: "POST", body: JSON.stringify({ machines }) });

const take = (appToken: string, cid: string, grantId: string) => appFetch(`/v1/mcp/connections/${cid}/machines/${grantId}`, appToken, { method: "DELETE" });

const only = async (appToken: string): Promise<Listed> => ((await (await appFetch("/v1/mcp/connections", appToken)).json()) as Listed[])[0]!;

const grants = async (appToken: string) => (await only(appToken)).machines.map((machine) => machine.grant_id);

/** The machines list_agents finds an agent on. */
async function seen(accessToken: string): Promise<string[]> {
  const result = await callTool(accessToken, "list_agents");
  return (result.structuredContent as { agents: { agent: string }[] }).agents.map((agent) => agent.agent.split("/")[0]!);
}

const refused = async (response: Response) => [response.status, ((await response.json()) as { error: string }).error];

describe("adding machines to a connection", () => {
  it("an open session reaches the new machine at its next call, before and after a refresh", async () => {
    const [one, two] = [host(), host()];
    const { tokens, pending, appToken, devicePub } = await connect(accounts, [one]);
    expect(await seen(tokens.access_token)).toEqual([one.hostId]);
    // The public key the app creates the next grant for.
    expect(await only(appToken)).toMatchObject({ device_pub: devicePub, can_edit_machines: true });

    const added = machineFor(two);
    expect((await add(appToken, pending.rid, [added])).status).toBe(200);
    expect(await seen(tokens.access_token)).toEqual([one.hostId, two.hostId]);
    expect(two.hellos[0]).toMatchObject({ guestPublic: devicePub });
    // Listed as every other machine is, without its route.
    const { node_pub: _, relay_url: __, ...shown } = added;
    expect((await only(appToken)).machines[1]).toEqual(shown);

    const refreshed = (await (await tokenRequest({ grant_type: "refresh_token", refresh_token: tokens.refresh_token, client_id: pending.clientId })).json()) as { access_token: string };
    expect(await seen(refreshed.access_token)).toEqual([one.hostId, two.hostId]);
  });

  it("the same call again changes nothing", async () => {
    const { pending, appToken } = await connect(accounts, [host()]);
    const machine = machineFor(host());
    expect((await add(appToken, pending.rid, [machine])).status).toBe(200);
    const before = await only(appToken);
    expect((await add(appToken, pending.rid, [machine])).status).toBe(200);
    expect(await only(appToken)).toEqual(before);
  });

  it("refuses a host twice, and replaces its grant only when told which", async () => {
    const [one, two] = [host(), host()];
    const { tokens, pending, appToken } = await connect(accounts, [one]);
    const [old] = await grants(appToken);
    const again = machineFor(one);
    expect(await refused(await add(appToken, pending.rid, [machineFor(two), machineFor(two)]))).toEqual([400, "invalid_body"]);
    // All or none: the other machine of a refused call is not added either.
    expect(await refused(await add(appToken, pending.rid, [machineFor(two), again]))).toEqual([409, "duplicate_host"]);
    expect(await refused(await add(appToken, pending.rid, [{ ...again, replaces_grant_id: machineFor(two).grant_id }]))).toEqual([409, "duplicate_host"]);
    expect(await grants(appToken)).toEqual([old]);

    const replacing = { ...again, replaces_grant_id: old };
    expect((await add(appToken, pending.rid, [replacing])).status).toBe(200);
    expect((await add(appToken, pending.rid, [replacing])).status).toBe(200);
    expect(await grants(appToken)).toEqual([again.grant_id]);
    expect(await seen(tokens.access_token)).toEqual([one.hostId]);
  });

  it("refuses a grant that already belongs to another host", async () => {
    const [one, two, three] = [host(), host(), host()];
    const { pending, appToken } = await connect(accounts, [one]);
    const [first] = await grants(appToken);
    // All or none: the other machine of a refused call is not added either.
    expect(await refused(await add(appToken, pending.rid, [machineFor(three), { ...machineFor(two), grant_id: first! }]))).toEqual([409, "duplicate_grant"]);
    expect(await grants(appToken)).toEqual([first]);

    const second = machineFor(two);
    expect((await add(appToken, pending.rid, [second])).status).toBe(200);
    expect(await refused(await add(appToken, pending.rid, [{ ...second, grant_id: first!, replaces_grant_id: second.grant_id }]))).toEqual([409, "duplicate_grant"]);
    expect(await grants(appToken)).toEqual([first, second.grant_id]);
  });

  it("refuses more than 16 in total", async () => {
    const { pending, appToken } = await connect(accounts, [host()]);
    const many = Array.from({ length: 17 }, () => machineFor(fakeHost(() => "drop")));
    expect(await refused(await add(appToken, pending.rid, many))).toEqual([400, "invalid_body"]);
    expect(await refused(await add(appToken, pending.rid, many.slice(0, 16)))).toEqual([409, "too_many_machines"]);
    expect(await grants(appToken)).toHaveLength(1);
    expect((await add(appToken, pending.rid, many.slice(0, 15))).status).toBe(200);
    expect(await grants(appToken)).toHaveLength(16);
  });

  it("checks a machine as an approval does", async () => {
    const { pending, appToken } = await connect(accounts, [host()]);
    const machine = machineFor(host());
    for (const bad of [[], [{ ...machine, relay_url: "https://relay.example" }], [{ ...machine, node_pub: "short" }], [{ ...machine, replaces_grant_id: 7 }], "x"]) {
      expect(await refused(await add(appToken, pending.rid, bad))).toEqual([400, "invalid_body"]);
    }
  });

  it("is the owner's alone", async () => {
    const { pending, appToken } = await connect(accounts, [host()]);
    const before = await only(appToken);
    accounts.tokens.set("app-other", `acct-other-${crypto.randomUUID()}`);
    expect(await refused(await add("app-other", pending.rid, [machineFor(host())]))).toEqual([404, "not_found"]);
    expect(await refused(await take("app-other", pending.rid, before.machines[0]!.grant_id))).toEqual([404, "not_found"]);
    expect((await add("not-a-token", pending.rid, [machineFor(host())])).status).toBe(401);
    expect(await only(appToken)).toEqual(before);
  });

  it("refuses an ended and a deleted connection", async () => {
    const account = `acct-${crypto.randomUUID()}`;
    const { tokens, pending, appToken } = await connect(accounts, [host()], account);
    await runInDurableObject(env.ACCOUNTS.get(env.ACCOUNTS.idFromName(account)), (stub) => void stub.end(pending.rid, "revoked_by_client", Date.now()));
    expect(await refused(await add(appToken, pending.rid, [machineFor(host())]))).toEqual([409, "connection_ended"]);
    expect(await only(appToken)).toMatchObject({ can_edit_machines: false });
    expect((await mcp(tokens.access_token, { jsonrpc: "2.0", id: 1, method: "ping" })).status).toBe(401);
    await appFetch(`/v1/mcp/connections/${pending.rid}`, appToken, { method: "DELETE" });
    expect(await refused(await add(appToken, pending.rid, [machineFor(host())]))).toEqual([404, "not_found"]);
  });
});

describe("taking a machine off a connection", () => {
  it("the open session no longer reaches it; the last one stays", async () => {
    const [one, two] = [host(), host()];
    const { tokens, pending, appToken } = await connect(accounts, [one, two]);
    const [first, second] = await grants(appToken);
    expect((await take(appToken, pending.rid, first!)).status).toBe(200);
    expect((await take(appToken, pending.rid, first!)).status).toBe(200);
    expect(await seen(tokens.access_token)).toEqual([two.hostId]);
    expect(await refused(await take(appToken, pending.rid, second!))).toEqual([409, "last_machine"]);
    expect(await grants(appToken)).toEqual([second]);
  });
});

it("an account from before device_pub keeps its connections", async () => {
  const id = env.ACCOUNTS.idFromName(`acct-${crypto.randomUUID()}`);
  await runInDurableObject(env.ACCOUNTS.get(id), (stub, state) => {
    state.storage.sql.exec("ALTER TABLE connection DROP COLUMN device_pub");
    state.storage.sql.exec(
      "INSERT INTO connection (cid, label, client_name, client_hash, machines, created_ms, last_used_ms, gen) VALUES ('old', 'Claude', 'Claude', 'h', '[]', ?, ?, 1)",
      Date.now(),
      Date.now(),
    );
    const Account = stub.constructor as new (ctx: DurableObjectState, env: unknown) => typeof stub;
    expect(new Account(state, env).list(Date.now())).toMatchObject([{ cid: "old", device_pub: null, can_edit_machines: true }]);
  });
});
