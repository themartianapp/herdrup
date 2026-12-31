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

export { McpAccount } from "./accounts";
export { McpInvite } from "./invites";
export { McpRequest } from "./requests";

const OWNER_PATH = /^\/approve\/([^/]+)$/;
const AUTHORIZE_SUBPATH = /^\/oauth\/authorize\/([^/]+)\/(status|continue)$/;
// An invite link: /i/S and what hangs under it. S is matched loosely here so that a malformed
// one gets the same answer as a used one.
const INVITE_PREFIX = /^\/i\/([^/]+)(\/.*)?$/;
const INVITE_CONNECT = /^\/oauth\/authorize\/([^/]+)\/connect$/;
// An invite has three MCP addresses: the link itself (/i/S), the link with a chat code
// (/i/S/CODE: herdr's guest chat invitation, 12 characters of id and a base64url 16-byte key, so
// never "mcp" or "oauth"; a chat secret, never stored or logged) and /i/S/mcp. Clients look the documents up
// from the address they were given or from the issuer (/i/S), with the well-known part appended
// (here) or inserted before the path (below). None may fall through to the ordinary issuer.
const INVITE_ADDRESS = /^(\/mcp|\/[A-Za-z0-9_-]{34})?(\/\.well-known\/[a-z-]+)?$/;
const INVITE_AS_METADATA = /^\/\.well-known\/(?:oauth-authorization-server|openid-configuration)\/i\/([^/]+)(?:\/mcp|\/[A-Za-z0-9_-]{34})?$/;
const INVITE_RESOURCE_METADATA = /^\/\.well-known\/oauth-protected-resource\/i\/([^/]+)(\/mcp|\/[A-Za-z0-9_-]{34})?$/;

const notAllowed = (): Response => json(405, { error: "method_not_allowed" }, { Allow: "GET" });

/** Metadata documents are a pure function of a well-formed S: they need no lookup, and a
 *  malformed S is simply not found. */
function inviteAsMetadata(request: Request, secret: string): Response {
  if (!INVITE_SECRET.test(secret)) return json(404, { error: "not_found" });
  return request.method === "GET" ? authorizationServerMetadata(inviteUrls(secret)) : notAllowed();
}

/** Each address has its own resource document: its resource is exactly that address, as the
 *  MCP TypeScript SDK requires the resource to be a prefix of the address the user typed. */
function inviteResourceMetadata(request: Request, secret: string, suffix: string): Response {
  if (!INVITE_SECRET.test(secret)) return json(404, { error: "not_found" });
  return request.method === "GET" ? protectedResourceMetadata(inviteUrls(secret, suffix)) : notAllowed();
}

/** A browser, a link preview or a HEAD gets the link's page and uses nothing up; an AI app's
 *  POST or DELETE, its GET asking for an event stream and not for HTML, or anything naming an
 *  MCP version is MCP. Some clients (rmcp 0.16 to 1.4) start with a GET that accepts anything
 *  and take every 200 for the resource document, so only that header tells them apart. */
function wantsPage(request: Request): boolean {
  if (request.method !== "GET" && request.method !== "HEAD") return false;
  if (request.headers.has("MCP-Protocol-Version")) return false;
  const accept = request.headers.get("Accept") ?? "";
  return !accept.includes("text/event-stream") || accept.includes("text/html");
}

function inviteRoute(request: Request, env: Env, secret: string, rest: string): Promise<Response> | Response {
  if (rest === "/oauth/authorize") return handleInviteAuthorize(request, env, secret);
  const connect = INVITE_CONNECT.exec(rest);
  if (connect !== null) return handleInviteConnect(request, env, secret, connect[1]!);
  const address = INVITE_ADDRESS.exec(rest);
  if (address === null) return json(404, { error: "not_found" });
  const suffix = address[1] ?? "";
  const wellKnown = address[2];
  if (wellKnown === undefined && suffix !== "/mcp" && wantsPage(request)) {
    return handleInviteLink(request, env, secret, suffix === "" ? null : suffix.slice(1));
  }
  if (!INVITE_SECRET.test(secret)) return json(404, { error: "not_found" });
  switch (wellKnown) {
    case undefined:
      return handleMcp(request, env, { secret, metadata: inviteUrls(secret, suffix).resourceMetadata });
    case "/.well-known/oauth-authorization-server":
    case "/.well-known/openid-configuration":
      return inviteAsMetadata(request, secret);
    case "/.well-known/oauth-protected-resource":
      return inviteResourceMetadata(request, secret, suffix);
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
  const inviteResource = INVITE_RESOURCE_METADATA.exec(path);
  if (inviteResource !== null) return inviteResourceMetadata(request, inviteResource[1]!, inviteResource[2] ?? "");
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
