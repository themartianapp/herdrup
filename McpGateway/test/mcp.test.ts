import { SELF, env, listDurableObjectIds, runInDurableObject } from "cloudflare:test";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { fromB64url, utf8 } from "../src/bytes";
import { Keyring } from "../src/seal";
import type { AccessToken } from "../src/tokens";
import { callTool as runTool, MAX_WAIT_SECONDS, POLL_INTERVAL_MS, readTranscript, TOOLS, type Clock } from "../src/tools";
import type { Session } from "../src/relay";
import { ORIGIN, callTool, connect, fakeHost, installDoubles, machineFor, mcp, type Answer, type FakeHost, type MockAccounts, type MockRelay } from "./helpers";

let relay: MockRelay;
let accounts: MockAccounts;

beforeEach(() => {
  ({ relay, accounts } = installDoubles());
});

afterEach(() => {
  vi.useRealTimers();
});

const ping = { jsonrpc: "2.0", id: 1, method: "ping" };

const agentView = (terminal: string, extra: Record<string, unknown> = {}) => ({
  terminal_id: terminal,
  pane_id: `p-${terminal}`,
  name: `agent ${terminal}`,
  agent: "claude",
  display_agent: "Claude Code",
  agent_status: "idle",
  guest_running: true,
  input_pending: false,
  hibernated: false,
  ...extra,
});

const PENDING_ASK = {
  id: "ask-1",
  questions: [{ question: "Proceed?", options: ["Yes", "No"], multi: false, recommended: "Yes" }],
  answerable: true,
  form_answerable: true,
  form: { intro: "Choose", fields: [{ name: "go" }] },
  dismissable: true,
};

/** A herdr with one transcript per terminal. */
function scriptedHost(overrides: Partial<Record<string, (params: Record<string, unknown>) => Answer>> = {}): FakeHost {
  return relay.add(
    fakeHost((method, params) => {
      const override = overrides[method];
      if (override !== undefined) return override(params);
      switch (method) {
        case "agent.list":
          return { result: { type: "agent_list", agents: [agentView("t1"), agentView("t2", { agent_status: "blocked", input_pending: true })] } };
        case "agent.get":
          return { result: { type: "agent_info", agent: agentView(String(params.target)) } };
        case "agent.transcript":
          return {
            result: {
              type: "agent_transcript",
              entries: [
                { kind: "user", text: "hi", ts_ms: 1 },
                { kind: "reply", text: "hello", ts_ms: 2 },
                { kind: "note", title: "Plan", body: "do it" },
                { kind: "tool", text: "ignored" },
                { kind: "turn_end", status: "error", error: "boom" },
              ],
              before: "cur-0",
              after: "turn-9",
              pending_ask: PENDING_ASK,
              working: false,
            },
          };
        case "agent.prompt":
          return { result: { type: "agent_prompt", delivery: "submitted" } };
        case "agent.answer":
          return { result: { type: "agent_answer", status: "answered" } };
        case "agent.answer_form":
          return { result: { type: "ask_form_answered", status: "answered", answers: [{ name: "go", value: "Yes" }] } };
        case "agent.read":
          return { result: { type: "pane_read", read: { text: "$ screen" } } };
        default:
          return { error: { code: "method_not_found", message: method } };
      }
    }),
  );
}

describe("authorization", () => {
  it("answers 401 with the resource metadata without a token", async () => {
    const response = await mcp(null, ping);
    expect(response.status).toBe(401);
    expect(response.headers.get("WWW-Authenticate")).toBe(`Bearer resource_metadata="${ORIGIN}/.well-known/oauth-protected-resource"`);
  });

  it("answers 401 invalid_token to a bad, wrong-type or expired token", async () => {
    const { tokens } = await connect(accounts, [scriptedHost()]);
    for (const token of ["garbage", tokens.refresh_token]) {
      const response = await mcp(token, ping);
      expect(response.status).toBe(401);
      expect(response.headers.get("WWW-Authenticate")).toContain('error="invalid_token"');
      expect(response.headers.get("WWW-Authenticate")).toContain("resource_metadata=");
    }
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(Date.now() + 60 * 60_000 + 1);
    expect((await mcp(tokens.access_token, ping)).status).toBe(401);
  });

  it("checks Origin and MCP-Protocol-Version before the token", async () => {
    const { tokens } = await connect(accounts, [scriptedHost()]);
    expect((await mcp(tokens.access_token, ping, { Origin: "https://evil.example" })).status).toBe(403);
    expect((await mcp(null, ping, { Origin: "https://evil.example" })).status).toBe(403);
    expect((await mcp(tokens.access_token, ping, { Origin: "https://claude.ai" })).status).toBe(200);
    expect((await mcp(tokens.access_token, ping, { "MCP-Protocol-Version": "1999-01-01" })).status).toBe(400);
    expect((await mcp(tokens.access_token, ping, { "MCP-Protocol-Version": "2025-06-18" })).status).toBe(200);
    expect((await SELF.fetch(`${ORIGIN}/mcp`)).status).toBe(405);
  });
});

