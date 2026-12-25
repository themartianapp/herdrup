// Test doubles for the two services the gateway calls, and a full OAuth flow.
//
// The relay double stands in for herdrup-guest: each /v1/guest/:host_id upgrade becomes a
// WebSocketPair whose far end runs herdr's half of the guest handshake (the IK responder, on the
// gateway's own Noise state, as herdrup-desktop's test/webguestResponder.ts does) and a scripted
// herdr that answers request lines. noise.test.ts pins the responder to herdr's vector first.

import { SELF, env } from "cloudflare:test";
import { x25519 } from "@noble/curves/ed25519.js";
import { expect } from "vitest";
import { b64url, fromUtf8, sha256b64, utf8 } from "../src/bytes";
import { CipherState, concat, guestPrologue, MAX_NOISE_PLAINTEXT, PROTOCOL_NAME, SymmetricState } from "../src/noise";

export class Responder {
  #ss = new SymmetricState(PROTOCOL_NAME);
  #s: Uint8Array;
  #e: Uint8Array | undefined;
  #re = new Uint8Array(0);
  guestPublic: Uint8Array = new Uint8Array(0);

  constructor(hostID: string, staticSecret: Uint8Array, ephemeralSecret?: Uint8Array) {
    this.#s = staticSecret;
    this.#e = ephemeralSecret;
    this.#ss.mixHash(guestPrologue(hostID));
    this.#ss.mixHash(x25519.getPublicKey(staticSecret));
  }

  /** -> e, es, s, ss */
  readHello(message: Uint8Array): Uint8Array {
    this.#re = message.slice(0, 32);
    this.#ss.mixHash(this.#re);
    this.#ss.mixKey(x25519.getSharedSecret(this.#s, this.#re));
    this.guestPublic = this.#ss.decryptAndHash(message.subarray(32, 80));
    this.#ss.mixKey(x25519.getSharedSecret(this.#s, this.guestPublic));
    return this.#ss.decryptAndHash(message.subarray(80));
  }

  /** <- e, ee, se; then the host's send and receive ciphers. */
  writeReply(payload: Uint8Array): { message: Uint8Array; send: CipherState; receive: CipherState; hash: Uint8Array } {
    const e = this.#e ?? x25519.utils.randomSecretKey();
    const ePublic = x25519.getPublicKey(e);
    this.#ss.mixHash(ePublic);
    this.#ss.mixKey(x25519.getSharedSecret(e, this.#re));
    this.#ss.mixKey(x25519.getSharedSecret(e, this.guestPublic));
    const message = concat(ePublic, this.#ss.encryptAndHash(payload));
    const [initiatorSend, initiatorReceive] = this.#ss.split();
    return { message, send: initiatorReceive, receive: initiatorSend, hash: this.#ss.h };
  }
}

/** A reply, or `drop`: the machine closes the socket without answering. */
export type Answer = { result: Record<string, unknown> } | { error: { code: string; message: string } } | "drop";

/** A scripted herdr on one machine. */
export interface FakeHost {
  hostId: string;
  secret: Uint8Array;
  nodePub: string;
  /** The admission reply; herdr's MCP admission by default. */
  admission: Record<string, unknown>;
  /** Answers one request line. */
  answer: (method: string, params: Record<string, unknown>) => Answer | Promise<Answer>;
  /** Every request, in order. */
  calls: { method: string; params: Record<string, unknown> }[];
  /** The device keys and hellos of every handshake. */
  hellos: { guestPublic: string; hello: unknown }[];
  /** The account header (X-Herdr-Mcp-Account) of every upgrade. */
  relayAccounts: (string | null)[];
  /** CF-Connecting-IP of every upgrade: the gateway sends none. */
  ips: (string | null)[];
  /** Refuse the upgrade itself: accept and close with this code, as the relay does. */
  refuseWith?: number;
}

export function fakeHost(answer: FakeHost["answer"]): FakeHost {
  const secret = x25519.utils.randomSecretKey();
  return {
    hostId: b64url(crypto.getRandomValues(new Uint8Array(16))),
    secret,
    nodePub: b64url(x25519.getPublicKey(secret)),
    admission: { mode: "mcp", grant_id: "g", label: "Claude", machine_label: "Mac", features: { multi_request: true } },
    answer,
    calls: [],
    hellos: [],
    relayAccounts: [],
    ips: [],
  };
}

export class MockRelay {
  readonly hosts = new Map<string, FakeHost>();
  connects = 0;

  add(host: FakeHost): FakeHost {
    this.hosts.set(host.hostId, host);
    return host;
  }

  async fetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
    const request = new Request(input, init);
    const match = /^\/v1\/guest\/([A-Za-z0-9_-]{22})$/.exec(new URL(request.url).pathname);
    if (match === null || request.headers.get("Upgrade") !== "websocket") return new Response("bad", { status: 400 });
    this.connects++;
    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    server.accept();
    const host = this.hosts.get(match[1]!);
    // The relay accepts every upgrade and refuses by closing; here the close follows the hello.
    if (host === undefined || host.refuseWith !== undefined) {
      const code = host?.refuseWith ?? 4503;
      server.addEventListener("message", () => server.close(code, code === 4429 ? "rate_limited" : code === 4504 ? "host_busy" : "host_offline"));
      return new Response(null, { status: 101, webSocket: client });
    }
    host.relayAccounts.push(request.headers.get("X-Herdr-Mcp-Account"));
    host.ips.push(request.headers.get("CF-Connecting-IP"));
    const responder = new Responder(host.hostId, host.secret);
    let ciphers: { send: CipherState; receive: CipherState } | null = null;
    let pending = "";
    let chain = Promise.resolve();
    server.addEventListener("message", (event) => {
      const data: unknown = event.data;
      chain = chain.then(async () => {
        if (!(data instanceof Blob)) throw new Error("the mock relay expects binary frames as Blobs");
        const bytes = new Uint8Array(await data.arrayBuffer());
        if (ciphers === null) {
          let helloBytes: Uint8Array;
          try {
            helloBytes = responder.readHello(bytes);
          } catch {
            // herdr drops a handshake it cannot read.
            server.close(1011, "handshake failed");
            return;
          }
          const hello: unknown = JSON.parse(fromUtf8(helloBytes));
          host.hellos.push({ guestPublic: b64url(responder.guestPublic), hello });
          const reply = responder.writeReply(utf8(JSON.stringify(host.admission)));
          ciphers = { send: reply.send, receive: reply.receive };
          server.send(reply.message);
          if (host.admission.ok === false) server.close(1000, "refused");
          return;
        }
        pending += fromUtf8(ciphers.receive.decryptWithAd(new Uint8Array(0), bytes));
        const lines = pending.split("\n");
        pending = lines.pop() ?? "";
        for (const line of lines) {
          const request = JSON.parse(line) as { id: string; method: string; params: Record<string, unknown> };
          host.calls.push({ method: request.method, params: request.params });
          const answer = await host.answer(request.method, request.params);
          if (answer === "drop") {
            server.close(1011, "gone");
            return;
          }
          const replyBytes = utf8(JSON.stringify({ id: request.id, ...answer }) + "\n");
          for (let at = 0; at < replyBytes.length; at += MAX_NOISE_PLAINTEXT) {
            server.send(ciphers.send.encryptWithAd(new Uint8Array(0), replyBytes.subarray(at, at + MAX_NOISE_PLAINTEXT)));
          }
        }
      });
    });
    return new Response(null, { status: 101, webSocket: client });
  }
}

/** The account service double: bearer -> account id. */
export class MockAccounts {
  readonly tokens = new Map<string, string>();

