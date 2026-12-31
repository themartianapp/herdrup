// herdrup-mcp: the hosted MCP gateway. AI apps (Claude, ChatGPT, omp) connect with OAuth; the
// owner picks the agents in HerdrUp; each tool call reaches the owner's machines over the guest
// relay in a Noise session as the connection's own device key.
// The Durable Object classes must be exported from here.

import { handleApp } from "./app";
import type { Env } from "./env";
import { json, log } from "./http";
import { INVITE_SECRET, inviteUrls } from "./invites";
import { handleMcp } from "./mcp";
import {
  authorizationServerMetadata,
  handleAuthorize,
  handleAuthorizeContinue,
  handleAuthorizeStatus,
  handleInviteAuthorize,
  handleInviteConnect,
  handleInviteLink,
  handleOwnerPage,
  handleRegister,
  handleRevoke,
  handleToken,
  protectedResourceMetadata,
} from "./oauth";
import { realClock } from "./tools";

export { McpAccount } from "./accounts";
export { McpInvite } from "./invites";
export { McpRequest } from "./requests";

const OWNER_PATH = /^\/approve\/([^/]+)$/;
const AUTHORIZE_SUBPATH = /^\/oauth\/authorize\/([^/]+)\/(status|continue)$/;
// An invite link: /i/S and what hangs under it. S is matched loosely here so that a malformed
// one gets the same answer as a used one; CODE (herdr's short guest invitation: 12 characters of
// id and a base64url 16-byte key) is exactly 34 base64url characters, so it can never be read as
// "mcp" or "oauth".
const INVITE_PREFIX = /^\/i\/([^/]+)(\/.*)?$/;
const CHAT_CODE = /^\/([A-Za-z0-9_-]{34})$/;
const INVITE_CONNECT = /^\/oauth\/authorize\/([^/]+)\/connect$/;
const INVITE_AS_METADATA = /^\/\.well-known\/(?:oauth-authorization-server|openid-configuration)\/i\/([^/]+)$/;

const notAllowed = (): Response => json(405, { error: "method_not_allowed" }, { Allow: "GET" });

/** Metadata documents are a pure function of a well-formed S: they need no lookup, and a
 *  malformed S is simply not found. */
function inviteAsMetadata(request: Request, secret: string): Response {
  if (!INVITE_SECRET.test(secret)) return json(404, { error: "not_found" });
  return request.method === "GET" ? authorizationServerMetadata(inviteUrls(secret)) : notAllowed();
}

function inviteRoute(request: Request, env: Env, secret: string, rest: string): Promise<Response> | Response {
  if (rest === "") return handleInviteLink(request, env, secret, null);
  const chat = CHAT_CODE.exec(rest);
  if (chat !== null) return handleInviteLink(request, env, secret, chat[1]!);
  if (rest === "/oauth/authorize") return handleInviteAuthorize(request, env, secret);
  const connect = INVITE_CONNECT.exec(rest);
  if (connect !== null) return handleInviteConnect(request, env, secret, connect[1]!);
  if (!INVITE_SECRET.test(secret)) return json(404, { error: "not_found" });
  switch (rest) {
    case "/mcp":
      return handleMcp(request, env, realClock, inviteUrls(secret).resourceMetadata);
    case "/.well-known/oauth-authorization-server":
    case "/.well-known/openid-configuration":
      return inviteAsMetadata(request, secret);
  }
  return json(404, { error: "not_found" });
}

async function route(request: Request, env: Env): Promise<Response> {
  const path = new URL(request.url).pathname;
  switch (path) {
    case "/mcp":
      return handleMcp(request, env);
    case "/.well-known/oauth-protected-resource":
    case "/.well-known/oauth-protected-resource/mcp":
      return request.method === "GET" ? protectedResourceMetadata() : notAllowed();
    case "/.well-known/oauth-authorization-server":
    case "/.well-known/oauth-authorization-server/mcp":
    case "/.well-known/openid-configuration":
      return request.method === "GET" ? authorizationServerMetadata() : notAllowed();
    case "/oauth/register":
      return handleRegister(request, env);
    case "/oauth/authorize":
      return handleAuthorize(request, env);
    case "/oauth/token":
      return handleToken(request, env);
    case "/oauth/revoke":
      return handleRevoke(request, env);
  }
  const invite = INVITE_PREFIX.exec(path);
  if (invite !== null) return inviteRoute(request, env, invite[1]!, invite[2] ?? "");
  const inviteAs = INVITE_AS_METADATA.exec(path);
  if (inviteAs !== null) return inviteAsMetadata(request, inviteAs[1]!);
  if (path.startsWith("/.well-known/oauth-protected-resource/i/")) {
    const secret = path.slice("/.well-known/oauth-protected-resource/i/".length).replace(/\/mcp$/, "");
    if (path.endsWith("/mcp") && INVITE_SECRET.test(secret)) return request.method === "GET" ? protectedResourceMetadata(inviteUrls(secret)) : notAllowed();
    return json(404, { error: "not_found" });
  }
  const owner = OWNER_PATH.exec(path);
  if (owner !== null) return handleOwnerPage(request, env, owner[1]!);
  const sub = AUTHORIZE_SUBPATH.exec(path);
  if (sub !== null) return sub[2] === "status" ? handleAuthorizeStatus(request, env, sub[1]!) : handleAuthorizeContinue(request, env, sub[1]!);
  if (path.startsWith("/v1/mcp/")) return handleApp(request, env, path);
  return json(404, { error: "not_found" });
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      return await route(request, env);
    } catch {
      log("worker", "internal_error");
      return json(500, { error: "server_error" });
    }
  },
} satisfies ExportedHandler<Env>;