describe("JSON-RPC", () => {
  it("initializes, lists tools, and answers notifications, batches and errors", async () => {
    const { tokens } = await connect(accounts, [scriptedHost()]);
    const at = tokens.access_token;
    const init = (await (await mcp(at, { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {} } })).json()) as {
      result: { protocolVersion: string; capabilities: Record<string, unknown>; serverInfo: { name: string } };
    };
    expect(init.result.protocolVersion).toBe("2025-06-18");
    expect(init.result.capabilities).toHaveProperty("tools");
    expect(init.result.serverInfo.name).toBe("herdrup-mcp");
    const future = (await (await mcp(at, { jsonrpc: "2.0", id: 2, method: "initialize", params: { protocolVersion: "2099-01-01" } })).json()) as { result: { protocolVersion: string } };
    expect(future.result.protocolVersion).toBe("2025-11-25");

    const list = (await (await mcp(at, { jsonrpc: "2.0", id: 3, method: "tools/list" })).json()) as { result: { tools: { name: string }[] } };
    expect(list.result.tools.map((tool) => tool.name)).toEqual(["list_agents", "read_agent", "send_message", "wait_for_reply", "answer_question"]);

    expect((await mcp(at, { jsonrpc: "2.0", method: "notifications/initialized" })).status).toBe(202);
    const batch = (await (await mcp(at, [ping, { jsonrpc: "2.0", method: "notifications/initialized" }, { jsonrpc: "2.0", id: 7, method: "nope" }])).json()) as unknown[];
    expect(batch).toEqual([
      { jsonrpc: "2.0", id: 1, result: {} },
      { jsonrpc: "2.0", id: 7, error: { code: -32601, message: "Method not found" } },
    ]);
    const unknownTool = (await (await mcp(at, { jsonrpc: "2.0", id: 8, method: "tools/call", params: { name: "rm_rf" } })).json()) as { error: { code: number } };
    expect(unknownTool.error.code).toBe(-32602);
    const parse = await SELF.fetch(`${ORIGIN}/mcp`, { method: "POST", headers: { Authorization: `Bearer ${at}` }, body: "{" });
    expect(parse.status).toBe(400);
    expect(await parse.json()).toMatchObject({ error: { code: -32700 } });
  });
});

