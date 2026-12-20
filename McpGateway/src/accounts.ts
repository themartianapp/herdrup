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
import { randomId } from "./bytes";
import type { Env } from "./env";

/** A machine of a connection as the account lists it. */
export interface ConnectionMachine {
  host_id: string;
  machine_label: string;
  grant_id: string;
  agent_count: number;
}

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
      end_reason TEXT
    )`);
    this.#sql.exec(`CREATE TABLE IF NOT EXISTS turn (
      cid TEXT NOT NULL,
      turn_key TEXT NOT NULL,
      created_ms INTEGER NOT NULL,
      result TEXT,
      sent INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (cid, turn_key)
    )`);
  }

  #prune(now: number): void {
    this.#sql.exec("UPDATE connection SET ended_ms = ?, end_reason = 'idle' WHERE ended_ms IS NULL AND last_used_ms < ?", now, now - IDLE_PRUNE_MS);
    this.#sql.exec("DELETE FROM turn WHERE created_ms < ? OR cid NOT IN (SELECT cid FROM connection WHERE ended_ms IS NULL)", now - TURN_TTL_MS);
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
    const count = this.#sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM connection WHERE ended_ms IS NULL").one().n;
    if (count >= MAX_CONNECTIONS) {
      this.#insert(cid, input, now, "too_many_connections");
      return null;
    }
    this.#insert(cid, input, now, null);
    return { cid, gen: 1 };
  }

  /** An approval that never became a live connection, recorded ended under `cid` (its request
   *  id) so the app revokes the herdr grants it created for it. */
  recordEnded(cid: string, input: ConnectionInput, reason: EndReason, now: number): void {
    this.#insert(cid, input, now, reason);
  }

  /** Whether `cid` is live, touching its last use (coalesced to once a minute). */
  use(cid: string, now: number): boolean {
    const row = this.#sql.exec<{ last_used_ms: number }>("SELECT last_used_ms FROM connection WHERE cid = ? AND ended_ms IS NULL", cid).toArray()[0];
    if (row === undefined) return false;
    if (now - row.last_used_ms >= TOUCH_INTERVAL_MS) this.#sql.exec("UPDATE connection SET last_used_ms = ? WHERE cid = ?", now, cid);
    return true;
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
        machines: JSON.parse(row.machines) as ConnectionMachine[],
        created_ms: row.created_ms,
        last_used_ms: row.last_used_ms,
        ended_ms: row.ended_ms,
        end_reason: row.end_reason as EndReason | null,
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
