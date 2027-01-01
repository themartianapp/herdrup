// McpAccount: one Durable Object per HerdrUp account id. It holds the account's AI app
// connections (what GET /v1/mcp/connections shows, the refresh generation, the last use) and
// send_message's idempotency window. Never a Noise key or a token: those exist only sealed.
//
// A connection the app did not remove itself is never forgotten: the app created herdr grants
// for it, and only the app can revoke them. Whatever ends it here (the client revoking, a reused
// refresh token, 90 days idle) or keeps it from starting once the owner approved it (a failed
// code redemption, a request that expired unredeemed, the account's connection cap) leaves an
// ended row: its tokens no longer work, the app lists it with `ended_ms` and `end_reason`, and
// the app revokes its herdr grants and then deletes the row. Only that delete removes a row.

import { DurableObject } from "cloudflare:workers";
import { constantTimeEqual, randomId, sha256b64 } from "./bytes";
import { MAX_MACHINES, type Env } from "./env";
import { DRAFT_TTL_MS, INVITE_TTL_MS, MAX_INVITE_ATTEMPTS, MAX_OPEN_INVITES, type InviteAttempt } from "./invites";
import { connectionMachines, proofMismatch, type ApprovedMachine, type RedemptionProof } from "./requests";

/** A machine of a connection as the account lists it. */
export interface ConnectionMachine {
  host_id: string;
  machine_label: string;
  grant_id: string;
  agent_count: number;
}

/** A machine of a connection as its row keeps it. One approved with the connection is reached by
 *  what the tokens say; one added later is in no token, so the row carries its route. */
export type StoredMachine = ConnectionMachine | ApprovedMachine;

/** A machine to add. `replaces_grant_id` names the dead grant the connection still has for the
 *  same host, whose place this one takes. */
export interface AddedMachine extends ApprovedMachine {
  replaces_grant_id?: string;
}

export type AddMachinesOutcome = "ok" | "not_found" | "connection_ended" | "duplicate_host" | "duplicate_grant" | "too_many_machines";
export type RemoveMachineOutcome = "ok" | "not_found" | "connection_ended" | "last_machine";

/** Why a connection ended without the app removing it. */
export type EndReason =
  | "revoked_by_client"
  | "refresh_reused"
  | "idle"
  | "redemption_failed"
  | "expired_unredeemed"
  | "too_many_connections";

export interface Connection {
  cid: string;
  label: string;
  client_name: string;
  machines: ConnectionMachine[];
  created_ms: number;
  last_used_ms: number;
  /** Set once the connection ended; the app then revokes its grants and deletes it. */
  ended_ms: number | null;
  end_reason: EndReason | null;
  /** The connection's public Noise key, which a grant on another machine must name. Null until
   *  the client's first call. */
  device_pub: string | null;
  /** Whether machines can be added and removed. Also how an app knows this gateway can. */
  can_edit_machines: boolean;
}

/** What a connection is made from: the approval of one request. */
export interface ConnectionInput {
  label: string;
  client_name: string;
  client_hash: string;
  machines: ConnectionMachine[];
}

export type TurnBegin = { state: "new" } | { state: "pending" } | { state: "unknown" } | { state: "done"; result: string };

/** last_used_ms moves at most once a minute, so a busy connection is not a write per call. */
const TOUCH_INTERVAL_MS = 60_000;
/** A connection unused this long can no longer refresh (the refresh token's lifetime). */
const IDLE_PRUNE_MS = 90 * 24 * 60 * 60_000;
/** send_message remembers a client_turn_id this long. */
export const TURN_TTL_MS = 10 * 60_000;
/** A turn still pending after this long belonged to a call that died. */
const TURN_STALE_MS = 90_000;
/** Live connections per account. Ended rows don't count: each needed the owner's approval. */
export const MAX_CONNECTIONS = 50;

