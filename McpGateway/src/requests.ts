// McpRequest: one Durable Object per pending authorization, named by its 128-bit request id.
// It lives at most 15 minutes: an alarm deletes everything at expiry, and redeeming its code
// deletes it at once. An approval that expires unredeemed is first recorded as an ended
// connection on the account (accounts.ts), because the app already created its herdr grants. It never holds a key or a token: the connection's Noise secret is derived
// from the seal key named by `kid` and the request id (seal.ts), and the browser binding is the
// SHA-256 of the cookie secret.

import { DurableObject } from "cloudflare:workers";
import { accountStub, type ConnectionInput, type ConnectionMachine } from "./accounts";
import { constantTimeEqual, sha256b64 } from "./bytes";
import type { Env } from "./env";

/** Wrong human codes the app may send for one request before it is denied. */
export const MAX_CODE_ATTEMPTS = 5;

export type RequestState = "pending" | "approved" | "denied" | "code_issued";

/** A machine as the app approved it. */
export interface ApprovedMachine {
  host_id: string;
  node_pub: string;
  relay_url: string;
  grant_id: string;
  machine_label: string;
  agent_count: number;
}

export interface RequestInit {
  rid: string;
  kid: string;
  client_id: string;
  client_name: string;
  redirect_uri: string;
  code_challenge: string;
  state: string | null;
  resource: string;
  cookie_hash: string;
  human_code: string;
  created_ms: number;
  expires_ms: number;
}

interface RequestRecord extends RequestInit {
  status: RequestState;
  account: string | null;
  label: string | null;
  machines: ApprovedMachine[] | null;
  jti: string | null;
  code_exp: number | null;
  code_attempts: number;
}

/** What redeeming a code hands the token endpoint. */
export interface Redeemed {
  rid: string;
  kid: string;
  client_id: string;
  client_name: string;
  redirect_uri: string;
  code_challenge: string;
  resource: string;
  account: string;
  label: string;
  machines: ApprovedMachine[];
}

export type ApproveOutcome = { outcome: "ok" } | { outcome: "not_pending" } | { outcome: "wrong_code"; attempts_left: number };

/** What a token call presents with a code, ordinary or an invite's. */
export interface RedemptionProof {
  client_id: string | null;
  redirect_uri: string | null;
  /** SHA-256 of a well-formed code_verifier; null when it is missing or malformed. */
  verifier_hash: string | null;
  /** Whether a `resource` sent names this authorization's resource (or none was sent). */
  resource_ok: boolean;
}

/** Why a code redemption does not match its authorization; null when it does. The one place
 *  both flows check a redemption. */
export function proofMismatch(authorization: { client_id: string; redirect_uri: string; code_challenge: string }, proof: RedemptionProof): string | null {
  if (proof.client_id !== authorization.client_id) return "client_id does not match the authorization";
  if (proof.redirect_uri !== authorization.redirect_uri) return "redirect_uri does not match the authorization";
  if (!proof.resource_ok) return "resource does not match the authorization";
  if (proof.verifier_hash === null) return "code_verifier is missing or malformed";
  if (!constantTimeEqual(proof.verifier_hash, authorization.code_challenge)) return "code_verifier does not match the code_challenge";
  return null;
}

/** Machines as a connection lists them, without their route. */
export const connectionMachines = (machines: ConnectionMachine[]): ConnectionMachine[] =>
  machines.map(({ host_id, machine_label, grant_id, agent_count }) => ({ host_id, machine_label, grant_id, agent_count }));

/** The connection an approval makes, as the account records it. */
export async function connectionInput(approval: { label: string; client_name: string; client_id: string; machines: ApprovedMachine[] }): Promise<ConnectionInput> {
  return {
    label: approval.label,
    client_name: approval.client_name,
    client_hash: await sha256b64(approval.client_id),
    machines: connectionMachines(approval.machines),
  };
}

export type StatusView = "pending" | "approved" | "denied" | "expired" | "forbidden";

