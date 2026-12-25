// One short MCP session with one machine: a WebSocket to the relay (herdrup-guest, through the
// RELAY service binding), the Noise IK handshake as the connection's device key with the hello
// {"v":1,"mode":"mcp"}, then "\n"-delimited JSON-RPC lines both ways, as herdr's MCP gate
// (src/guest/mcp.rs, src/api/server/guest_gate.rs) and the web guest's transport speak them.

import { x25519 } from "@noble/curves/ed25519.js";
import { fromB64url, fromUtf8, utf8 } from "./bytes";
import type { Env } from "./env";
import { isRecord, log } from "./http";
import { Initiator, MAX_NOISE_MESSAGE, MAX_NOISE_PLAINTEXT, type NoiseSession } from "./noise";
import type { TokenMachine } from "./tokens";

export const RPC_TIMEOUT_MS = 20_000;
/** herdrup-guest's GATEWAY_ACCOUNT_HEADER: which account's connect budget a relay upgrade spends. */
export const GATEWAY_ACCOUNT_HEADER = "X-Herdr-Mcp-Account";
const HELLO = utf8(JSON.stringify({ v: 1, mode: "mcp" }));
const REVOKED = "access was revoked in HerdrUp";

/** A failure the MCP client sees as the tool's error text. */
export class ToolError extends Error {}

/** The machine did not answer before the call's deadline. */
export class TimeoutError extends ToolError {
  constructor() {
    super("the machine did not answer in time");
  }
}

/** herdr's admission refusals (src/guest/mcp.rs) and the relay's refusals as tool errors. */
function refusal(code: string): ToolError {
  switch (code) {
    case "guest_revoked":
    case "guest_not_found":
    case "guest_expired":
    case "mcp_expired":
      return new ToolError(REVOKED);
    case "mcp_busy":
    case "busy":
    case "host_busy":
      return new ToolError("the machine is busy, try again shortly");
    case "host_offline":
      return new ToolError("the machine is offline");
    case "rate_limited":
      return new ToolError("too many connections to the machine right now, try again in a minute");
    default:
      return new ToolError(`the machine refused the connection (${code})`);
  }
}

/** A close before the session finished. 4000 + HTTP status are the relay's refusals. */
function closeError(code: number, reason: string): ToolError {
  if (code === 4429) return refusal("rate_limited");
  if (code === 4503 || code === 1001) return refusal("host_offline");
  if (code === 4504) return refusal("host_busy");
  if (reason === "guest_revoked") return new ToolError(REVOKED);
  return new ToolError("the connection to the machine closed");
}

/** herdr's error codes on a request as tool errors. */
export function rpcError(code: string, message: string): ToolError {
  switch (code) {
    case "guest_forbidden":
      return new ToolError("agent is not shared with this connection");
    case "guest_paused":
      return new ToolError("agent is not running");
    case "guest_revoked":
      return new ToolError(REVOKED);
    default:
      return new ToolError(`herdr error ${code}: ${message}`);
  }
}

export class RpcError extends Error {
  constructor(readonly code: string, message: string) {
    super(message);
  }
}

type Frame = { kind: "data"; bytes: Uint8Array } | { kind: "close"; code: number; reason: string };

/** Pull-based reader over a WebSocket's binary frames. */
class Inbox {
  #queue: Frame[] = [];
  #wake: (() => void) | null = null;
  closed: Frame | null = null;

  push(frame: Frame): void {
    if (this.closed !== null) return;
    if (frame.kind === "close") this.closed = frame;
    this.#queue.push(frame);
    this.#wake?.();
  }

  async next(deadline: number): Promise<Frame | "timeout"> {
    for (;;) {
      const frame = this.#queue.shift();
      if (frame !== undefined) return frame;
      const wait = deadline - Date.now();
      if (wait <= 0) return "timeout";
      const { promise, resolve } = Promise.withResolvers<void>();
      this.#wake = resolve;
      const timer = setTimeout(resolve, wait);
      await promise;
      clearTimeout(timer);
      this.#wake = null;
    }
  }
}

export interface Session {
  call(method: string, params: Record<string, unknown>, timeoutMs?: number): Promise<Record<string, unknown>>;
  close(): void;
}

class McpSession implements Session {
  #next = 1;
  #pendingChunks: string[] = [];
  #lines: string[] = [];
  #decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });

  constructor(
    private readonly ws: WebSocket,
    private readonly inbox: Inbox,
    private readonly noise: NoiseSession,
    private readonly timeoutMs: number,
  ) {}

