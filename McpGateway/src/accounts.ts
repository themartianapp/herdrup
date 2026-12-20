// McpAccount: one Durable Object per HerdrUp account id. It holds the account's AI app
// connections (what GET /v1/mcp/connections shows, the refresh generation, the last use) and
// send_message's idempotency window. Never a Noise key or a token: those exist only sealed.
// Revoking a connection deletes its row, so a token naming a cid that has no row is revoked.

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

export interface Connection {
  cid: string;
  label: string;
  client_name: string;
  machines: ConnectionMachine[];
  created_ms: number;
  last_used_ms: number;
}

export type TurnBegin = { state: "new" } | { state: "pending" } | { state: "done"; result: string };

/** last_used_ms moves at most once a minute, so a busy connection is not a write per call. */
const TOUCH_INTERVAL_MS = 60_000;
/** A connection unused this long can no longer refresh (the refresh token's lifetime). */
const IDLE_PRUNE_MS = 90 * 24 * 60 * 60_000;
/** send_message remembers a client_turn_id this long. */
export const TURN_TTL_MS = 10 * 60_000;
/** A turn still pending after this long belonged to a call that died; a retry takes it over. */
const TURN_STALE_MS = 90_000;
export const MAX_CONNECTIONS = 50;

interface ConnectionRow extends Record<string, SqlStorageValue> {
  cid: string;
  label: string;
  client_name: string;
  client_hash: string;
  machines: string;
  created_ms: number;
  last_used_ms: number;
  gen: number;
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
      gen INTEGER NOT NULL
    )`);
    this.#sql.exec(`CREATE TABLE IF NOT EXISTS turn (
      cid TEXT NOT NULL,
      turn_key TEXT NOT NULL,
      created_ms INTEGER NOT NULL,
      result TEXT,
      PRIMARY KEY (cid, turn_key)
    )`);
  }

  #prune(now: number): void {
    this.#sql.exec("DELETE FROM connection WHERE last_used_ms < ?", now - IDLE_PRUNE_MS);
    this.#sql.exec("DELETE FROM turn WHERE created_ms < ? OR cid NOT IN (SELECT cid FROM connection)", now - TURN_TTL_MS);
  }

  /** A new connection at generation 1; null when the account already has MAX_CONNECTIONS. */
  create(input: { label: string; client_name: string; client_hash: string; machines: ConnectionMachine[] }, now: number): { cid: string; gen: number } | null {
    this.#prune(now);
    const count = this.#sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM connection").one().n;
    if (count >= MAX_CONNECTIONS) return null;
    const cid = randomId();
    this.#sql.exec(
      "INSERT INTO connection (cid, label, client_name, client_hash, machines, created_ms, last_used_ms, gen) VALUES (?, ?, ?, ?, ?, ?, ?, 1)",
      cid,
      input.label,
      input.client_name,
      input.client_hash,
      JSON.stringify(input.machines),
      now,
      now,
    );
    return { cid, gen: 1 };
  }

  /** Whether `cid` is live, touching its last use (coalesced to once a minute). */
  use(cid: string, now: number): boolean {
    const row = this.#sql.exec<{ last_used_ms: number }>("SELECT last_used_ms FROM connection WHERE cid = ?", cid).toArray()[0];
    if (row === undefined) return false;
    if (now - row.last_used_ms >= TOUCH_INTERVAL_MS) this.#sql.exec("UPDATE connection SET last_used_ms = ? WHERE cid = ?", now, cid);
    return true;
  }

  /** Refresh: `gen` must be the current generation, which then advances. An older generation
   *  means a refresh token was used twice, so one of the copies is stolen: the connection is
   *  revoked. `clientHash`, when the client sent its id, must be the one the connection was
   *  issued to (a mismatch refuses without revoking). */
  rotate(cid: string, gen: number, clientHash: string | null, now: number): number | null {
    const row = this.#sql.exec<{ gen: number; client_hash: string }>("SELECT gen, client_hash FROM connection WHERE cid = ?", cid).toArray()[0];
    if (row === undefined) return null;
    if (clientHash !== null && clientHash !== row.client_hash) return null;
    if (row.gen !== gen) {
      this.revoke(cid);
      return null;
    }
    const next = gen + 1;
    this.#sql.exec("UPDATE connection SET gen = ?, last_used_ms = ? WHERE cid = ?", next, now, cid);
    return next;
  }

  revoke(cid: string): boolean {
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
      }));
  }

  /** Claims `turnKey` for a send on `cid`: "new" when this call should send (now pending),
   *  "done" with the first send's result, or "pending" while another call is sending it. */
  beginTurn(cid: string, turnKey: string, now: number): TurnBegin {
    this.#sql.exec("DELETE FROM turn WHERE created_ms < ?", now - TURN_TTL_MS);
    const row = this.#sql.exec<{ created_ms: number; result: string | null }>("SELECT created_ms, result FROM turn WHERE cid = ? AND turn_key = ?", cid, turnKey).toArray()[0];
    if (row?.result != null) return { state: "done", result: row.result };
    if (row !== undefined && now - row.created_ms < TURN_STALE_MS) return { state: "pending" };
    this.#sql.exec("INSERT OR REPLACE INTO turn (cid, turn_key, created_ms, result) VALUES (?, ?, ?, NULL)", cid, turnKey, now);
    return { state: "new" };
  }

  finishTurn(cid: string, turnKey: string, result: string): void {
    this.#sql.exec("UPDATE turn SET result = ? WHERE cid = ? AND turn_key = ?", result, cid, turnKey);
  }

  /** A failed send forgets its key, so a retry with the same client_turn_id sends again. */
  abortTurn(cid: string, turnKey: string): void {
    this.#sql.exec("DELETE FROM turn WHERE cid = ? AND turn_key = ? AND result IS NULL", cid, turnKey);
  }
}
