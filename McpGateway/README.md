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
| `POST /oauth/register` | RFC 7591, public clients only. The `client_id` is `c1.` and the base64url client metadata `{name, redirect_uris, iat, n}`, so nothing is stored and no key is involved |
| `GET /oauth/authorize` | The approval page. It shows the human code the owner types into the app, links `herdrup://mcp-connect?gateway=…&request=R` and polls `GET /oauth/authorize/R/status`. |
| `GET /oauth/authorize/R/continue` | Bound to the cookie. Once approved: 302 to `redirect_uri?code&state&iss`. Once denied: `error=access_denied`. |
| `POST /oauth/token` | `authorization_code` (PKCE S256; client, redirect and resource must match; single use; 60 s) and `refresh_token` (rotating; `client_id` required and must be the client the token was issued to) |
| `POST /oauth/revoke` | RFC 7009: ends the connection of an access or refresh token. Always 200 |
| `GET /approve/R` | What the owner of someone else's agents opens: the `herdrup://` link of request `R` and a warning. The approval page offers it in a message to copy, with the code. It says nothing about `R`, not even whether it exists |
| `GET /v1/mcp/requests/R` | App bearer: `{client_name, redirect_host, device_pub, expires_ms}`. The human code is deliberately absent |
| `POST /v1/mcp/requests/R/approve` | App bearer: `{code, label, machines: [{host_id, node_pub, relay_url, grant_id, machine_label, agent_count}]}` (1–16 machines). A wrong `code` is 403 `{error: "wrong_code", attempts_left}`; the fifth wrong code denies the request. 409 once the request is no longer pending |
| `POST /v1/mcp/requests/R/deny` | App bearer |
| `GET /v1/mcp/connections` | App bearer: `[{cid, label, client_name, machines, created_ms, last_used_ms, ended_ms, end_reason, device_pub, can_edit_machines}]`, live and ended. `device_pub` is null until the client's first call |
| `PATCH /v1/mcp/connections/:cid` | App bearer: `{label}` |
| `POST /v1/mcp/connections/:cid/machines` | App bearer: `{machines: [...]}`, each as in an approval plus an optional `replaces_grant_id`. Adds all of them to a live connection or none; the same call again is fine. 409 `{error: "duplicate_grant"}` if a `grant_id` already belongs to another host on the connection. The app creates the grants first |
| `DELETE /v1/mcp/connections/:cid/machines/:grant_id` | App bearer: takes one machine off a live connection, never the last. The app revokes the grant first |
| `DELETE /v1/mcp/connections/:cid` | App bearer: deletes the connection, live or ended, and with it every token that names it. The app revokes the herdr grants itself first. |
| `POST /mcp` | MCP Streamable HTTP, stateless, JSON responses. `GET /mcp` is 405 |
| `POST /v1/mcp/invites` | App bearer: a draft invite, `{invite_id, device_pub, expires_ms, url}`. `url` is `https://mcp.herdrup.app/i/S/mcp`, the only time the gateway hands out `S`. 409 `{error: "too_many_invites"}` at 20 open invites |
| `PUT /v1/mcp/invites/:id` | App bearer: `{label, machines, from?, what?}` (machines as for an approval; `from`, the owner's name, and `what`, the shared agent's or folder's name, 1–64 chars or absent/null). `label` is the owner's own name for the person and never shows on the invite's pages. Finishes the draft once: `{ok: true, expires_ms}`. 404 for another account's or an unknown id, 409 `{error: "not_draft"}` once finished |
| `GET /v1/mcp/invites` | App bearer: `[{invite_id, label, from, what, machines, created_ms, expires_ms}]`, the finished, unused invites. Never the URL |
| `DELETE /v1/mcp/invites/:id` | App bearer: withdraws an unused invite, draft or finished; 404 for another account's. The app revokes its herdr grants itself |
| `GET /i/S` | The link as a person opens it (any GET or HEAD but one asking for `text/event-stream` and not `text/html`): "{from} shared {what} with you" ("an agent" or "N agents" without `what`, "… was shared with you" without `from`), the number of agents when several share one `what`, the link itself as the address to copy and folded help per app. Reading it never uses the invite up |
| `GET /i/S/CODE` | The same, with a guest chat invitation (`CODE`: exactly 34 base64url characters, herdr's short guest code) offered first as "Chat in the browser" on `guest.herdrup.app/i/CODE`. The gateway does not look `CODE` up; once the invite is dead the chat is still offered |
| `POST /i/S/mcp`, `/i/S`, `/i/S/CODE` | The invite's three MCP addresses, each as `/mcp` (other methods, and a GET asking for an event stream, are MCP too: 405). The 401 of address `ADDR` names `/.well-known/oauth-protected-resource/ADDR`. A token of the invite works at all three and nowhere else, and no other token works there |
| `GET /.well-known/oauth-protected-resource/ADDR`, `/ADDR/.well-known/oauth-protected-resource` for each address `ADDR` | Resource exactly `https://mcp.herdrup.app/ADDR` (the TypeScript SDK wants it to prefix the address it was given), authorization server `https://mcp.herdrup.app/i/S` |
| `GET /.well-known/oauth-authorization-server/ADDR`, `/.well-known/openid-configuration/ADDR`, `/ADDR/.well-known/oauth-authorization-server`, `/ADDR/.well-known/openid-configuration` for each address `ADDR` | The invite's issuer `https://mcp.herdrup.app/i/S` and `authorization_endpoint` `…/i/S/oauth/authorize`; registration, token and revocation are shared |
| `GET /i/S/oauth/authorize` | The invite's authorize page: "Connect {client} to HerdrUp", "{from} invited you to use {what}.", the redirect host and one Connect button. Same parameter checks as `/oauth/authorize` |
| `POST /i/S/oauth/authorize/A/connect` | The Connect button (fetch, same origin, bound to the invite's `__Host-` cookie): `{redirect}` to `redirect_uri?code&state&iss` with `iss` the invite's issuer |

A used, expired, withdrawn or unknown invite link gets one answer everywhere: 410 with the same
page (`/i/S`, the authorize page) or `{error: "gone", message}` (Connect).

### An invite's life

The owner picks agents in HerdrUp; the app calls `POST /v1/mcp/invites`, creates one herdr grant
per machine for `device_pub`, then calls `PUT` with the label and machines. A draft that is not
finished goes after 15 minutes. A finished invite connects for 7 days, to the first person who
completes it:

1. The colleague adds the link (or `/i/S/mcp`) to any MCP app and presses Connect there; `resource`
   may name any of the invite's three addresses, never another invite's. The app finds the invite's
   metadata, registers and opens `/i/S/oauth/authorize` in the browser.
2. Pressing Connect on that page claims the invite's one live code for 60 s, for that browser. While
   it is live, another browser gets the gone answer; the same browser may start again, which
   replaces its code.
3. Redeeming the code with the matching client, redirect, resource and PKCE verifier uses the invite
   up and creates the connection (its id is the invite id, its label the invite's label) in one
   transaction, so a failure part way leaves the invite and its code ready for a retry. A
   redemption that does not match spends the code and leaves the invite ready. A code that expires
   unredeemed frees the invite for anyone with the link: retrying with the same link works.

A finished invite that expires unused is recorded as an ended connection (`expired_unredeemed`,
empty `client_name`), so the app revokes its grants. A withdrawn one leaves no row.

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
- If the machine stops answering after `send_message` has written `agent.prompt`, the result is
  `delivery: "unknown"`: the message may have reached the agent. It is not an error, and a repeat
  with the same `client_turn_id` returns the same answer instead of sending again. Failures before
  the prompt is written are errors, and such a repeat sends.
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
- Two service bindings, `RELAY` to `herdrup-guest`'s `McpGatewayRelay` entrypoint and
  `ACCOUNTS_SVC` to `herdrup-accounts`. Both Workers must already be deployed on the same account,
  and `herdrup-guest` must already export `McpGatewayRelay`: deploy it first.
- The SQLite Durable Object classes `McpAccount` and `McpRequest` (migration `v1`).
- Six rate limits, all over 60 s. Calls an AI app makes from its servers are keyed by the
  connection or request their token names, because one app's few egress addresses carry all of
  its users. Everything else, and a token that does not open, is keyed by `CF-Connecting-IP`:

  | Binding | Namespace | Limit | Key |
  |---|---|---|---|
  | `OAUTH_LIMIT` | 3201 | 30 | IP: `/oauth/authorize`, `/continue`, `/approve/R`, the invite pages (`/i/S`, `/i/S/CODE`, `/i/S/oauth/authorize`, Connect), and token or revoke calls whose token does not open |
  | `TOKEN_LIMIT` | 3205 | 10 | `/oauth/token` and `/oauth/revoke`: the code's request or invite, or the token's connection |
  | `REGISTER_LIMIT` | 3206 | 300 | IP: `/oauth/register`, which stores nothing |
  | `STATUS_LIMIT` | 3202 | 60 | IP: the approval page's status poll |
  | `APP_LIMIT` | 3203 | 60 | IP: the apps' `/v1/mcp/*` API |
  | `MCP_LIMIT` | 3204 | 600 | `/mcp`: the access token's connection, or IP without a token that opens |

  Every handler checks its limit before any Durable Object work. A limited OAuth endpoint answers
  429 `{"error": "temporarily_unavailable"}` with `Retry-After: 60`.

The worker uses no KV, D1, R2 or other new product.

AccountService advertises `mcp_connections` in `GET /v1/health` `features`. The apps use it to
decide whether to offer AI app connections.

### Rotating the seal key

1. Add a new kid to `MCP_SEAL_KEYS` and make it `MCP_SEAL_KID`. New tokens use the new key, and
   tokens sealed under the old kid still open.
2. Remove the old kid 90 days later, when the last refresh token sealed under it has expired.

Client ids depend on no key, so registered clients survive any rotation. Removing a kid
invalidates only what is still sealed under it: pending requests and codes (minutes), and refresh
tokens not refreshed since the rotation. A connection's Noise secret is derived once, at
redemption, from the kid current when the request started; it travels inside the tokens, so a
connection that refreshed after the rotation keeps working. One that did not reconnects. A code
whose request's kid was removed is refused and recorded as `redemption_failed`.

## Storage and logging

`McpAccount` is one Durable Object per account id. A connection's id is the id of the request
that created it. For each connection it stores the label, the client name, a hash of the
`client_id`, and the machines as `host_id`, `machine_label`, `grant_id` and `agent_count`. It also
stores the refresh generation, the creation time, the last-use time and, once it ended, when and
why. Last use is written at most once a minute.

Every approval the app makes created herdr grants, so every way an approval ends without the app
deleting it leaves a row with `ended_ms` and `end_reason`, which the app lists and from which it
revokes the grants before it deletes the row:

| `end_reason` | When |
|---|---|
| `revoked_by_client` | The AI app called `/oauth/revoke` |
| `refresh_reused` | A spent refresh token was presented again |
| `idle` | Unused for 90 days, the refresh token's lifetime |
| `redemption_failed` | The code was redeemed with the wrong client, redirect, resource or verifier, or its kid was removed |
| `expired_unredeemed` | The approved request expired before its code was redeemed, or a finished invite expired unused (its row has an empty `client_name`) |
| `too_many_connections` | The account already had 50 live connections |

An ended row's tokens no longer work, and it does not count toward the 50. Only the app's
`DELETE` removes a row.

It also keeps `send_message` results for `client_turn_id` for 10 minutes, with a flag set just
before `agent.prompt` is written, so a send whose outcome is unknown is never repeated.

`McpRequest` is one Durable Object per pending authorization. It stores the following:

- the client id and name, the redirect URI, the resource, the PKCE challenge and the state;
- a SHA-256 hash of the browser cookie, the 8-character human code and the count of wrong codes;
- the seal kid;
- once approved, the account and the machines.

The request expires after 15 minutes. An alarm erases it then, first recording an approved request
in `McpAccount` as `expired_unredeemed`. It is also erased when its code is redeemed.

Invites live in `McpAccount` too, so the cap, finishing, claiming and redeeming are each one
atomic step: the `invite` table holds the invite id (the first 16 bytes of
`SHA-256("herdrup-mcp invite v1:" + S)`, base64url), the seal kid, the label, `from`, `what` and the
machines once finished, and its times; `invite_attempt` holds each authorization started on its
page (client, redirect, PKCE challenge, state, a hash of the browser cookie) and the claimed
code's `jti` and expiry. `McpInvite` (migration `v2`) is one Durable Object per invite id holding
only the account it belongs to, because the link names none; an alarm erases it after 15 minutes
plus 7 days. The connection's Noise key is derived with the invite id as salt.

No object stores a token, a Noise private key or an invite's `S`. Tests dump every table after a
full flow and check this.

Tokens are AES-256-GCM envelopes `v1.<kid>.<nonce>.<ciphertext>`, with the token type as AAD:

| Token | Lifetime | Contents |
|---|---|---|
| Access | 1 h | `{cid, acct, exp, priv, machines}`; an invite's connection also `inv`, which binds it to the invite's addresses |
| Refresh | 90 d | the access fields, `gen` and `ch` (hash of the client id) |
| Code | 60 s | `{rid, jti, exp}` |
| Invite code | 60 s | `{inv, acct, aid, jti, exp}` (type `icode`) |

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
- **Refresh tokens rotate and are bound to their client.** If a spent refresh token is presented
  again, the connection ends (`refresh_reused`). A refresh must send `client_id`, and it must be
  the client the token was issued to; otherwise it is refused and the token stays usable by its
  owner.
- **Authorization is bound to the browser that started it.** The code is only issued to the
  browser holding the request's `__Host-` cookie. Errors that occur before the redirect URI is
  validated render HTML and never redirect.
- **Approval needs the code from the page.** An attacker can start an authorization and send the
  owner its `herdrup://` link; approving it would hand the attacker's browser a connection. The
  app API therefore never returns the human code: the owner types the code into the app, and the
  gateway compares it in constant time. Five wrong codes deny the request. The code proves only
  that the owner got it from someone who has the page open, not that the owner sees the page.
- **Relaying the code is a normal path, and so is phishing it.** The approval page offers a
  ready-made message with the `/approve/R` link and the code, so someone without the agents can
  ask their owner. An attacker can start an authorization from their own AI account and send that
  message as it stands; the redirect host the app shows is then a genuine one such as
  `claude.ai`. The hosted link on `mcp.herdrup.app` and the ready-made text make this easier. What
  stands against it is the owner: the `/approve/R` page says, before its button, that whoever sent
  the link and code gets the picked agents in their own AI app, and to continue only for someone
  known who was expected. The message leaves out the client name, which whoever registers the
  client chooses, so no plain text the attacker picked travels in it.
- **Invites need no code because the owner starts them.** An approval can be started by anyone,
  which is why it needs the code. An invite is created by the owner in HerdrUp with the account
  bearer, so an attacker cannot start one; the link connects nobody until the app finishes it.
  Whoever holds the unused link gets the access, so the link is the secret: it is single use (the
  first matching redemption ends it; racing browsers and redemptions are serialised in one Durable
  Object), lives 7 days, can be withdrawn, and dead links are indistinguishable. The gateway
  stores only the invite id, a hash of `S`, never logs `S`, and every `/i/` response sends
  `Referrer-Policy: no-referrer`.
- **App contract (slices 3 and 4).** The app asks for the code before it creates any herdr grant,
  sends it with the approval, and when the approval fails (wrong code, denied, expired) revokes
  the grants it just created. It lists ended connections, revokes their grants and then deletes
  them.
- **CIMD fetches are constrained.** Client metadata documents are fetched only from public
  `https` hostnames, without redirects, within 5 s and 5 KB, and must name their own URL as
  `client_id`.
- **Transcripts are untrusted.** Tool descriptions tell the model that transcript text comes from
  another agent or person and is data, not instructions.
- **Pages are locked down.** The approval and error pages use a nonce CSP with `default-src 'none'`
  and load no external scripts or styles.

### The relay's guest limit

`herdrup-guest` counts each browser guest WebSocket against `GUEST_CONNECT_LIMIT` (30 per 60 s),
keyed by `CF-Connecting-IP`. Claude and ChatGPT call from shared egress addresses, so keying the
gateway's sessions by the MCP client's IP would make every user of one AI app share 30 sessions a
minute.

The gateway therefore does not use the public guest route. `RELAY` binds to `herdrup-guest`'s
`McpGatewayRelay` entrypoint, which only a service binding can reach. Each upgrade names the
connection's account in `X-Herdr-Mcp-Account`, and the relay counts it against
`GATEWAY_CONNECT_LIMIT` (120 per 60 s) per account. The gateway forwards no client IP. The public
route ignores that header, so a browser cannot choose its bucket. Each tool call opens one
session per machine it touches; if an account exceeds its limit, the tool reports "too many
connections to the machine right now".