export const accountStub = (env: Env, account: string): DurableObjectStub<McpAccount> => env.ACCOUNTS.get(env.ACCOUNTS.idFromName(account));

/** A finished, unused invite as the app lists it. Never its URL: the gateway does not have it. */
export interface InviteListing {
  invite_id: string;
  label: string;
  from: string | null;
  what: string | null;
  machines: ConnectionMachine[];
  created_ms: number;
  expires_ms: number;
}

/** A finished, unused invite as its page shows it. Never its label: that is the owner's own name
 *  for the person, in the owner's list. */
export interface InviteView {
  from: string | null;
  what: string | null;
  agent_count: number;
}

export type FinishOutcome = { outcome: "ok"; expires_ms: number } | { outcome: "not_found" } | { outcome: "not_draft" };
export type ClaimOutcome = { outcome: "issued"; redirect_uri: string; state: string | null } | { outcome: "gone" } | { outcome: "forbidden" };
export type InviteRedeemOutcome =
  | { outcome: "ok"; kid: string; machines: ApprovedMachine[]; client_hash: string; gen: number }
  | { outcome: "too_many_connections" }
  | { outcome: "mismatch"; reason: string }
  | { outcome: "invalid" };

interface InviteRow extends Record<string, SqlStorageValue> {
  invite_id: string;
  kid: string;
  label: string | null;
  from_name: string | null;
  what: string | null;
  machines: string | null;
  created_ms: number;
  expires_ms: number;
}

interface AttemptRow extends Record<string, SqlStorageValue> {
  aid: string;
  invite_id: string;
  cookie_hash: string;
  client_id: string;
  client_name: string;
  redirect_uri: string;
  code_challenge: string;
  state: string | null;
  expires_ms: number;
  jti: string | null;
  code_exp: number | null;
}

interface ConnectionRow extends Record<string, SqlStorageValue> {
  cid: string;
  label: string;
  client_name: string;
  client_hash: string;
  machines: string;
  created_ms: number;
  last_used_ms: number;
  gen: number;
  ended_ms: number | null;
  end_reason: string | null;
  device_pub: string | null;
}

