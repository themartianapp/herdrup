// Invites: the owner picks agents in HerdrUp and gets one personal MCP URL,
// https://mcp.herdrup.app/i/S/mcp, to send to whoever should use them. S is a random 32-byte
// secret that only that URL carries: the gateway stores only the invite id, a hash of S, and
// derives the invite's Noise key from (kid, invite id) exactly as it does for a request id.
//
// The invite's life is kept in the owner's McpAccount (accounts.ts), so that claiming it, using
// it, withdrawing it and counting the account's open invites are each one step in one object.
// McpInvite, one per invite id, only says which account that is: the link names no account.

import { DurableObject } from "cloudflare:workers";
import { b64url, sha256 } from "./bytes";
import { ISSUER, type Env } from "./env";

/** An unused invite lives this long after the owner finished it. */
export const INVITE_TTL_MS = 7 * 24 * 60 * 60_000;
/** Between creating an invite and finishing it (the app creates the grants in between). */
export const DRAFT_TTL_MS = 15 * 60_000;
/** Drafts and unused invites per account. */
export const MAX_OPEN_INVITES = 20;
/** Authorizations one invite keeps at once; an older one gives way to a newer one. */
export const MAX_INVITE_ATTEMPTS = 10;

/** The URL secret: 32 bytes, base64url. */
export const INVITE_SECRET = /^[A-Za-z0-9_-]{43}$/;

/** The invite id of secret `secret`: the first 16 bytes of a domain-separated SHA-256, so it has
 *  the shape of a request id and never leads back to the secret. */
export async function inviteIdOf(secret: string): Promise<string> {
  return b64url((await sha256(`herdrup-mcp invite v1:${secret}`)).subarray(0, 16));
}

/** The addresses of one invite: its own authorization server (issuer) and protected resource. */
export interface InviteUrls {
  page: string;
  issuer: string;
  resource: string;
  resourceMetadata: string;
}

export function inviteUrls(secret: string): InviteUrls {
  const issuer = `${ISSUER}/i/${secret}`;
  return { page: issuer, issuer, resource: `${issuer}/mcp`, resourceMetadata: `${ISSUER}/.well-known/oauth-protected-resource/i/${secret}/mcp` };
}

const INVITE_RESOURCE = /^https:\/\/mcp\.herdrup\.app\/i\/([A-Za-z0-9_-]{43})\/mcp\/?$/;

/** Whether `resource` is the URL of invite `inviteId` (a trailing slash tolerated, as for /mcp). */
export async function isInviteResource(resource: string, inviteId: string): Promise<boolean> {
  const secret = INVITE_RESOURCE.exec(resource)?.[1];
  return secret !== undefined && (await inviteIdOf(secret)) === inviteId;
}

/** The browser's binding to the invite's authorizations: one cookie per invite, so the same
 *  browser starting again (its client failed) is still recognised as the one holding the claim. */
export const inviteCookieName = (inviteId: string): string => `__Host-mcpi_${inviteId}`;

/** One authorization started on the invite's page, until its code is redeemed. */
export interface InviteAttempt {
  aid: string;
  cookie_hash: string;
  client_id: string;
  client_name: string;
  redirect_uri: string;
  code_challenge: string;
  state: string | null;
  expires_ms: number;
}

/** What the token call presents with an invite's code. */
export interface InviteProof {
  client_id: string | null;
  redirect_uri: string | null;
  /** SHA-256 of a well-formed code_verifier; null when it is missing or malformed. */
  verifier_hash: string | null;
  resource_ok: boolean;
}

/** McpInvite: which account invite `idFromName(invite id)` belongs to. Nothing else, and never
 *  the secret. It erases itself once the invite can no longer exist. */
export class McpInvite extends DurableObject<Env> {
  readonly #sql: SqlStorage;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.#sql = ctx.storage.sql;
  }

  /** deleteAll drops the table too, so every access recreates it first. */
  #table(): void {
    this.#sql.exec("CREATE TABLE IF NOT EXISTS invite (one INTEGER PRIMARY KEY CHECK (one = 1), account TEXT NOT NULL)");
  }

  async init(account: string, until: number): Promise<void> {
    this.#table();
    if (this.#sql.exec("SELECT 1 FROM invite").toArray().length > 0) throw new Error("invite id reused");
    this.#sql.exec("INSERT INTO invite (one, account) VALUES (1, ?)", account);
    await this.ctx.storage.setAlarm(until);
  }

  account(): string | null {
    this.#table();
    return this.#sql.exec<{ account: string }>("SELECT account FROM invite").toArray()[0]?.account ?? null;
  }

  override async alarm(): Promise<void> {
    await this.ctx.storage.deleteAll();
  }
}

export const inviteStub = (env: Env, inviteId: string): DurableObjectStub<McpInvite> => env.INVITES.get(env.INVITES.idFromName(inviteId));
