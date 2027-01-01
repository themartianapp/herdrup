import type { McpAccount } from "./accounts";
import type { McpInvite } from "./invites";
import type { McpRequest } from "./requests";

export interface Env {
  ACCOUNTS: DurableObjectNamespace<McpAccount>;
  REQUESTS: DurableObjectNamespace<McpRequest>;
  /** Which account each invite id belongs to (invites.ts). */
  INVITES: DurableObjectNamespace<McpInvite>;
  /** herdrup-guest: each machine call opens /v1/guest/:host_id through it. */
  RELAY: Fetcher;
  /** herdrup-accounts: GET /v1/account verifies an app's account bearer. */
  ACCOUNTS_SVC: Fetcher;
  OAUTH_LIMIT: RateLimit;
  TOKEN_LIMIT: RateLimit;
  REGISTER_LIMIT: RateLimit;
  STATUS_LIMIT: RateLimit;
  APP_LIMIT: RateLimit;
  MCP_LIMIT: RateLimit;
  /** Secret: JSON {"<kid>": "<base64 of 32 bytes>", ...}. */
  MCP_SEAL_KEYS: string;
  /** Secret: the kid that seals new tokens. */
  MCP_SEAL_KID: string;
  /** Comma-separated browser origins allowed on POST /mcp. */
  MCP_ALLOWED_ORIGINS: string;
}

/** The OAuth issuer and the authorization server's origin. */
export const ISSUER = "https://mcp.herdrup.app";
/** The protected resource: the MCP endpoint's canonical URI. */
export const RESOURCE = `${ISSUER}/mcp`;
export const RESOURCE_METADATA_URL = `${ISSUER}/.well-known/oauth-protected-resource`;
/** The only browser origin the app-facing /v1/mcp/* API answers with CORS. */
export const APP_ORIGIN = "https://guest.herdrup.app";
/** Relays the RELAY binding reaches (herdrup-guest's routes); a grant naming another is refused. */
export const RELAY_ORIGINS: readonly string[] = ["https://guest.herdrup.app", "https://guest.herdrup.themartian.app"];

export const REQUEST_TTL_MS = 15 * 60_000;
export const CODE_TTL_MS = 60_000;
export const ACCESS_TTL_MS = 60 * 60_000;
export const REFRESH_TTL_MS = 90 * 24 * 60 * 60_000;
export const MAX_MACHINES = 16;