export class McpAccount extends DurableObject<Env> {
  readonly #sql: SqlStorage;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.#sql = ctx.storage.sql;
    this.#sql.exec(`CREATE TABLE IF NOT EXISTS connection (
      cid TEXT PRIMARY KEY,
      label TEXT NOT NULL,
      client_name TEXT NOT NULL,
      client_hash TEXT NOT NULL,
      machines TEXT NOT NULL,
      created_ms INTEGER NOT NULL,
      last_used_ms INTEGER NOT NULL,
      gen INTEGER NOT NULL,
      ended_ms INTEGER,
      end_reason TEXT,
      device_pub TEXT
    )`);
    // Accounts from before device_pub.
    if (!this.#sql.exec("SELECT * FROM connection LIMIT 0").columnNames.includes("device_pub")) {
      this.#sql.exec("ALTER TABLE connection ADD COLUMN device_pub TEXT");
    }
    this.#sql.exec(`CREATE TABLE IF NOT EXISTS turn (
      cid TEXT NOT NULL,
      turn_key TEXT NOT NULL,
      created_ms INTEGER NOT NULL,
      result TEXT,
      sent INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (cid, turn_key)
    )`);
    // Invites (invites.ts): a draft has no label yet. Never the URL secret, only its hash's id.
    this.#sql.exec(`CREATE TABLE IF NOT EXISTS invite (
      invite_id TEXT PRIMARY KEY,
      kid TEXT NOT NULL,
      label TEXT,
      from_name TEXT,
      what TEXT,
      machines TEXT,
      created_ms INTEGER NOT NULL,
      expires_ms INTEGER NOT NULL
    )`);
    // The authorizations started on an invite's page; one holding a live code (code_exp in the
    // future) is the invite's claim, and only its browser may hold one until the code expires.
    this.#sql.exec(`CREATE TABLE IF NOT EXISTS invite_attempt (
      aid TEXT PRIMARY KEY,
      invite_id TEXT NOT NULL,
      cookie_hash TEXT NOT NULL,
      client_id TEXT NOT NULL,
      client_name TEXT NOT NULL,
      redirect_uri TEXT NOT NULL,
      code_challenge TEXT NOT NULL,
      state TEXT,
      expires_ms INTEGER NOT NULL,
      jti TEXT,
      code_exp INTEGER
    )`);
  }

  #prune(now: number): void {
    this.#sql.exec("UPDATE connection SET ended_ms = ?, end_reason = 'idle' WHERE ended_ms IS NULL AND last_used_ms < ?", now, now - IDLE_PRUNE_MS);
    this.#sql.exec("DELETE FROM turn WHERE created_ms < ? OR cid NOT IN (SELECT cid FROM connection WHERE ended_ms IS NULL)", now - TURN_TTL_MS);
    this.#pruneInvites(now);
  }

  /** Expired invites go. A finished one is recorded as an ended connection first, as an approval
   *  that expired unredeemed is: the app created herdr grants for it. */
  #pruneInvites(now: number): void {
    for (const row of this.#sql.exec<InviteRow>("SELECT * FROM invite WHERE expires_ms <= ? AND label IS NOT NULL", now)) {
      const machines = connectionMachines(JSON.parse(row.machines ?? "[]") as ApprovedMachine[]);
      this.#insert(row.invite_id, { label: row.label!, client_name: "", client_hash: "", machines }, row.expires_ms, "expired_unredeemed");
    }
    this.#sql.exec("DELETE FROM invite WHERE expires_ms <= ?", now);
    this.#sql.exec("DELETE FROM invite_attempt WHERE expires_ms <= ? OR invite_id NOT IN (SELECT invite_id FROM invite)", now);
  }

  /** The invite `inviteId` once finished and unused. */
  #ready(inviteId: string): InviteRow | undefined {
    return this.#sql.exec<InviteRow>("SELECT * FROM invite WHERE invite_id = ? AND label IS NOT NULL", inviteId).toArray()[0];
  }

  /** Whether a browser other than the one `cookieHash` names holds the invite's live code. */
  #claimedByOther(inviteId: string, cookieHash: string, now: number): boolean {
    return this.#sql
      .exec<{ cookie_hash: string }>("SELECT cookie_hash FROM invite_attempt WHERE invite_id = ? AND code_exp > ?", inviteId, now)
      .toArray()
      .some((row) => !constantTimeEqual(row.cookie_hash, cookieHash));
  }

  /** A new draft invite; its expiry, or null when the account has MAX_OPEN_INVITES open. */
  createInvite(inviteId: string, kid: string, now: number): number | null {
    this.#pruneInvites(now);
    if (this.#sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM invite").one().n >= MAX_OPEN_INVITES) return null;
    const expires = now + DRAFT_TTL_MS;
    this.#sql.exec("INSERT INTO invite (invite_id, kid, created_ms, expires_ms) VALUES (?, ?, ?, ?)", inviteId, kid, now, expires);
    return expires;
  }

  /** Finishes a draft once: from now on its link connects, for INVITE_TTL_MS. */
  finishInvite(inviteId: string, label: string, from: string | null, what: string | null, machines: ApprovedMachine[], now: number): FinishOutcome {
    this.#pruneInvites(now);
    const row = this.#sql.exec<InviteRow>("SELECT * FROM invite WHERE invite_id = ?", inviteId).toArray()[0];
    if (row === undefined) return { outcome: "not_found" };
    if (row.label !== null) return { outcome: "not_draft" };
    const expires = now + INVITE_TTL_MS;
    this.#sql.exec("UPDATE invite SET label = ?, from_name = ?, what = ?, machines = ?, expires_ms = ? WHERE invite_id = ?", label, from, what, JSON.stringify(machines), expires, inviteId);
    return { outcome: "ok", expires_ms: expires };
  }

  listInvites(now: number): InviteListing[] {
    this.#pruneInvites(now);
    return this.#sql
      .exec<InviteRow>("SELECT * FROM invite WHERE label IS NOT NULL ORDER BY created_ms, invite_id")
      .toArray()
      .map((row) => ({
        invite_id: row.invite_id,
        label: row.label!,
        from: row.from_name,
        what: row.what,
        machines: connectionMachines(JSON.parse(row.machines!) as ApprovedMachine[]),
        created_ms: row.created_ms,
        expires_ms: row.expires_ms,
      }));
  }

  /** Withdraws an unused invite, draft or finished. The app revokes its grants itself. */
  withdrawInvite(inviteId: string, now: number): boolean {
    this.#pruneInvites(now);
    const deleted = this.#sql.exec("DELETE FROM invite WHERE invite_id = ?", inviteId).rowsWritten > 0;
    this.#sql.exec("DELETE FROM invite_attempt WHERE invite_id = ?", inviteId);
    return deleted;
  }

  /** What the invite's own page shows; null once it is used, expired or withdrawn. Reads only. */
  viewInvite(inviteId: string, now: number): InviteView | null {
    const row = this.#ready(inviteId);
    if (row === undefined || row.expires_ms <= now) return null;
    const machines = JSON.parse(row.machines!) as ApprovedMachine[];
    return { from: row.from_name, what: row.what, agent_count: machines.reduce((sum, machine) => sum + machine.agent_count, 0) };
  }

  /** Starts an authorization on the invite's authorize page; the invite's view, or null when it
   *  is gone or another browser holds its live code. */
  openInvite(inviteId: string, attempt: InviteAttempt, now: number): InviteView | null {
    this.#pruneInvites(now);
    const view = this.viewInvite(inviteId, now);
    if (view === null || this.#claimedByOther(inviteId, attempt.cookie_hash, now)) return null;
    this.#sql.exec(
      "INSERT INTO invite_attempt (aid, invite_id, cookie_hash, client_id, client_name, redirect_uri, code_challenge, state, expires_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
      attempt.aid,
      inviteId,
      attempt.cookie_hash,
      attempt.client_id,
      attempt.client_name,
      attempt.redirect_uri,
      attempt.code_challenge,
      attempt.state,
      attempt.expires_ms,
    );
    // Whoever holds the link may open its page often; the oldest unclaimed authorizations give way.
    this.#sql.exec(
      "DELETE FROM invite_attempt WHERE aid IN (SELECT aid FROM invite_attempt WHERE invite_id = ? AND jti IS NULL ORDER BY expires_ms DESC LIMIT -1 OFFSET ?)",
      inviteId,
      MAX_INVITE_ATTEMPTS,
    );
    return view;
  }

  /** The Connect button: authorization `aid`, of the browser `cookieHash` names, takes the
   *  invite's one live code `jti` until `codeExp`. Another browser's live code refuses it; the
   *  same browser's earlier code is replaced, so a client that failed can start again at once. */
  claimInvite(inviteId: string, aid: string, cookieHash: string, jti: string, codeExp: number, now: number): ClaimOutcome {
    this.#pruneInvites(now);
    if (this.#ready(inviteId) === undefined) return { outcome: "gone" };
    const attempt = this.#sql.exec<AttemptRow>("SELECT * FROM invite_attempt WHERE aid = ? AND invite_id = ?", aid, inviteId).toArray()[0];
    if (attempt === undefined || !constantTimeEqual(attempt.cookie_hash, cookieHash)) return { outcome: "forbidden" };
    if (this.#claimedByOther(inviteId, cookieHash, now)) return { outcome: "gone" };
    this.#sql.exec("UPDATE invite_attempt SET jti = NULL, code_exp = NULL WHERE invite_id = ?", inviteId);
    this.#sql.exec("UPDATE invite_attempt SET jti = ?, code_exp = ?, expires_ms = MAX(expires_ms, ?) WHERE aid = ?", jti, codeExp, codeExp, aid);
    return { outcome: "issued", redirect_uri: attempt.redirect_uri, state: attempt.state };
  }

  /** Redeems the invite's live code and makes its connection `inviteId`, in one transaction: a
   *  failure part way leaves the invite and its code as they were, so the same token call can
   *  be retried. The first call with the code spends it; only one that also matches its
   *  authorization uses the invite up (a mismatch leaves the invite to its holder). Over the
   *  connection cap the connection is recorded as ended, as for any approval. */
  async redeemInvite(inviteId: string, aid: string, jti: string, proof: RedemptionProof, now: number): Promise<InviteRedeemOutcome> {
    // Hashed before anything is read, so that what follows runs without a pause.
    const clientHash = await sha256b64(proof.client_id ?? "");
    return this.ctx.storage.transactionSync((): InviteRedeemOutcome => {
      this.#prune(now);
      const invite = this.#ready(inviteId);
      const attempt = this.#sql.exec<AttemptRow>("SELECT * FROM invite_attempt WHERE aid = ? AND invite_id = ?", aid, inviteId).toArray()[0];
      if (invite === undefined || attempt === undefined || attempt.jti === null || !constantTimeEqual(attempt.jti, jti) || (attempt.code_exp ?? 0) <= now) return { outcome: "invalid" };
      this.#sql.exec("DELETE FROM invite_attempt WHERE aid = ?", aid);
      const reason = proofMismatch(attempt, proof);
      if (reason !== null) return { outcome: "mismatch", reason };
      this.#sql.exec("DELETE FROM invite WHERE invite_id = ?", inviteId);
      this.#sql.exec("DELETE FROM invite_attempt WHERE invite_id = ?", inviteId);
      const machines = JSON.parse(invite.machines!) as ApprovedMachine[];
      const input = { label: invite.label!, client_name: attempt.client_name, client_hash: clientHash, machines: connectionMachines(machines) };
      if (!this.#create(inviteId, input, now)) return { outcome: "too_many_connections" };
      return { outcome: "ok", kid: invite.kid, machines, client_hash: clientHash, gen: 1 };
    });
  }

  /** Inserts `cid` unless it exists (a retried alarm or call records it once). */
  #insert(cid: string, input: ConnectionInput, now: number, end: EndReason | null): void {
    this.#sql.exec(
      "INSERT OR IGNORE INTO connection (cid, label, client_name, client_hash, machines, created_ms, last_used_ms, gen, ended_ms, end_reason) VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, ?)",
      cid,
      input.label,
      input.client_name,
      input.client_hash,
      JSON.stringify(input.machines),
      now,
      now,
      end === null ? null : now,
      end,
    );
  }

  /** A new live connection `cid` (the request id it was approved through) at generation 1. Null
   *  when the account already has MAX_CONNECTIONS live ones: it is then recorded as ended, so
   *  the app still revokes the grants it created for it. */
  create(cid: string, input: ConnectionInput, now: number): { cid: string; gen: number } | null {
    this.#prune(now);
    return this.#create(cid, input, now) ? { cid, gen: 1 } : null;
  }

  /** Inserts `cid` live, or ended when the account is at MAX_CONNECTIONS; whether it is live. */
  #create(cid: string, input: ConnectionInput, now: number): boolean {
    const count = this.#sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM connection WHERE ended_ms IS NULL").one().n;
    const live = count < MAX_CONNECTIONS;
    this.#insert(cid, input, now, live ? null : "too_many_connections");
    return live;
  }

  /** An approval that never became a live connection, recorded ended under `cid` (its request
   *  id) so the app revokes the herdr grants it created for it. */
  recordEnded(cid: string, input: ConnectionInput, reason: EndReason, now: number): void {
    this.#insert(cid, input, now, reason);
  }

  /** The machines `cid` reaches now and its public key if known, touching its last use (coalesced
   *  to once a minute). Null unless it is live. */
  use(cid: string, now: number): { machines: StoredMachine[]; device_pub: string | null } | null {
    const row = this.#sql
      .exec<{ last_used_ms: number; machines: string; device_pub: string | null }>("SELECT last_used_ms, machines, device_pub FROM connection WHERE cid = ? AND ended_ms IS NULL", cid)
      .toArray()[0];
    if (row === undefined) return null;
    if (now - row.last_used_ms >= TOUCH_INTERVAL_MS) this.#sql.exec("UPDATE connection SET last_used_ms = ? WHERE cid = ?", now, cid);
    return { machines: JSON.parse(row.machines) as StoredMachine[], device_pub: row.device_pub };
  }

  /** Keeps the public key a client's token showed, for the app to create more grants with. */
  setDevicePub(cid: string, devicePub: string): void {
    this.#sql.exec("UPDATE connection SET device_pub = ? WHERE cid = ?", devicePub, cid);
  }

  /** Adds all of `added` to a live connection or none. A machine it already has under the same
   *  grant is kept, so a call whose answer was lost can be repeated. */
  addMachines(cid: string, added: AddedMachine[], now: number): AddMachinesOutcome {
    const machines = this.#editable(cid, now);
    if (typeof machines === "string") return machines;
    for (const { replaces_grant_id, ...machine } of added) {
      if (machines.some((known) => known.grant_id === machine.grant_id && known.host_id !== machine.host_id)) return "duplicate_grant";
      const at = machines.findIndex((known) => known.host_id === machine.host_id);
      if (at === -1) machines.push(machine);
      else if (machines[at]!.grant_id === replaces_grant_id) machines[at] = machine;
      else if (machines[at]!.grant_id !== machine.grant_id) return "duplicate_host";
    }
    if (machines.length > MAX_MACHINES) return "too_many_machines";
    this.#sql.exec("UPDATE connection SET machines = ? WHERE cid = ?", JSON.stringify(machines), cid);
    return "ok";
  }

  /** Takes the machine with `grantId` off a live connection; fine when it is already gone. The
   *  last one stays: a connection that should reach nothing is one to delete. */
  removeMachine(cid: string, grantId: string, now: number): RemoveMachineOutcome {
    const machines = this.#editable(cid, now);
    if (typeof machines === "string") return machines;
    const kept = machines.filter((machine) => machine.grant_id !== grantId);
    if (kept.length === machines.length) return "ok";
    if (kept.length === 0) return "last_machine";
    this.#sql.exec("UPDATE connection SET machines = ? WHERE cid = ?", JSON.stringify(kept), cid);
    return "ok";
  }

  /** The machines of `cid` to change, or why they cannot be. */
  #editable(cid: string, now: number): StoredMachine[] | "not_found" | "connection_ended" {
    this.#prune(now);
    const row = this.#sql.exec<{ machines: string; ended_ms: number | null }>("SELECT machines, ended_ms FROM connection WHERE cid = ?", cid).toArray()[0];
    if (row === undefined) return "not_found";
    return row.ended_ms === null ? (JSON.parse(row.machines) as StoredMachine[]) : "connection_ended";
  }

  /** Refresh by the client `clientHash` names: it must be the one the connection was issued to
   *  (a mismatch refuses without ending anything), and `gen` must be the current generation,
   *  which then advances. An older generation means a refresh token was used twice, so one of
   *  the copies is stolen: the connection ends. */
  rotate(cid: string, gen: number, clientHash: string, now: number): number | null {
    const row = this.#sql.exec<{ gen: number; client_hash: string }>("SELECT gen, client_hash FROM connection WHERE cid = ? AND ended_ms IS NULL", cid).toArray()[0];
    if (row === undefined || clientHash !== row.client_hash) return null;
    if (row.gen !== gen) {
      this.end(cid, "refresh_reused", now);
      return null;
    }
    const next = gen + 1;
    this.#sql.exec("UPDATE connection SET gen = ?, last_used_ms = ? WHERE cid = ?", next, now, cid);
    return next;
  }

  /** Ends a live connection: its tokens stop working at once, and the row stays for the app. */
  end(cid: string, reason: EndReason, now: number): boolean {
    const ended = this.#sql.exec("UPDATE connection SET ended_ms = ?, end_reason = ? WHERE cid = ? AND ended_ms IS NULL", now, reason, cid).rowsWritten > 0;
    this.#sql.exec("DELETE FROM turn WHERE cid = ?", cid);
    return ended;
  }

  /** The app's delete, live or ended: the row is gone, and so is every token naming it. */
  remove(cid: string): boolean {
    const deleted = this.#sql.exec("DELETE FROM connection WHERE cid = ?", cid).rowsWritten > 0;
    this.#sql.exec("DELETE FROM turn WHERE cid = ?", cid);
    return deleted;
  }

  rename(cid: string, label: string): boolean {
    return this.#sql.exec("UPDATE connection SET label = ? WHERE cid = ?", label, cid).rowsWritten > 0;
  }

  list(now: number): Connection[] {
    this.#prune(now);
    return this.#sql
      .exec<ConnectionRow>("SELECT * FROM connection ORDER BY created_ms, cid")
      .toArray()
      .map((row) => ({
        cid: row.cid,
        label: row.label,
        client_name: row.client_name,
        machines: connectionMachines(JSON.parse(row.machines) as StoredMachine[]),
        created_ms: row.created_ms,
        last_used_ms: row.last_used_ms,
        ended_ms: row.ended_ms,
        end_reason: row.end_reason as EndReason | null,
        device_pub: row.device_pub,
        can_edit_machines: row.ended_ms === null,
      }));
  }

  /** Claims `turnKey` for a send on `cid`: "new" when this call should send (now pending),
   *  "done" with the first send's result, "pending" while another call is sending it, or
   *  "unknown" when a call that died had already written the message to herdr. */
  beginTurn(cid: string, turnKey: string, now: number): TurnBegin {
    this.#sql.exec("DELETE FROM turn WHERE created_ms < ?", now - TURN_TTL_MS);
    const row = this.#sql
      .exec<{ created_ms: number; result: string | null; sent: number }>("SELECT created_ms, result, sent FROM turn WHERE cid = ? AND turn_key = ?", cid, turnKey)
      .toArray()[0];
    if (row?.result != null) return { state: "done", result: row.result };
    if (row !== undefined && now - row.created_ms < TURN_STALE_MS) return { state: "pending" };
    if (row !== undefined && row.sent !== 0) return { state: "unknown" };
    this.#sql.exec("INSERT OR REPLACE INTO turn (cid, turn_key, created_ms, result, sent) VALUES (?, ?, ?, NULL, 0)", cid, turnKey, now);
    return { state: "new" };
  }

  /** The send is about to write the message to herdr: from here a retry must not send it. */
  markTurnSent(cid: string, turnKey: string): void {
    this.#sql.exec("UPDATE turn SET sent = 1 WHERE cid = ? AND turn_key = ?", cid, turnKey);
  }

  finishTurn(cid: string, turnKey: string, result: string): void {
    this.#sql.exec("UPDATE turn SET result = ? WHERE cid = ? AND turn_key = ?", result, cid, turnKey);
  }

  /** A send that failed before herdr took the message forgets its key, so a retry with the same
   *  client_turn_id sends again. */
  abortTurn(cid: string, turnKey: string): void {
    this.#sql.exec("DELETE FROM turn WHERE cid = ? AND turn_key = ? AND result IS NULL", cid, turnKey);
  }
}