  async fetch(input: RequestInfo | URL, init?: RequestInit): Promise<Response> {
    const request = new Request(input, init);
    if (new URL(request.url).pathname !== "/v1/account") return new Response("not found", { status: 404 });
    const token = /^Bearer (.+)$/.exec(request.headers.get("Authorization") ?? "")?.[1];
    const account = token === undefined ? undefined : this.tokens.get(token);
    if (account === undefined) return Response.json({ error: "invalid_token" }, { status: 401 });
    return Response.json({ account_id: account, created_ms: 1 });
  }
}

/** Installs fresh doubles on the env the Worker reads. */
export function installDoubles(): { relay: MockRelay; accounts: MockAccounts } {
  const relay = new MockRelay();
  const accounts = new MockAccounts();
  const bindings = env as unknown as Record<string, unknown>;
  bindings.RELAY = relay;
  bindings.ACCOUNTS_SVC = accounts;
  return { relay, accounts };
}

export const ORIGIN = "https://mcp.herdrup.app";
export const REDIRECT = "https://claude.ai/api/mcp/auth_callback";

export async function registerClient(redirectUris: string[] = [REDIRECT], name = "Claude"): Promise<string> {
  const response = await SELF.fetch(`${ORIGIN}/oauth/register`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "CF-Connecting-IP": "203.0.113.1" },
    body: JSON.stringify({ client_name: name, redirect_uris: redirectUris, token_endpoint_auth_method: "none" }),
  });
  expect(response.status).toBe(201);
  return ((await response.json()) as { client_id: string }).client_id;
}

export async function pkce(): Promise<{ verifier: string; challenge: string }> {
  const verifier = b64url(crypto.getRandomValues(new Uint8Array(32)));
  return { verifier, challenge: await sha256b64(verifier) };
}

export interface Pending {
  rid: string;
  cookie: string;
  clientId: string;
  verifier: string;
  redirectUri: string;
  html: string;
}

export function authorizeUrl(params: Record<string, string>): string {
  return `${ORIGIN}/oauth/authorize?${new URLSearchParams(params)}`;
}

export async function startAuthorization(clientId: string, redirectUri = REDIRECT, extra: Record<string, string> = {}): Promise<Pending> {
  const { verifier, challenge } = await pkce();
  const response = await SELF.fetch(
    authorizeUrl({
      client_id: clientId,
      redirect_uri: redirectUri,
      response_type: "code",
      code_challenge: challenge,
      code_challenge_method: "S256",
      state: "st-123",
      resource: `${ORIGIN}/mcp`,
      ...extra,
    }),
    { redirect: "manual", headers: { "CF-Connecting-IP": "203.0.113.1" } },
  );
  expect(response.status).toBe(200);
  const html = await response.text();
  const rid = /request=([A-Za-z0-9_-]{22})/.exec(html)?.[1];
  const cookie = response.headers.get("Set-Cookie")?.split(";")[0];
  expect(rid).toBeDefined();
  expect(cookie).toBeDefined();
  return { rid: rid!, cookie: cookie!, clientId, verifier, redirectUri, html };
}

