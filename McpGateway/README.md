# herdrup-mcp

`herdrup-mcp` is the Cloudflare Worker on `mcp.herdrup.app` that lets AI apps (Claude, ChatGPT,
omp, any MCP client with OAuth) reach the HerdrUp agents their owner picked (MCP design A).
A connection can read and send to only those agents. It cannot push, and it never sees any other
agent or machine.

The AI app connects with OAuth 2.1. The owner approves the connection in HerdrUp, which picks
the agents and creates one herdr MCP grant per machine for the connection's device key
(`mcp.grant.create`; the gateway never calls `mcp.grant.*`). Each tool call then opens a short
Noise IK session through the guest relay (`herdrup-guest`) to each machine involved, as that
device key, with the hello `{"v":1,"mode":"mcp"}`. herdr admits the session only for a live
grant and serves only the MCP method set on the granted agents.

## Endpoints

| Call | Answer |
|---|---|
| `GET /.well-known/oauth-protected-resource` (also `…/mcp`) | RFC 9728 metadata: resource `https://mcp.herdrup.app/mcp` |
| `GET /.well-known/oauth-authorization-server` (also `…/mcp`) | RFC 8414 metadata: S256 only, code flow, `none` client auth, DCR, CIMD |
| `POST /oauth/register` | RFC 7591, public clients only. The `client_id` is the sealed client metadata, so nothing is stored |
| `GET /oauth/authorize` | The approval page. It shows the human code, links `herdrup://mcp-connect?gateway=…&request=R` and polls `GET /oauth/authorize/R/status`. |
| `GET /oauth/authorize/R/continue` | Bound to the cookie. Once approved: 302 to `redirect_uri?code&state&iss`. Once denied: `error=access_denied`. |
| `POST /oauth/token` | `authorization_code` (PKCE S256; client, redirect and resource must match; single use; 60 s) and `refresh_token` (rotating) |
| `POST /oauth/revoke` | RFC 7009: revokes the connection of an access or refresh token. Always 200 |
| `GET /v1/mcp/requests/R` | App bearer: `{client_name, redirect_host, device_pub, code, expires_ms}` |
| `POST /v1/mcp/requests/R/approve` | App bearer: `{label, machines: [{host_id, node_pub, relay_url, grant_id, machine_label, agent_count}]}` (1–16 machines) |
| `POST /v1/mcp/requests/R/deny` | App bearer |
| `GET /v1/mcp/connections` | App bearer: `[{cid, label, client_name, machines, created_ms, last_used_ms}]` |
| `PATCH /v1/mcp/connections/:cid` | App bearer: `{label}` |
| `DELETE /v1/mcp/connections/:cid` | App bearer: revokes the connection. The app revokes the herdr grants itself. |
| `POST /mcp` | MCP Streamable HTTP, stateless, JSON responses. `GET /mcp` is 405 |

The app API accepts the HerdrUp account bearer. The gateway verifies it with AccountService
(`GET /v1/account` through the `ACCOUNTS_SVC` binding), and the account it returns owns the
connection. CORS allows only `https://guest.herdrup.app`.

MCP methods: `initialize` (2025-11-25, 2025-06-18, 2025-03-26), `ping`, `tools/list`,
`tools/call`, and notifications (202). Requests with an `Origin` header must come from an origin
in `MCP_ALLOWED_ORIGINS`. Requests without one are allowed.

The tools are `list_agents`, `read_agent`, `send_message`, `wait_for_reply` and `answer_question`.
They use the names and arguments of herdrup-desktop's stdio server (`internal/mcp/router.go`), with
these additions:

- `send_message` accepts `client_turn_id`. A repeat with the same id within 10 minutes returns
  the first result and does not send again.
- `wait_for_reply` waits at most 25 s. If the agent is still working, it returns
  `status: "waiting"`.
- `answer_question` is new.

An agent id is `<host_id>/<terminal_id>`.

## Setup

```sh
npm ci
npm test && npm run typecheck

# Seal keys: JSON {kid: base64 32-byte key}; the current kid seals, every listed kid unseals.
node -e 'console.log(JSON.stringify({k1: require("crypto").randomBytes(32).toString("base64")}))' \
  | npx wrangler secret put MCP_SEAL_KEYS
echo k1 | npx wrangler secret put MCP_SEAL_KID

npx wrangler deploy
```

`wrangler.toml` defines the following:

- The route `mcp.herdrup.app` as a custom domain, with `workers_dev` off.
- Two service bindings, `RELAY` to `herdrup-guest` and `ACCOUNTS_SVC` to `herdrup-accounts`. Both
  Workers must already be deployed on the same account.
- The SQLite Durable Object classes `McpAccount` and `McpRequest` (migration `v1`).
- Four per-IP rate limits, all over 60 s:

  | Binding | Namespace | Limit |
  |---|---|---|
  | `OAUTH_LIMIT` | 3201 | 30 |
  | `STATUS_LIMIT` | 3202 | 60 |
  | `APP_LIMIT` | 3203 | 60 |
  | `MCP_LIMIT` | 3204 | 600 |

  Every handler checks its limit before any Durable Object work.

