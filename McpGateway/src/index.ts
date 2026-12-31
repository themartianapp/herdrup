// herdrup-mcp: the hosted MCP gateway. AI apps (Claude, ChatGPT, omp) connect with OAuth; the
// owner picks the agents in HerdrUp; each tool call reaches the owner's machines over the guest
// relay in a Noise session as the connection's own device key.
// The Durable Object classes must be exported from here.

import { handleApp } from "./app";
import type { Env } from "./env";
import { json, log } from "./http";
import { handleMcp } from "./mcp";
import {
  authorizationServerMetadata,
  handleAuthorize,
  handleAuthorizeContinue,
  handleAuthorizeStatus,
  handleOwnerPage,
  handleRegister,
  handleRevoke,
  handleToken,
  protectedResourceMetadata,
} from "./oauth";

export { McpAccount } from "./accounts";
export { McpRequest } from "./requests";

const OWNER_PATH = /^\/approve\/([^/]+)$/;
const AUTHORIZE_SUBPATH = /^\/oauth\/authorize\/([^/]+)\/(status|continue)$/;

async function route(request: Request, env: Env): Promise<Response> {
  const path = new URL(request.url).pathname;
  switch (path) {
    case "/mcp":
      return handleMcp(request, env);
    case "/.well-known/oauth-protected-resource":
    case "/.well-known/oauth-protected-resource/mcp":
      return request.method === "GET" ? protectedResourceMetadata() : json(405, { error: "method_not_allowed" }, { Allow: "GET" });
    case "/.well-known/oauth-authorization-server":
    case "/.well-known/oauth-authorization-server/mcp":
    case "/.well-known/openid-configuration":
      return request.method === "GET" ? authorizationServerMetadata() : json(405, { error: "method_not_allowed" }, { Allow: "GET" });
    case "/oauth/register":
      return handleRegister(request, env);
    case "/oauth/authorize":
      return handleAuthorize(request, env);
    case "/oauth/token":
      return handleToken(request, env);
    case "/oauth/revoke":
      return handleRevoke(request, env);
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