export function appFetch(path: string, token: string, init: RequestInit = {}): Promise<Response> {
  return SELF.fetch(`${ORIGIN}${path}`, {
    ...init,
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", "CF-Connecting-IP": "203.0.113.2", ...(init.headers as Record<string, string> | undefined) },
  });
}

export function machineFor(host: FakeHost, agentCount = 2) {
  return {
    host_id: host.hostId,
    node_pub: host.nodePub,
    relay_url: "https://guest.herdrup.app",
    grant_id: b64url(crypto.getRandomValues(new Uint8Array(16))),
    machine_label: `Mac ${host.hostId.slice(0, 4)}`,
    agent_count: agentCount,
  };
}

/** The human code the authorize page shows, which the owner types into the app. */
export function humanCodeOf(pending: Pending): string {
  const code = /<p class="code">([A-Z0-9]{8})<\/p>/.exec(pending.html)?.[1];
  expect(code).toBeDefined();
  return code!;
}

export async function approve(pending: Pending, appToken: string, hosts: FakeHost[], label = "Claude on Mac", code = humanCodeOf(pending)): Promise<Response> {
  return appFetch(`/v1/mcp/requests/${pending.rid}/approve`, appToken, {
    method: "POST",
    body: JSON.stringify({ label, code, machines: hosts.map((host) => machineFor(host)) }),
  });
}

export async function continueToCode(pending: Pending): Promise<string> {
  const response = await SELF.fetch(`${ORIGIN}/oauth/authorize/${pending.rid}/continue`, {
    redirect: "manual",
    headers: { Cookie: pending.cookie, "CF-Connecting-IP": "203.0.113.1" },
  });
  expect(response.status).toBe(302);
  const location = new URL(response.headers.get("Location")!);
  expect(location.origin + location.pathname).toBe(pending.redirectUri.split("?")[0]);
  expect(location.searchParams.get("state")).toBe("st-123");
  expect(location.searchParams.get("iss")).toBe(ORIGIN);
  return location.searchParams.get("code")!;
}

export function tokenRequest(params: Record<string, string>): Promise<Response> {
  return SELF.fetch(`${ORIGIN}/oauth/token`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded", "CF-Connecting-IP": "203.0.113.1" },
    body: new URLSearchParams(params).toString(),
  });
}

export function redeemCode(pending: Pending, code: string, overrides: Record<string, string> = {}): Promise<Response> {
  return tokenRequest({
    grant_type: "authorization_code",
    code,
    client_id: pending.clientId,
    redirect_uri: pending.redirectUri,
    code_verifier: pending.verifier,
    resource: `${ORIGIN}/mcp`,
    ...overrides,
  });
}

export interface Tokens {
  access_token: string;
  refresh_token: string;
  expires_in: number;
  token_type: string;
}

/** The whole flow: register, authorize, approve in the app as `account`, continue, redeem. */
export async function connect(accounts: MockAccounts, hosts: FakeHost[], account = `acct-${crypto.randomUUID()}`): Promise<{ tokens: Tokens; pending: Pending; appToken: string; devicePub: string }> {
  const appToken = `app-${account}`;
  accounts.tokens.set(appToken, account);
  const clientId = await registerClient();
  const pending = await startAuthorization(clientId);
  const view = await appFetch(`/v1/mcp/requests/${pending.rid}`, appToken);
  expect(view.status).toBe(200);
  const { device_pub } = (await view.json()) as { device_pub: string };
  expect((await approve(pending, appToken, hosts)).status).toBe(200);
  const code = await continueToCode(pending);
  const response = await redeemCode(pending, code);
  expect(response.status).toBe(200);
  return { tokens: (await response.json()) as Tokens, pending, appToken, devicePub: device_pub };
}

let rpcId = 0;

export async function mcp(token: string | null, body: unknown, headers: Record<string, string> = {}): Promise<Response> {
  return SELF.fetch(`${ORIGIN}/mcp`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Accept: "application/json, text/event-stream",
      "CF-Connecting-IP": "198.51.100.7",
      ...(token === null ? {} : { Authorization: `Bearer ${token}` }),
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

/** tools/call through the Worker; the tool result. */
export async function callTool(token: string, name: string, args: Record<string, unknown> = {}): Promise<{ isError?: boolean; structuredContent?: Record<string, unknown>; content: { text: string }[] }> {
  const response = await mcp(token, { jsonrpc: "2.0", id: ++rpcId, method: "tools/call", params: { name, arguments: args } });
  expect(response.status).toBe(200);
  const body = (await response.json()) as { result: { isError?: boolean; structuredContent?: Record<string, unknown>; content: { text: string }[] } };
  return body.result;
}