The worker uses no KV, D1, R2 or other new product.

AccountService advertises `mcp_connections` in `GET /v1/health` `features`. The apps use it to
decide whether to offer AI app connections.

### Rotating the seal key

1. Add a new kid to `MCP_SEAL_KEYS` and make it `MCP_SEAL_KID`. New tokens use the new key, and
   tokens sealed under the old kid still open.
2. Remove the old kid 90 days later, when the last refresh token sealed under it has expired.

The connection's Noise key is derived from the key of the kid that was current at authorization.
Removing a kid therefore retires its connections: the owner reconnects them.

## Storage and logging

`McpAccount` is one Durable Object per account id. For each connection it stores the label, the
client name, a hash of the `client_id`, and the machines as `host_id`, `machine_label`,
`grant_id` and `agent_count`. It also stores the refresh generation, the creation time and the
last-use time. Last use is written at most once a minute.

It also keeps `send_message` results for `client_turn_id` for 10 minutes. Deleting a connection
deletes its row, so any token that names it is revoked. Connections unused for 90 days are pruned,
and an account holds at most 50 connections.

`McpRequest` is one Durable Object per pending authorization. It stores the following:

- the client id and name, the redirect URI, the resource, the PKCE challenge and the state;
- a SHA-256 hash of the browser cookie, and the 8-character human code;
- the seal kid;
- once approved, the account and the machines.

The request expires after 15 minutes. An alarm erases it then, and it is also erased when its code
is redeemed.

Neither object stores a token or a Noise private key. A test dumps every table after a full flow
and checks this.

Tokens are AES-256-GCM envelopes `v1.<kid>.<nonce>.<ciphertext>`, with the token type as AAD:

| Token | Lifetime | Contents |
|---|---|---|
| Access | 1 h | `{cid, acct, exp, priv, machines}` |
| Refresh | 90 d | the access fields, `gen` and `ch` (hash of the client id) |
| Code | 60 s | `{rid, jti, exp}` |
| Client id | — | `{name, redirect_uris, iat}` |

`priv` is the connection's X25519 secret: `HKDF-SHA256(seal key, salt = request id, info =
"herdrup-mcp noise v1")`. The approval page's `device_pub` is its public key.

Observability, invocation logs, traces and Logpush are off. The Worker logs only lines of the form
`{"endpoint", "outcome", "code"?}`. It never logs URLs, tokens, codes, client names, agent ids or
message text.

## Threat model

- **The gateway's power is bounded by herdr.** A stolen access token, or the whole gateway,
  reaches only the agents the owner granted, and only through herdr's MCP method allowlist (read,
  prompt, answer; never shell, files, keys or other agents). Two things end access, each on its
  own:
  - Deleting the connection here, which invalidates its tokens on the next call.
  - Revoking the herdr grant in the app, after which herdr refuses the handshake.
- **The relay cannot read or forge traffic.** Each session is Noise IK to the host key the owner
  approved (`node_pub` from the grant). A machine that does not hold that key cannot complete the
  handshake.
- **Refresh tokens rotate.** If a spent refresh token is presented again, the whole connection is
  revoked. A refresh by another client is refused.
- **Authorization is bound to the browser that started it.** The code is only issued to the
  browser holding the request's `__Host-` cookie. The owner compares the human code shown in the
  app with the one on the page. Errors that occur before the redirect URI is validated render
  HTML and never redirect.
- **CIMD fetches are constrained.** Client metadata documents are fetched only from public
  `https` hostnames, without redirects, within 5 s and 5 KB, and must name their own URL as
  `client_id`.
- **Transcripts are untrusted.** Tool descriptions tell the model that transcript text comes from
  another agent or person and is data, not instructions.
- **Pages are locked down.** The approval and error pages use a nonce CSP with `default-src 'none'`
  and load no external scripts or styles.

### The relay's per-IP guest limit

`herdrup-guest` counts each guest WebSocket against `GUEST_CONNECT_LIMIT` (30 per 60 s), keyed by
`CF-Connecting-IP`, or `"unknown"` when the header is absent. A service-binding request carries no
client IP of its own.

Without the header, every MCP session would share the single `"unknown"` bucket. The gateway
therefore forwards the MCP client's `CF-Connecting-IP` on every relay upgrade, and on the
AccountService call. The relay's limit then applies per MCP client exactly as it does per browser
guest; it is not bypassed.

Claude and ChatGPT call from shared egress addresses. Each tool call opens one session per machine
it touches, and `list_agents` touches every machine. Heavy use from one of those apps can
therefore hit the 30/min limit, and the tool reports "too many connections to the machine right
now". Raising this limit for the gateway would need a change in GuestRelay, for example a
separate limit for service-binding traffic.