  #send(text: string): void {
    const bytes = utf8(text);
    for (let at = 0; at < bytes.length; at += MAX_NOISE_PLAINTEXT) {
      this.ws.send(this.noise.encrypt(bytes.subarray(at, at + MAX_NOISE_PLAINTEXT)));
    }
  }

  async #line(deadline: number): Promise<string> {
    for (;;) {
      const line = this.#lines.shift();
      if (line !== undefined) return line;
      const frame = await this.inbox.next(deadline);
      if (frame === "timeout") throw new TimeoutError();
      if (frame.kind === "close") throw closeError(frame.code, frame.reason);
      let text: string;
      try {
        text = this.#decoder.decode(this.noise.decrypt(frame.bytes), { stream: true });
      } catch {
        throw new ToolError("the machine sent an unreadable reply");
      }
      if (!text.includes("\n")) {
        if (text.length > 0) this.#pendingChunks.push(text);
        continue;
      }
      const combined = this.#pendingChunks.length === 0 ? text : this.#pendingChunks.join("") + text;
      this.#pendingChunks = [];
      const parts = combined.split("\n");
      const tail = parts.pop() ?? "";
      if (tail.length > 0) this.#pendingChunks.push(tail);
      for (const part of parts) {
        if (part.length > 0) this.#lines.push(part);
      }
    }
  }

  async call(method: string, params: Record<string, unknown>, timeoutMs?: number): Promise<Record<string, unknown>> {
    const id = String(this.#next++);
    this.#send(JSON.stringify({ id, method, params }) + "\n");
    const deadline = Date.now() + (timeoutMs ?? this.timeoutMs);
    for (;;) {
      let reply: unknown;
      try {
        reply = JSON.parse(await this.#line(deadline));
      } catch (error) {
        if (error instanceof ToolError) throw error;
        throw new ToolError("the machine sent an unreadable reply");
      }
      if (!isRecord(reply) || reply.id !== id) continue;
      if (isRecord(reply.error)) {
        throw new RpcError(String(reply.error.code ?? "error"), String(reply.error.message ?? ""));
      }
      if (!isRecord(reply.result)) throw new ToolError("the machine sent an unreadable reply");
      return reply.result;
    }
  }

  close(): void {
    try {
      this.ws.close(1000, "done");
    } catch {
      // Already closed by the other side.
    }
  }
}

export interface OpenOptions {
  /** The HerdrUp account the connection belongs to. herdrup-guest's McpGatewayRelay entrypoint
   *  (the RELAY binding) limits gateway connects per account, not per the AI app's shared IP. */
  account: string;
  timeoutMs?: number;
}

/** Opens an admitted MCP session with `machine` as the device key `secret`. Throws ToolError. */
export async function openSession(env: Env, machine: TokenMachine, secret: Uint8Array, options: OpenOptions): Promise<Session> {
  const timeoutMs = options.timeoutMs ?? RPC_TIMEOUT_MS;
  const hostPublicKey = fromB64url(machine.node_pub);
  if (hostPublicKey === null || hostPublicKey.length !== 32) throw new ToolError("the machine's key is malformed");
  let response: Response;
  try {
    response = await env.RELAY.fetch(`${machine.relay_url}/v1/guest/${machine.host_id}`, {
      headers: { Upgrade: "websocket", [GATEWAY_ACCOUNT_HEADER]: options.account },
    });
  } catch {
    log("relay", "unreachable");
    throw new ToolError("the relay is unreachable");
  }
  const ws = response.webSocket;
  if (response.status !== 101 || ws === null) {
    const code = response.headers.get("X-Herdr-Guest-Error");
    log("relay", "refused", response.status);
    await response.body?.cancel();
    if (code !== null) throw refusal(code);
    if (response.status === 429) throw refusal("rate_limited");
    if (response.status === 503) throw refusal("host_offline");
    throw new ToolError("the relay refused the connection");
  }
  const inbox = new Inbox();
  ws.accept();
  // Binary frames arrive as Blobs under the standard binaryType default (compatibility flag
  // websocket_standard_binary_type); reading one is async, so frames queue through `order`.
  let order = Promise.resolve();
  const enqueue = (frame: () => Frame | Promise<Frame>): void => {
    order = order.then(async () => inbox.push(await frame()));
  };
  ws.addEventListener("message", (event) => {
    const data: unknown = event.data;
    if (data instanceof Blob) enqueue(async () => ({ kind: "data", bytes: new Uint8Array(await data.arrayBuffer()) }));
    else if (data instanceof ArrayBuffer) enqueue(() => ({ kind: "data", bytes: new Uint8Array(data) }));
    else enqueue(() => ({ kind: "close", code: 1003, reason: "text frame" }));
  });
  ws.addEventListener("close", (event) => enqueue(() => ({ kind: "close", code: event.code, reason: event.reason })));
  ws.addEventListener("error", () => enqueue(() => ({ kind: "close", code: 1006, reason: "" })));

  try {
    const initiator = new Initiator({
      hostID: machine.host_id,
      hostPublicKey,
      staticKey: { publicKey: x25519.getPublicKey(secret), dh: async (peer) => x25519.getSharedSecret(secret, peer) },
    });
    ws.send(await initiator.writeHello(HELLO));
    const frame = await inbox.next(Date.now() + timeoutMs);
    if (frame === "timeout") throw new ToolError("the machine did not answer in time");
    if (frame.kind === "close") throw closeError(frame.code, frame.reason);
    if (frame.bytes.length > MAX_NOISE_MESSAGE) throw new ToolError("the machine sent an unreadable reply");
    let admission: unknown;
    let session: NoiseSession;
    try {
      const reply = await initiator.readReply(frame.bytes);
      session = reply.session;
      admission = JSON.parse(fromUtf8(reply.payload));
    } catch {
      // A reply that fails to decrypt is not from the host the grant names.
      throw new ToolError("the machine could not be verified");
    }
    if (!isRecord(admission)) throw new ToolError("the machine sent an unreadable reply");
    if (admission.ok === false) {
      log("relay", "not_admitted");
      throw refusal(typeof admission.error === "string" ? admission.error : "refused");
    }
    if (admission.mode !== "mcp") throw new ToolError("the machine does not support AI app connections; update herdr");
    return new McpSession(ws, inbox, session, timeoutMs);
  } catch (error) {
    try {
      ws.close(1000, "done");
    } catch {
      // Already closed.
    }
    throw error;
  }
}
