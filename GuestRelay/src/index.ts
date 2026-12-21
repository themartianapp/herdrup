// Worker entry point. The Durable Object classes must be exported from here.
import { WorkerEntrypoint } from "cloudflare:workers";
import { handleGatewayRequest, handleRequest, type Env } from "./relay";

export { HostRelay } from "./host";
export { InviteBlob } from "./invite";

export default {
  fetch(request: Request, env: Env): Promise<Response> {
    return handleRequest(request, env);
  },
} satisfies ExportedHandler<Env>;

/**
 * herdrup-mcp's RELAY service binding (`entrypoint = "McpGatewayRelay"`). No route reaches a
 * named entrypoint, only a service binding from a Worker on this account, so the account header
 * it reads cannot come from a browser. See handleGatewayRequest.
 */
export class McpGatewayRelay extends WorkerEntrypoint<Env> {
  fetch(request: Request): Promise<Response> {
    return handleGatewayRequest(request, this.env);
  }
}