describe("tools over the relay", () => {
  it("list_agents: every machine, as the connection's device key, with the MCP hello", async () => {
    const one = scriptedHost();
    const two = scriptedHost();
    const offline = fakeHost(() => ({ result: {} }));
    const account = `acct-${crypto.randomUUID()}`;
    const { tokens, devicePub } = await connect(accounts, [one, two, offline], account);
    const result = await callTool(tokens.access_token, "list_agents");
    expect(result.isError).toBeUndefined();
    const content = result.structuredContent as { agents: Record<string, unknown>[]; errors: Record<string, unknown>[] };
    expect(content.agents).toHaveLength(4);
    expect(content.agents[0]).toEqual({
      agent: `${one.hostId}/t1`,
      machine: machineFor(one).machine_label,
      name: "agent t1",
      agent_kind: "Claude Code",
      status: "idle",
      running: true,
      pending_question: false,
      trust_zone: "owned",
    });
    expect(content.agents[1]).toMatchObject({ agent: `${one.hostId}/t2`, status: "blocked", pending_question: true });
    expect(content.agents[2]).toMatchObject({ agent: `${two.hostId}/t1` });
    expect(content.errors).toEqual([{ machine: machineFor(offline).machine_label, host_id: offline.hostId, message: "the machine is offline" }]);
    for (const host of [one, two]) {
      expect(host.hellos).toEqual([{ guestPublic: devicePub, hello: { v: 1, mode: "mcp" } }]);
      // The relay limits gateway connects per account: the MCP client's IP (shared by every
      // user of one AI app) is not forwarded.
      expect(host.relayAccounts).toEqual([account]);
      expect(host.ips).toEqual([null]);
    }
    expect(JSON.parse(result.content[0]!.text)).toEqual(content);
  });

  it("read_agent: transcript turns, the pending question, the cursor and the screen fallback", async () => {
    const host = scriptedHost();
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;
    const read = await callTool(tokens.access_token, "read_agent", { agent, limit: 3 });
    expect(read.structuredContent).toEqual({
      agent,
      source: "transcript",
      entries: [
        { type: "reply", text: "hello", ts_ms: 2 },
        { type: "note", text: "Plan: do it" },
        { type: "error", text: "boom" },
      ],
      truncated: true,
      older_cursor: "cur-0",
      working: false,
      pending_question: {
        questions: [{ question: "Proceed?", options: ["Yes", "No"], multi: false, recommended: "Yes" }],
        form: { intro: "Choose", fields: [{ name: "go" }] },
        answer_with: "form_values",
      },
    });
    await callTool(tokens.access_token, "read_agent", { agent, cursor: "cur-0" });
    expect(host.calls.at(-1)).toMatchObject({ method: "agent.transcript", params: { target: "t1", before: "cur-0" } });
    expect(typeof host.calls.at(-1)!.params.limit).toBe("number");

    const bare = scriptedHost({ "agent.transcript": () => ({ error: { code: "unsupported", message: "no transcript" } }) });
    const second = await connect(accounts, [bare]);
    const screen = await callTool(second.tokens.access_token, "read_agent", { agent: `${bare.hostId}/t1` });
    expect(screen.structuredContent).toEqual({ agent: `${bare.hostId}/t1`, source: "screen", text: "$ screen", truncated: false });
    expect(bare.calls.at(-1)).toEqual({ method: "agent.read", params: { target: "t1", source: "recent" } });

    const foreign = await callTool(tokens.access_token, "read_agent", { agent: `${bare.hostId}/t1` });
    expect(foreign.isError).toBe(true);
    expect(foreign.content[0]!.text).toContain("unknown agent");
  });

  it("send_message: returns the turn id, and the same client_turn_id sends once", async () => {
    const host = scriptedHost();
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;
    const prompts = () => host.calls.filter((call) => call.method === "agent.prompt");
    const first = await callTool(tokens.access_token, "send_message", { agent, message: "run the tests", client_turn_id: "turn-a" });
    expect(first.structuredContent).toEqual({ agent, turn_id: "turn-9", delivery: "submitted" });
    expect(prompts()).toHaveLength(1);
    expect(prompts()[0]!.params).toMatchObject({ target: "t1", text: "run the tests" });
    expect(prompts()[0]!.params).not.toHaveProperty("expected_occupant");

    const retry = await callTool(tokens.access_token, "send_message", { agent, message: "run the tests", client_turn_id: "turn-a" });
    expect(retry.structuredContent).toEqual(first.structuredContent);
    expect(prompts()).toHaveLength(1);

    await callTool(tokens.access_token, "send_message", { agent, message: "again", client_turn_id: "turn-b" });
    await callTool(tokens.access_token, "send_message", { agent, message: "and again" });
    expect(prompts()).toHaveLength(3);

    const tooLong = await callTool(tokens.access_token, "send_message", { agent, message: "x".repeat(32 * 1024 + 1) });
    expect(tooLong.isError).toBe(true);
    expect(prompts()).toHaveLength(3);
  });

  it("send_message: a failed send can be retried with the same client_turn_id", async () => {
    let fail = true;
    const host = scriptedHost({
      "agent.prompt": () => (fail ? { error: { code: "guest_paused", message: "paused" } } : { result: { delivery: "submitted" } }),
    });
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;
    const failed = await callTool(tokens.access_token, "send_message", { agent, message: "hi", client_turn_id: "k" });
    expect(failed).toMatchObject({ isError: true, content: [{ text: "agent is not running" }] });
    fail = false;
    const sent = await callTool(tokens.access_token, "send_message", { agent, message: "hi", client_turn_id: "k" });
    expect(sent.isError).toBeUndefined();
  });

  it("send_message: a connection lost after the prompt was written reports unknown delivery and never resends", async () => {
    let drop = true;
    const host = scriptedHost({
      "agent.prompt": () => (drop ? "drop" : { result: { delivery: "submitted" } }),
    });
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;
    const prompts = () => host.calls.filter((call) => call.method === "agent.prompt");
    const first = await callTool(tokens.access_token, "send_message", { agent, message: "hi", client_turn_id: "k" });
    expect(first.isError).toBeUndefined();
    expect(first.structuredContent).toMatchObject({ agent, turn_id: "turn-9", delivery: "unknown" });
    drop = false;
    const retry = await callTool(tokens.access_token, "send_message", { agent, message: "hi", client_turn_id: "k" });
    expect(retry.structuredContent).toEqual(first.structuredContent);
    expect(prompts()).toHaveLength(1);

    drop = true;
    const untracked = await callTool(tokens.access_token, "send_message", { agent, message: "hi" });
    expect(untracked.isError).toBeUndefined();
    expect(untracked.structuredContent).toMatchObject({ delivery: "unknown" });
  });

  it("send_message: a connection lost before the prompt was written can be retried", async () => {
    let drop = true;
    const host = scriptedHost({
      "agent.transcript": () => (drop ? "drop" : { result: { type: "agent_transcript", entries: [], after: "turn-3" } }),
    });
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;
    const failed = await callTool(tokens.access_token, "send_message", { agent, message: "hi", client_turn_id: "k" });
    expect(failed.isError).toBe(true);
    drop = false;
    const sent = await callTool(tokens.access_token, "send_message", { agent, message: "hi", client_turn_id: "k" });
    expect(sent.structuredContent).toEqual({ agent, turn_id: "turn-3", delivery: "submitted" });
    expect(host.calls.filter((call) => call.method === "agent.prompt")).toHaveLength(1);
  });

  it("answer_question: an option or form values for the pending ask", async () => {
    const host = scriptedHost();
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t2`;
    const option = await callTool(tokens.access_token, "answer_question", { agent, option: "Yes" });
    expect(option.structuredContent).toEqual({ agent, status: "answered" });
    expect(host.calls.at(-1)).toEqual({ method: "agent.answer", params: { target: "t2", ask_id: "ask-1", option: "Yes" } });

    const form = await callTool(tokens.access_token, "answer_question", { agent, form_values: { go: { options: ["Yes"] } } });
    expect(form.structuredContent).toEqual({ agent, status: "answered", answers: [{ name: "go", value: "Yes" }] });
    expect(host.calls.at(-1)).toEqual({ method: "agent.answer_form", params: { target: "t2", ask_id: "ask-1", values: { go: { options: ["Yes"] } } } });

    const both = await callTool(tokens.access_token, "answer_question", { agent, option: "Yes", form_values: {} });
    expect(both.isError).toBe(true);
    const bad = await callTool(tokens.access_token, "answer_question", { agent, form_values: { go: { script: "x" } } });
    expect(bad.isError).toBe(true);

    const quiet = scriptedHost({ "agent.transcript": () => ({ result: { entries: [], pending_ask: null } }) });
    const second = await connect(accounts, [quiet]);
    const none = await callTool(second.tokens.access_token, "answer_question", { agent: `${quiet.hostId}/t1`, option: "Yes" });
    expect(none).toMatchObject({ isError: true, content: [{ text: "the agent is not waiting on a question" }] });
  });

  it("wait_for_reply: the reply once the agent is idle", async () => {
    const host = scriptedHost();
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;
    const result = await callTool(tokens.access_token, "wait_for_reply", { agent, turn_id: "turn-1" });
    expect(result.structuredContent).toMatchObject({ agent, status: "idle", reply: "hello", turn_id: "turn-9" });
    expect(host.calls.at(-1)).toEqual({ method: "agent.transcript", params: { target: "t1", after: "turn-1" } });
  });

  it("wait_for_reply: never waits past 25 seconds", async () => {
    const host = scriptedHost({ "agent.get": (params) => ({ result: { agent: agentView(String(params.target), { agent_status: "working" }) } }) });
    const { tokens } = await connect(accounts, [host]);
    const token = await Keyring.fromEnv(env).unseal<AccessToken>("at", tokens.access_token);
    expect(token).not.toBeNull();
    let now = 1_000_000;
    const sleeps: number[] = [];
    const clock: Clock = {
      now: () => now,
      async sleep(ms) {
        sleeps.push(ms);
        now += ms;
      },
    };
    const result = await runTool({ env, token: token!, clock }, "wait_for_reply", { agent: `${host.hostId}/t1`, turn_id: "turn-1", timeout_seconds: 600 });
    expect(result?.structuredContent).toMatchObject({ status: "waiting", agent_status: "working", turn_id: "turn-1" });
    expect(now - 1_000_000).toBeLessThanOrEqual(MAX_WAIT_SECONDS * 1000);
    expect(now - 1_000_000).toBeGreaterThan(MAX_WAIT_SECONDS * 1000 - 2 * POLL_INTERVAL_MS);
    expect(sleeps.every((ms) => ms === POLL_INTERVAL_MS)).toBe(true);
    expect(host.calls.filter((call) => call.method === "agent.get")).toHaveLength(sleeps.length + 1);
    const schema = TOOLS.find((tool) => tool.name === "wait_for_reply")!.inputSchema;
    expect(schema.properties).toMatchObject({ timeout_seconds: { maximum: MAX_WAIT_SECONDS } });
  });

  it("maps refusals and herdr errors to tool errors", async () => {
    const revoked = scriptedHost();
    revoked.admission = { ok: false, error: "guest_revoked" };
    const busy = scriptedHost();
    busy.refuseWith = 4504;
    const forbidden = scriptedHost({ "agent.transcript": () => ({ error: { code: "guest_forbidden", message: "no" } }) });
    const { tokens } = await connect(accounts, [revoked, busy, forbidden]);
    const read = async (host: FakeHost) => (await callTool(tokens.access_token, "read_agent", { agent: `${host.hostId}/t1` })).content[0]!.text;
    expect(await read(revoked)).toBe("access was revoked in HerdrUp");
    expect(await read(busy)).toBe("the machine is busy, try again shortly");
    expect(await read(forbidden)).toBe("agent is not shared with this connection");
  });

  it("reaches no machine but the one whose key the owner approved", async () => {
    const host = scriptedHost();
    host.secret = fakeHost(() => ({ result: {} })).secret;
    const { tokens } = await connect(accounts, [host]);
    const result = await callTool(tokens.access_token, "list_agents");
    expect(result.structuredContent).toMatchObject({ agents: [], errors: [{ message: "the connection to the machine closed" }] });
    expect(host.calls).toEqual([]);
  });
});

interface SimulatedTurn {
  entries: Record<string, unknown>[];
}

function serveTranscriptRecords(
  records: Record<string, unknown>[],
  params: Record<string, unknown>,
  ignoreMaxBytes = false,
): Record<string, unknown> {
  const before = typeof params.before === "string" && params.before.startsWith("rec-") ? Number(params.before.slice(4)) : records.length;
  const end = Number.isInteger(before) ? Math.max(0, Math.min(records.length, before)) : records.length;
  const reqTurns = typeof params.limit === "number" ? Math.max(1, Math.min(50, params.limit)) : 20;
  const maxBytes = !ignoreMaxBytes && typeof params.max_bytes === "number" ? params.max_bytes : undefined;
  let start = 0;
  let userTurns = 0;
  for (let pos = end - 1; pos >= 0; pos--) {
    if (records[pos]!.kind === "user") {
      userTurns++;
      if (userTurns === reqTurns) {
        start = pos;
        break;
      }
    }
  }
  if (maxBytes !== undefined && start < end) {
    let total = 1;
    let keptAny = false;
    let kept = end;
    for (let pos = end - 1; pos >= start; pos--) {
      const size = utf8(JSON.stringify(records[pos])).length + 1;
      if (keptAny && total + size > maxBytes) break;
      total += size;
      keptAny = true;
      kept = pos;
    }
    start = kept;
  }
  return {
    type: "agent_transcript",
    entries: records.slice(start, end),
    ...(start > 0 ? { before: `rec-${start}` } : {}),
    after: `after-${records.length}`,
    pending_ask: null,
    working: false,
  };
}

/** Simulates herdr's agent.transcript paging: `limit` counts user turns (default 20), `before` is a
 *  record index (`rec-<n>`) so cursors can land mid-turn, and `max_bytes` trims by record like
 *  `render_within` while keeping at least the newest record. */
function pagedTranscriptHost(
  turns: SimulatedTurn[],
  options: { onCall?: (params: Record<string, unknown>) => Answer | undefined; ignoreMaxBytes?: boolean } = {},
): FakeHost {
  const records = turns.flatMap((turn) => turn.entries);
  return scriptedHost({
    "agent.transcript": (params) => {
      const custom = options.onCall?.(params);
      if (custom !== undefined) return custom;
      return { result: serveTranscriptRecords(records, params, options.ignoreMaxBytes) };
    },
  });
}

function makeTurns(count: number, bodyFor = (i: number) => `reply-${i}`): SimulatedTurn[] {
  return Array.from({ length: count }, (_, i) => ({
    entries: [
      { kind: "user", text: `user-${i}`, ts_ms: i * 2 + 1 },
      { kind: "reply", text: bodyFor(i), ts_ms: i * 2 + 2 },
    ],
  }));
}

describe("read_agent paging and framing", () => {
  it("requests bounded pages on a large chat instead of asking for everything", async () => {
    // 25 user turns with large tool payloads: asking without a limit (old code) would return >1 MB.
    const turns: SimulatedTurn[] = Array.from({ length: 25 }, (_, i) => ({
      entries: [
        { kind: "user", text: `q-${i}`, ts_ms: i * 2 + 1 },
        { kind: "tool", text: "x".repeat(45_000) },
        { kind: "reply", text: `a-${i}`, ts_ms: i * 2 + 2 },
      ],
    }));
    const host = pagedTranscriptHost(turns, {
      onCall: (params) => {
        if (typeof params.limit !== "number" || params.limit > 10) return "drop";
        return undefined;
      },
    });
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;
    const result = await callTool(tokens.access_token, "read_agent", { agent });
    expect(result.isError).toBeUndefined();
    const content = result.structuredContent as { entries: { type: string; text: string }[]; truncated: boolean; older_cursor?: string };
    expect(content.entries.length).toBeGreaterThan(0);
    expect(content.entries.length).toBeLessThanOrEqual(20);
    expect(content.entries.at(-1)).toEqual({ type: "reply", text: "a-24", ts_ms: 50 });
    expect(content.truncated).toBe(true);
    expect(content.older_cursor).toBeDefined();
    for (const call of host.calls.filter((c) => c.method === "agent.transcript")) {
      expect(typeof call.params.limit).toBe("number");
      expect(call.params.limit as number).toBeLessThanOrEqual(10);
    }
  });

  it("maintains cursor continuity over several reads with no gap or repeat", async () => {
    const turns = makeTurns(15);
    const host = pagedTranscriptHost(turns);
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;

    const pages: { type: string; text: string; ts_ms?: number }[][] = [];
    let cursor: string | undefined;
    for (let step = 0; step < 20; step++) {
      const read = await callTool(tokens.access_token, "read_agent", { agent, limit: 5, ...(cursor === undefined ? {} : { cursor }) });
      expect(read.isError).toBeUndefined();
      const body = read.structuredContent as { entries: { type: string; text: string; ts_ms?: number }[]; truncated: boolean; older_cursor?: string };
      expect(body.entries.length).toBeGreaterThan(0);
      expect(body.entries.length).toBeLessThanOrEqual(5);
      pages.push(body.entries);
      if (body.older_cursor === undefined) {
        expect(body.truncated).toBe(false);
        break;
      }
      cursor = body.older_cursor;
    }
    const all = pages.reverse().flat();
    const expected = turns.flatMap((t) => t.entries.map((e) => ({ type: e.kind, text: e.text, ts_ms: e.ts_ms })));
    expect(all).toEqual(expected);
  });

  it("stops paging at max_chars and continues cleanly from older_cursor", async () => {
    const turns = makeTurns(12, (i) => `R${String(i).padStart(2, "0")}:` + "m".repeat(196));
    const host = pagedTranscriptHost(turns);
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;

    const first = await callTool(tokens.access_token, "read_agent", { agent, limit: 20, max_chars: 500 });
    expect(first.isError).toBeUndefined();
    const body1 = first.structuredContent as { entries: { text: string }[]; truncated: boolean; older_cursor?: string };
    expect(body1.truncated).toBe(true);
    expect(body1.older_cursor).toBeDefined();
    const chars1 = body1.entries.reduce((sum, e) => sum + e.text.length, 0);
    expect(chars1).toBeLessThanOrEqual(500);
    // Stopped early instead of fetching all 12 turns.
    expect(host.calls.filter((c) => c.method === "agent.transcript").length).toBeLessThan(6);

    // Follow older_cursor to collect the rest without gap or repeat.
    const collected = [body1.entries];
    let cursor = body1.older_cursor;
    while (cursor !== undefined) {
      const next = await callTool(tokens.access_token, "read_agent", { agent, limit: 20, max_chars: 500, cursor });
      expect(next.isError).toBeUndefined();
      const body = next.structuredContent as { entries: { text: string }[]; older_cursor?: string };
      collected.push(body.entries);
      cursor = body.older_cursor;
    }
    const allTexts = collected.reverse().flat().map((e) => e.text);
    const expectedTexts = turns.flatMap((t) => t.entries.map((e) => String(e.text)));
    expect(allTexts).toEqual(expectedTexts);
  });

  it("stops paging at limit without reading the entire history", async () => {
    const turns = makeTurns(20);
    const host = pagedTranscriptHost(turns);
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;

    const read = await callTool(tokens.access_token, "read_agent", { agent, limit: 4 });
    expect(read.isError).toBeUndefined();
    const body = read.structuredContent as { entries: { text: string }[]; truncated: boolean; older_cursor?: string };
    expect(body.entries.length).toBeLessThanOrEqual(4);
    expect(body.truncated).toBe(true);
    expect(body.older_cursor).toBeDefined();
    expect(host.calls.filter((c) => c.method === "agent.transcript").length).toBeLessThanOrEqual(2);
  });

  it("reads a short chat completely with truncated false and no older_cursor", async () => {
    const turns = makeTurns(2);
    const host = pagedTranscriptHost(turns);
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;

    const read = await callTool(tokens.access_token, "read_agent", { agent });
    expect(read.isError).toBeUndefined();
    const body = read.structuredContent as { entries: { text: string }[]; truncated: boolean; older_cursor?: string };
    expect(body.entries).toHaveLength(4);
    expect(body.truncated).toBe(false);
    expect(body.older_cursor).toBeUndefined();
  });

  it("returns a tail-truncated answer for one huge entry without timing out", async () => {
    const huge = "A".repeat(75_000) + "TAIL-MARKER";
    const turns: SimulatedTurn[] = [
      ...makeTurns(3),
      { entries: [{ kind: "reply", text: huge, ts_ms: 99 }] },
    ];
    const host = pagedTranscriptHost(turns);
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;

    const read = await callTool(tokens.access_token, "read_agent", { agent, max_chars: 16_000 });
    expect(read.isError).toBeUndefined();
    const body = read.structuredContent as { entries: { type: string; text: string }[]; truncated: boolean; older_cursor?: string };
    expect(body.entries).toHaveLength(1);
    expect(body.entries[0]!.text).toHaveLength(16_000);
    expect(body.entries[0]!.text.endsWith("TAIL-MARKER")).toBe(true);
    expect(body.truncated).toBe(true);
    expect(body.older_cursor).toBe("rec-6");
  });

  it("stops paging when the read time budget is spent and returns what was collected", async () => {
    const turns = makeTurns(20);
    let now = 1_000_000;
    const host = pagedTranscriptHost(turns, {
      onCall: () => {
        // Each page advances the clock by 15s, past the read budget after the first page.
        now += 15_000;
        return undefined;
      },
    });
    const { tokens } = await connect(accounts, [host]);
    const token = await Keyring.fromEnv(env).unseal<AccessToken>("at", tokens.access_token);
    const clock: Clock = { now: () => now, sleep: async () => {} };

    const result = await runTool({ env, token: token!, clock }, "read_agent", { agent: `${host.hostId}/t1`, limit: 20 });
    expect(result?.isError).toBeUndefined();
    const body = result?.structuredContent as { entries: { text: string }[]; truncated: boolean; older_cursor?: string };
    expect(body.entries.length).toBeGreaterThan(0);
    expect(body.entries.length).toBeLessThan(20);
    expect(body.truncated).toBe(true);
    expect(body.older_cursor).toBeDefined();
    expect(host.calls.filter((c) => c.method === "agent.transcript")).toHaveLength(1);
  });

  it("decodes multi-byte UTF-8 characters split across 65 KiB Noise frames", async () => {
    // Place 3-byte (—) and 4-byte (😀) UTF-8 characters so one straddles the 65,519-byte Noise frame boundary.
    const filler = "a".repeat(65_350) + "—😀".repeat(60) + "END-UTF8";
    const turns: SimulatedTurn[] = [{ entries: [{ kind: "reply", text: filler, ts_ms: 1 }] }];
    const host = pagedTranscriptHost(turns);
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;

    const read = await callTool(tokens.access_token, "read_agent", { agent, max_chars: 100_000 });
    expect(read.isError).toBeUndefined();
    const body = read.structuredContent as { entries: { text: string }[] };
    expect(body.entries).toHaveLength(1);
    expect(body.entries[0]!.text).toBe(filler);
  });

  it("wait_for_reply without turn_id bounds its agent.transcript request", async () => {
    const turns = makeTurns(20);
    const host = pagedTranscriptHost(turns, {
      onCall: (params) => {
        if (typeof params.limit !== "number" || params.limit > 5) return "drop";
        return undefined;
      },
    });
    const { tokens } = await connect(accounts, [host]);
    const result = await callTool(tokens.access_token, "wait_for_reply", { agent: `${host.hostId}/t1` });
    expect(result.isError).toBeUndefined();
    expect(result.structuredContent).toMatchObject({ status: "idle", reply: "reply-19" });
  });

  async function walkWholeChat(
    accessToken: string,
    agent: string,
    opts: { limit?: number; max_chars?: number } = {},
  ): Promise<{ entries: { type: string; text: string; ts_ms?: number }[]; cursors: string[] }> {
    const pages: { type: string; text: string; ts_ms?: number }[][] = [];
    const cursors: string[] = [];
    let cursor: string | undefined;
    const limit = opts.limit ?? 20;
    const maxChars = opts.max_chars ?? 16_000;
    for (let step = 0; step < 300; step++) {
      const read = await callTool(accessToken, "read_agent", {
        agent,
        ...(opts.limit === undefined ? {} : { limit: opts.limit }),
        ...(opts.max_chars === undefined ? {} : { max_chars: opts.max_chars }),
        ...(cursor === undefined ? {} : { cursor }),
      });
      expect(read.isError).toBeUndefined();
      const body = read.structuredContent as { entries: { type: string; text: string; ts_ms?: number }[]; truncated: boolean; older_cursor?: string };
      expect(body.entries.length).toBeLessThanOrEqual(limit);
      expect(body.entries.reduce((sum, e) => sum + e.text.length, 0)).toBeLessThanOrEqual(maxChars);
      pages.push(body.entries);
      if (body.older_cursor === undefined) {
        return { entries: pages.reverse().flat(), cursors };
      }
      expect(cursors).not.toContain(body.older_cursor);
      cursors.push(body.older_cursor);
      cursor = body.older_cursor;
    }
    throw new Error("walkWholeChat exceeded 300 steps");
  }

  function expectedFrom(turns: SimulatedTurn[]): { type: string; text: string; ts_ms?: number }[] {
    const out: { type: string; text: string; ts_ms?: number }[] = [];
    for (const turn of turns) {
      for (const e of turn.entries) {
        if (e.kind === "user" || e.kind === "reply" || e.kind === "relay" || e.kind === "summary") {
          out.push({ type: String(e.kind), text: String(e.text), ...(typeof e.ts_ms === "number" ? { ts_ms: e.ts_ms } : {}) });
        } else if (e.kind === "note") {
          const title = typeof e.title === "string" ? e.title : "";
          const body = typeof e.body === "string" ? e.body : "";
          out.push({ type: "note", text: title === "" ? body : `${title}: ${body}`, ...(typeof e.ts_ms === "number" ? { ts_ms: e.ts_ms } : {}) });
        }
      }
    }
    return out;
  }

  it("walks dense chats (13 entries/turn) by cursor with limit 20, 3 and 1: no gap or repeat", async () => {
    const denseTurns: SimulatedTurn[] = Array.from({ length: 8 }, (_, t) => ({
      entries: [
        { kind: "user", text: `u-${t}`, ts_ms: t * 20 },
        ...Array.from({ length: 12 }, (_, k) => ({ kind: "reply", text: `r-${t}-${k}`, ts_ms: t * 20 + k + 1 })),
      ],
    }));
    const host = pagedTranscriptHost(denseTurns);
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;

    for (const limit of [20, 3, 1]) {
      const walked = await walkWholeChat(tokens.access_token, agent, { limit });
      expect(walked.entries).toEqual(expectedFrom(denseTurns));
    }
  }, 60_000);

  it("walks 9000-char replies and mid-turn record cuts by cursor with limit 20, 3 and 1: no gap or repeat", async () => {
    const longTurns = makeTurns(6, (i) => `L${i}:` + "z".repeat(8997));
    const longHost = pagedTranscriptHost(longTurns);
    const midCutTurns: SimulatedTurn[] = Array.from({ length: 4 }, (_, t) => ({
      entries: [
        { kind: "user", text: `mu-${t}`, ts_ms: t * 10 },
        { kind: "reply", text: `ma-${t}:` + "a".repeat(14_000), ts_ms: t * 10 + 1 },
        { kind: "tool", text: "t".repeat(25_000) },
        { kind: "reply", text: `mb-${t}:` + "b".repeat(14_000), ts_ms: t * 10 + 2 },
        { kind: "reply", text: `mc-${t}:` + "c".repeat(14_000), ts_ms: t * 10 + 3 },
      ],
    }));
    const midCutHost = pagedTranscriptHost(midCutTurns);
    const { tokens } = await connect(accounts, [longHost, midCutHost]);

    for (const limit of [20, 3, 1]) {
      const walkedLong = await walkWholeChat(tokens.access_token, `${longHost.hostId}/t1`, { limit });
      expect(walkedLong.entries).toEqual(expectedFrom(longTurns));

      const walkedMid = await walkWholeChat(tokens.access_token, `${midCutHost.hostId}/t1`, { limit });
      expect(walkedMid.entries).toEqual(expectedFrom(midCutTurns));
      // Record indices not divisible by 5 (records per turn) prove cursors landed mid-turn.
      expect(walkedMid.cursors.some((c) => Number(c.slice(4)) % 5 !== 0)).toBe(true);
    }
  }, 60_000);

  it("keeps the first page when a later page fails with an RpcError or dropped connection", async () => {
    const turns = makeTurns(10);
    let rpcCalls = 0;
    const rpcErrHost = pagedTranscriptHost(turns, {
      onCall: () => (++rpcCalls === 2 ? { error: { code: "cursor_expired", message: "cursor expired" } } : undefined),
    });
    let dropCalls = 0;
    const dropHost = pagedTranscriptHost(turns, {
      onCall: () => (++dropCalls === 2 ? "drop" : undefined),
    });
    const firstErrHost = pagedTranscriptHost(turns, {
      onCall: () => ({ error: { code: "cursor_expired", message: "cursor expired" } }),
    });
    const { tokens } = await connect(accounts, [rpcErrHost, dropHost, firstErrHost]);

    for (const host of [rpcErrHost, dropHost]) {
      const read = await callTool(tokens.access_token, "read_agent", { agent: `${host.hostId}/t1`, limit: 20 });
      expect(read.isError).toBeUndefined();
      const body = read.structuredContent as { entries: { text: string }[]; truncated: boolean; older_cursor?: string };
      expect(body.entries).toEqual([
        { type: "user", text: "user-9", ts_ms: 19 },
        { type: "reply", text: "reply-9", ts_ms: 20 },
      ]);
      expect(body.truncated).toBe(true);
      expect(body.older_cursor).toBe("rec-18");
    }

    const firstFailed = await callTool(tokens.access_token, "read_agent", { agent: `${firstErrHost.hostId}/t1`, limit: 20 });
    expect(firstFailed.isError).toBe(true);
    expect(firstFailed.content[0]!.text).toContain("cursor_expired");
  });

  it("never hands out a cursor past entries it dropped when the smaller refetch fails", async () => {
    const turns = makeTurns(6);
    for (const failure of ["drop", { error: { code: "cursor_expired", message: "cursor expired" } }] as const) {
      let calls = 0;
      const host = pagedTranscriptHost(turns, { onCall: () => (++calls === 2 ? failure : undefined) });
      const { tokens } = await connect(accounts, [host]);
      const read = await callTool(tokens.access_token, "read_agent", { agent: `${host.hostId}/t1`, limit: 1 });
      expect(read.isError).toBeUndefined();
      const body = read.structuredContent as { entries: { text: string }[]; truncated: boolean; older_cursor?: string };
      expect(body.entries.map((entry) => entry.text)).toEqual(["reply-5"]);
      expect(body.truncated).toBe(true);
      expect(body.older_cursor).toBeUndefined();
    }
  });

  it("wait_for_reply without turn_id does not let herdr cut the turn by bytes", async () => {
    const seen: Record<string, unknown>[] = [];
    const host = pagedTranscriptHost(makeTurns(3), { onCall: (params) => (seen.push(params), undefined) });
    const { tokens } = await connect(accounts, [host]);
    await callTool(tokens.access_token, "wait_for_reply", { agent: `${host.hostId}/t1` });
    expect(seen.length).toBeGreaterThan(0);
    for (const params of seen) {
      expect(params.limit).toBe(1);
      expect(params.max_bytes).toBeUndefined();
    }
  });

  it("falls back to tail-cutting without looping when a server ignores max_bytes", async () => {
    const turns: SimulatedTurn[] = [
      ...makeTurns(2),
      {
        entries: [
          { kind: "user", text: "u-big", ts_ms: 10 },
          ...Array.from({ length: 8 }, (_, k) => ({ kind: "reply", text: `r-${k}-` + "x".repeat(200), ts_ms: 11 + k })),
        ],
      },
    ];
    const host = pagedTranscriptHost(turns, { ignoreMaxBytes: true });
    const { tokens } = await connect(accounts, [host]);
    const agent = `${host.hostId}/t1`;

    const byLimit = await callTool(tokens.access_token, "read_agent", { agent, limit: 3 });
    expect(byLimit.isError).toBeUndefined();
    const limitBody = byLimit.structuredContent as { entries: { text: string }[]; truncated: boolean; older_cursor?: string };
    expect(limitBody.entries).toHaveLength(3);
    expect(limitBody.entries[2]!.text.startsWith("r-7-")).toBe(true);
    expect(limitBody.truncated).toBe(true);
    expect(limitBody.older_cursor).toBe("rec-4");
    expect(host.calls.filter((c) => c.method === "agent.transcript").length).toBeLessThanOrEqual(2);

    host.calls.length = 0;
    const byChars = await callTool(tokens.access_token, "read_agent", { agent, limit: 20, max_chars: 300 });
    expect(byChars.isError).toBeUndefined();
    const charsBody = byChars.structuredContent as { entries: { text: string }[]; truncated: boolean; older_cursor?: string };
    expect(charsBody.entries.reduce((s, e) => s + e.text.length, 0)).toBeLessThanOrEqual(300);
    expect(charsBody.truncated).toBe(true);
    expect(host.calls.filter((c) => c.method === "agent.transcript").length).toBeLessThanOrEqual(2);
  });

  it("seeded random walk (200 cases) over turn counts, entry sizes, limit and max_chars", async () => {
    let seed = 0x5eed1234;
    const rand = (): number => {
      seed = (seed + 0x6d2b79f5) | 0;
      let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
    const pick = <T>(items: readonly T[]): T => items[Math.floor(rand() * items.length)]!;
    const randInt = (min: number, max: number): number => min + Math.floor(rand() * (max - min + 1));

    let currentRecords: Record<string, unknown>[] = [];
    const session: Session = {
      async call(_method, params) {
        return serveTranscriptRecords(currentRecords, params);
      },
      close() {},
    };
    const clock: Clock = { now: () => 1_000_000, sleep: async () => {} };

    const limits = [1, 2, 3, 5, 10, 20] as const;
    const maxCharsChoices = [256, 500, 1_500, 5_000, 16_000] as const;

    for (let c = 0; c < 200; c++) {
      const turnCount = randInt(1, 6);
      const turns: SimulatedTurn[] = [];
      let seq = 0;
      for (let t = 0; t < turnCount; t++) {
        const extraCount = randInt(0, 7);
        const entries: Record<string, unknown>[] = [{ kind: "user", text: `c${c}-u${t}-${"u".repeat(randInt(0, 40))}`, ts_ms: ++seq }];
        for (let k = 0; k < extraCount; k++) {
          const kind = pick(["reply", "reply", "reply", "tool", "note"] as const);
          const sizeClass = pick(["tiny", "small", "medium", "large"] as const);
          const len =
            sizeClass === "tiny" ? randInt(1, 20) : sizeClass === "small" ? randInt(30, 150) : sizeClass === "medium" ? randInt(300, 1200) : randInt(2000, 6000);
          if (kind === "note") {
            entries.push({ kind: "note", title: `n${k}`, body: `c${c}-${seq}-` + "n".repeat(len), ts_ms: ++seq });
          } else {
            entries.push({ kind, text: `c${c}-${seq}-` + "x".repeat(len), ts_ms: ++seq });
          }
        }
        turns.push({ entries });
      }
      currentRecords = turns.flatMap((turn) => turn.entries);
      const limit = pick(limits);
      const maxChars = pick(maxCharsChoices);

      const pages: { type: string; text: string; ts_ms?: number }[][] = [];
      const seenCursors = new Set<string>();
      let cursor: string | undefined;
      for (let step = 0; step < 200; step++) {
        const body = (await readTranscript(session, "h/t1", "t1", { entryLimit: limit, maxChars, cursor, clock })) as {
          entries: { type: string; text: string; ts_ms?: number }[];
          truncated: boolean;
          older_cursor?: string;
        };
        expect(body.entries.length).toBeLessThanOrEqual(limit);
        expect(body.entries.reduce((s, e) => s + e.text.length, 0)).toBeLessThanOrEqual(maxChars);
        pages.push(body.entries);
        if (body.older_cursor === undefined) break;
        expect(seenCursors.has(body.older_cursor)).toBe(false);
        seenCursors.add(body.older_cursor);
        cursor = body.older_cursor;
      }
      expect(cursor === undefined || pages.length < 200).toBe(true);
      const actual = pages.reverse().flat();
      const expected = expectedFrom(turns).map((e) => (e.text.length > maxChars ? { ...e, text: e.text.slice(e.text.length - maxChars) } : e));
      expect(actual).toEqual(expected);
    }
  });
});

/** Every table row and storage value of every object in `namespace`, as JSON. */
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

describe("storage", () => {
  it("holds no Noise private key or token after a full flow", async () => {
    const host = scriptedHost();
    const { tokens } = await connect(accounts, [host]);
    await callTool(tokens.access_token, "send_message", { agent: `${host.hostId}/t1`, message: "hi", client_turn_id: "dump" });
    const token = await Keyring.fromEnv(env).unseal<AccessToken>("at", tokens.access_token);
    const priv = fromB64url(token!.priv)!;
    expect(priv).toHaveLength(32);
    const hex = Array.from(priv, (byte) => byte.toString(16).padStart(2, "0")).join("");
    const forbidden = [token!.priv, hex, btoa(String.fromCharCode(...priv)), tokens.access_token, tokens.refresh_token];

    const dumps = [...(await dumpAll(env.ACCOUNTS)), ...(await dumpAll(env.REQUESTS))];
    expect(dumps.some((dump) => dump.includes(host.hostId))).toBe(true);
    for (const dump of dumps) {
      for (const secret of forbidden) expect(dump).not.toContain(secret);
      expect(dump).not.toContain(String.fromCharCode(...priv));
    }
  });
});