export class McpRequest extends DurableObject<Env> {
  readonly #sql: SqlStorage;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.#sql = ctx.storage.sql;
  }

  /** deleteAll drops the table too, so every access recreates it first. */
  #table(): void {
    this.#sql.exec("CREATE TABLE IF NOT EXISTS request (one INTEGER PRIMARY KEY CHECK (one = 1), record TEXT NOT NULL)");
  }

  #load(now: number): RequestRecord | null {
    this.#table();
    const row = this.#sql.exec<{ record: string }>("SELECT record FROM request").toArray()[0];
    if (row === undefined) return null;
    const record = JSON.parse(row.record) as RequestRecord;
    return record.expires_ms > now ? record : null;
  }

  #save(record: RequestRecord): void {
    this.#sql.exec("INSERT OR REPLACE INTO request (one, record) VALUES (1, ?)", JSON.stringify(record));
  }

  async init(init: RequestInit): Promise<void> {
    this.#table();
    if (this.#sql.exec("SELECT 1 FROM request").toArray().length > 0) throw new Error("request id reused");
    this.#save({ ...init, status: "pending", account: null, label: null, machines: null, jti: null, code_exp: null, code_attempts: 0 });
    await this.ctx.storage.setAlarm(init.expires_ms);
  }

  /** The pending request as the app shows it; null once it is approved, denied or expired.
   *  Never the human code: the owner types it from the page into the app (approve). */
  view(now: number): { client_name: string; redirect_uri: string; kid: string; expires_ms: number } | null {
    const record = this.#load(now);
    if (record === null || record.status !== "pending") return null;
    return { client_name: record.client_name, redirect_uri: record.redirect_uri, kid: record.kid, expires_ms: record.expires_ms };
  }

  /** The request's state for the browser holding the cookie whose hash is `cookieHash`. */
  status(cookieHash: string, now: number): StatusView {
    const record = this.#load(now);
    if (record === null) return "expired";
    if (record.cookie_hash !== cookieHash) return "forbidden";
    return record.status === "code_issued" ? "approved" : record.status;
  }

  /** Approves when `code` is the human code the authorize page shows. That proves only that the
   *  owner got it from someone who has the page open, not that the owner sees it. Each wrong code
   *  counts; the last allowed one denies the request, and the browser gets access_denied. */
  approve(account: string, label: string, machines: ApprovedMachine[], code: string, now: number): ApproveOutcome {
    const record = this.#load(now);
    if (record === null || record.status !== "pending") return { outcome: "not_pending" };
    if (!constantTimeEqual(code, record.human_code)) {
      const attempts = record.code_attempts + 1;
      this.#save({ ...record, code_attempts: attempts, status: attempts >= MAX_CODE_ATTEMPTS ? "denied" : "pending" });
      return { outcome: "wrong_code", attempts_left: Math.max(MAX_CODE_ATTEMPTS - attempts, 0) };
    }
    this.#save({ ...record, status: "approved", account, label, machines });
    return { outcome: "ok" };
  }

  deny(now: number): "ok" | "not_pending" {
    const record = this.#load(now);
    if (record === null || record.status !== "pending") return "not_pending";
    this.#save({ ...record, status: "denied" });
    return "ok";
  }

  /** For /continue: once approved, records `jti` as the one live code (replacing an unredeemed
   *  earlier one) and returns where to send the browser. A denied request is consumed. */
  async issueCode(
    cookieHash: string,
    jti: string,
    codeExp: number,
    now: number,
  ): Promise<{ outcome: "issued" | "denied"; redirect_uri: string; state: string | null } | { outcome: "pending" | "expired" | "forbidden" }> {
    const record = this.#load(now);
    if (record === null) return { outcome: "expired" };
    if (record.cookie_hash !== cookieHash) return { outcome: "forbidden" };
    if (record.status === "pending") return { outcome: "pending" };
    if (record.status === "denied") {
      await this.#erase();
      return { outcome: "denied", redirect_uri: record.redirect_uri, state: record.state };
    }
    this.#save({ ...record, status: "code_issued", jti, code_exp: codeExp });
    return { outcome: "issued", redirect_uri: record.redirect_uri, state: record.state };
  }

  /** Single use: the first call with the live code's `jti` gets the approval and erases the
   *  request, whatever the caller's later checks (PKCE, client, redirect) decide. */
  async redeem(jti: string, now: number): Promise<Redeemed | null> {
    const record = this.#load(now);
    if (record === null || record.status !== "code_issued" || record.jti !== jti || (record.code_exp ?? 0) <= now) return null;
    await this.#erase();
    if (record.account === null || record.label === null || record.machines === null) return null;
    return {
      rid: record.rid,
      kid: record.kid,
      client_id: record.client_id,
      client_name: record.client_name,
      redirect_uri: record.redirect_uri,
      code_challenge: record.code_challenge,
      resource: record.resource,
      account: record.account,
      label: record.label,
      machines: record.machines,
    };
  }

  async #erase(): Promise<void> {
    await this.ctx.storage.deleteAlarm();
    await this.ctx.storage.deleteAll();
  }

  /** Expiry. An approval nobody redeemed is recorded as an ended connection first: the app
   *  created herdr grants for it, and this is the only record of them left. */
  override async alarm(): Promise<void> {
    this.#table();
    const row = this.#sql.exec<{ record: string }>("SELECT record FROM request").toArray()[0];
    const record = row === undefined ? null : (JSON.parse(row.record) as RequestRecord);
    if (record !== null && (record.status === "approved" || record.status === "code_issued") && record.account !== null && record.label !== null && record.machines !== null) {
      const input = await connectionInput({ label: record.label, client_name: record.client_name, client_id: record.client_id, machines: record.machines });
      await accountStub(this.env, record.account).recordEnded(record.rid, input, "expired_unredeemed", Date.now());
    }
    await this.ctx.storage.deleteAll();
  }
}
