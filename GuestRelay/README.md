# herdrup-guest

`herdrup-guest` is the Cloudflare Worker behind HerdrUp guest access (herdrup#309,
#310). An owner shares one agent with someone outside their fleet. The guest's HerdrUp
reaches the host daemon that runs the agent through this relay, so the host needs no
SSH access and no open ports.

```
guest iPhone ──WSS──► herdrup-guest (one Durable Object per host) ◄──WSS── host daemon
        └──────────── Noise_IK end to end: the relay only pipes ciphertext ────────────┘
```

The host keeps one WebSocket open to the relay. Each guest connection becomes a numbered
session on that socket. The guest and the host run a Noise_IK handshake through the
relay, which authenticates the guest's device key and encrypts everything after that.
The relay never holds a key that can read the traffic.

The relay also counts active installs: the HerdrUp apps send an anonymous ping at most
once a day (`POST /v1/ping`, see [Usage ping](#usage-ping)) and, during a new install's
first 14 days, one signal per first-use step (`POST /v1/first-step`, see
[First steps](#first-steps)). With the same switch on, the iOS app also sends its crash
and hang reports (`POST /v1/crash`, see [Crash reports](#crash-reports)).

## Privacy

- **Logs:** each log line is a JSON object with only `endpoint`, `outcome` and, for
  closes, `code`. The relay never logs payloads, the close reasons that peers send,
  secrets, host ids, invite ids, keys, blobs, IP addresses or request paths. The `/i`
  landing page, the `/web/` browser guest and their assets are served before the Worker
  runs. `/i/<payload>` and other `/web/` paths reach the Worker, which hands them the same
  page from `ASSETS` without logging anything.
  `POST /v1/ping` and `POST /v1/first-step` log nothing about a signal, accepted or
  refused: only a missing binding or an internal error logs, with just `endpoint` and
  `outcome`. `POST /v1/crash` and its admin reads log the same way: nothing about a report
  or a read.
- **Platform logs:** `wrangler.toml` turns off Workers Logs (including invocation logs,
  which record every request URL), traces and Logpush, so Cloudflare keeps no record of
  invite paths. `wrangler tail` still shows request URLs to whoever runs it, so don't tail
  a production relay while invites are in use.
- **Storage:** each host's Durable Object stores in SQLite the SHA-256 of the host's relay
  secret, the next session id, and the ids and expiries of its live short invites (for
  the per-host cap). Each short invite's own Durable Object stores its encrypted blob, the
  owning `host_id` and the expiry; an alarm deletes all three at expiry.
- **Usage ping and first steps:** each accepted ping becomes one Analytics Engine data
  point in the `herdrup_usage` dataset: the app's random install id, the client, its
  version and its build. Each accepted first-step signal becomes one Analytics Engine data
  point in the `herdrup_first_steps` dataset: the same install id, client, version, build,
  step name, and (only for `connected` or `connect_failed`) `herdr` or `reason`. The Worker
  writes nothing else: not the IP, headers, country or user agent, and it stores the
  signals nowhere else. The shared per-IP ping limit keys Cloudflare's rate-limit counter
  on `CF-Connecting-IP`, as the connect limits do. The install id is 16 random bytes made
  on the device, derived from no device, Apple or account identifier.
- **Crash reports:** each accepted report becomes one R2 object, rebuilt from the
  validated fields of [Crash reports](#crash-reports): app version and build, OS, device
  model, exception, termination reason or hang duration, and stacks as binary names, UUIDs
  and offsets. No IP, headers, country, user agent or install id, so a report can't be
  tied to an install's pings. The bucket deletes each object after 90 days. The per-IP
  crash limit keys a rate-limit counter on `CF-Connecting-IP`, as the others do.
- **Invite links:** the invite lives in the path of `/i/<payload>`, so it reaches the
  Worker once, on the way to the landing page. Nothing stores or logs it, and the page is
  `Cache-Control: no-store` and `Referrer-Policy: no-referrer`. The "Open in HerdrUp"
  button carries it in the fragment of `herdrup://guest-invite#<payload>`, which never
  leaves the device, and "Open in browser" in the fragment of `/web/#<payload>`, which
  the browser never sends. For a short link both carry the decrypted payload.
  - The earlier `/i#<payload>` form kept the invite away from the server, but iMessage
    splits a link at `#` into two messages, so the recipient got a bare `/i` link and a
    stray `#eyJ…` text. The page still reads the fragment, so old links keep working.
- **Short invite links:** a v1 invite link is ~790 characters, which WhatsApp doesn't
  turn into a link. The host daemon instead encrypts the v1 invite JSON with AES-128-GCM
  under a fresh random key, stores the ciphertext here under a random id
  (`PUT /v1/invite/<id>`), and shares `/i/<id><key>`: one path segment of 34 characters,
  12 for the id and 22 for the key. The relay stores only ciphertext and never stores the
  key. The key reaches the Worker only in the landing page's path, exactly as a long
  link's whole invite does, and is neither logged nor stored. The page fetches the blob by
  id alone from `GET /v1/invite/<id>` and decrypts it in the browser.

## Endpoints

| Endpoint | Behaviour |
| --- | --- |
| `GET /v1/health` | 200 `{"ok":true,"version":"…"}` |
| `GET /i/<payload>` | The invite landing page. `<payload>` is the b64url invite (`A-Z a-z 0-9 - _`, 1 to 4096 characters); anything else is 404 `not_found`. The page's script reads the payload from the path, shows who shared which agent, links "Open in HerdrUp" to `herdrup://guest-invite#<payload>` and "Open in browser" to `/web/#<payload>`. It also links to the App Store on an iPhone or iPad, and to HerdrUp Desktop's latest release on a Windows, Mac or Linux computer. An invite with `acct: 1` (the guest may keep it in a HerdrUp account) replaces "Open in browser" with "Continue with Apple" and "Continue with Google", linked to `/web/#<payload>&bind=1&provider=apple` and `…&provider=google` (the browser guest signs in with that provider when it must, then accepts bound to the account), and "Only this device", linked to `/web/#<payload>`; the page itself never signs in or calls the account service. A path of exactly 34 b64url characters is a short link `<id><key>`: the script fetches `GET /v1/invite/<id>`, decrypts it (see [Short invites](#short-invites)) and renders the payload inside the same way. A 404 there shows "This invite has expired or was revoked." |
| `GET /i` | The same page for older `/i#<payload>` links: its script falls back to `location.hash`. |
| `GET /web/` | The browser guest (see [Browser guest](#browser-guest)). Its files are served as they are; every other `GET /web/<path>` gets its `index.html`. `/web` and `/web/index.html` redirect to `/web/`. |
| `GET /v1/host/<host_id>` | The host's WebSocket. Needs `Authorization: Bearer <relay_secret>`. |
| `GET /v1/guest/<host_id>` | A guest WebSocket. No auth here: Noise authenticates the guest. |
| `PUT /v1/invite/<id>` | Stores a short invite's blob. Needs `Authorization: Bearer <relay_secret>` and `X-Herdr-Host: <host_id>`, checked against that host's stored hash like `/v1/host`. The host must have connected at least once: the invite endpoints never enroll a `host_id` (see [Host authentication](#host-authentication)). Counts toward the per-IP host connect limit. `X-Herdr-Expires: <unix seconds>` must be in the future and at most 30 days away. The body is the raw blob (`application/octet-stream`), 29 to 2048 bytes. 201 with no body when stored. |
| `GET /v1/invite/<id>` | The blob, `application/octet-stream` and `Cache-Control: no-store`. No auth. 404 `not_found` when absent or expired. |
| `DELETE /v1/invite/<id>` | Same auth as `PUT`. 204 with no body, also when the blob is already gone. Only the host that stored it may delete it. |
| `POST /v1/ping` | The anonymous usage ping. No auth. The body is exactly the JSON in [Usage ping](#usage-ping), at most 512 bytes. 204 with no body once counted. |
| `POST /v1/first-step` | A first-use funnel step for a new install. No auth. The body is exactly the JSON in [First steps](#first-steps), at most 512 bytes. 204 with no body once counted. |
| `POST /v1/crash` | A crash or hang report. No auth. The body is exactly the JSON in [Crash reports](#crash-reports), at most 65536 bytes. 204 with no body once stored. |
| `GET /v1/crash/reports`, `GET /v1/crash/reports/<key>` | Admin reads of stored reports: `Authorization: Bearer <CRASH_ADMIN_TOKEN>`. 404 when the secret isn't set. See [Crash reports](#crash-reports). |

A `host_id` is b64url (no padding) of 16 bytes, so 22 characters. A `relay_secret` is
b64url of 32 bytes, so 43 characters. The Durable Object is `idFromName(host_id)`. A short
invite `id` is b64url of 9 random bytes, so 12 characters, and its own Durable Object is
`idFromName(id)`.

Every error before the WebSocket upgrade, and every invite and ping error, returns JSON
`{"error":"<code>"}` and also sends the header `X-Herdr-Guest-Error: <code>`. The header
is there because URLSessionWebSocketTask can't read the body of a failed upgrade.

A browser can't read the status of a failed upgrade at all, so three guest refusals are
not HTTP errors when the request is a WebSocket upgrade: the relay accepts the upgrade
(101) and closes it at once with the close code below and the code as its reason, for
example close 4429 with reason `rate_limited`. Each close code is 4000 plus the HTTP status
it replaces. The socket never reaches the host and opens no session. A guest request that
isn't an upgrade still gets 426, and the host endpoint keeps its HTTP errors.

| Status | Code | When |
| --- | --- | --- |
| 401 | `unauthorized` | Host socket and invite `PUT`/`DELETE`. The bearer is missing or malformed (refused in the Worker, before any Durable Object), or its hash doesn't match the stored one. For invite `PUT`/`DELETE`, also a `host_id` with no stored hash yet. |
| close 4503 | `host_offline` | Guest only. No host socket is connected. |
| close 4504 | `host_busy` | Guest only. The host already has 32 open sessions. |
| close 4429 | `rate_limited` | Guest. More than 30 guest connects from one `CF-Connecting-IP` in 60 s, or, on the MCP gateway's entrypoint, more than 120 from one HerdrUp account. Checked in the Worker before any Durable Object is reached. |
| 429 | `rate_limited` | Keyed by `CF-Connecting-IP`: more than 10 host connects and invite `PUT`/`DELETE` together in 60 s, checked in the Worker before any Durable Object is reached. Also more than 60 pings and first-step signals together in 60 s, and more than 10 crash reports in 60 s, each on a separate budget that never spends the connect limits. |
| 426 | `upgrade_required` | Either role. The request isn't a WebSocket upgrade. |
| 404 | `not_found` | Any other method or path, or a malformed `host_id` or invite `id`. Also `GET /v1/invite/<id>` when the blob is absent or expired, and the crash admin reads when `CRASH_ADMIN_TOKEN` isn't set or the key is malformed or absent. |
| 405 | `method_not_allowed` | `/v1/ping`, `/v1/first-step` or `/v1/crash` with any method but `POST`. Sends `Allow: POST`. |
| 400 | `bad_request` | Ping or first-step signal. The body is over 512 bytes, isn't UTF-8 JSON, or isn't exactly the contract object: other or missing keys, `v` other than `1`, or a field out of range. |
| 400 | `bad_request` | Crash report. The body isn't UTF-8 JSON or isn't exactly the report object. Also a crash admin list with a `prefix` not under `v1/`. |
| 413 | `too_large` | Crash report. The body is over 65536 bytes. |
| 401 | `unauthorized` | Crash admin reads with a bearer other than `CRASH_ADMIN_TOKEN`. |
| 400 | `bad_request` | Invite `PUT`/`DELETE`. `X-Herdr-Host` isn't a `host_id`, or the `PUT` body is under 29 bytes (nonce, one byte, tag). |
| 400 | `bad_expiry` | Invite `PUT`. `X-Herdr-Expires` isn't whole unix seconds in the future and at most 30 days away. |
| 413 | `too_large` | Invite `PUT`. The body is over 2048 bytes. |
| 409 | `exists` | Invite `PUT`. A live blob already holds this `id`, from another host or with other bytes. The same host sending the same bytes again gets 201 (see [Short invites](#short-invites)). |
| 429 | `too_many_invites` | Invite `PUT`. The host already has 200 live short invites. |
| 403 | `forbidden` | Invite `DELETE`. Another host stored this blob. |

### Host authentication

The relay uses trust on first use:
- The first host connect for a `host_id` stores SHA-256 of its secret. Only a host
  connect enrolls: invite `PUT`/`DELETE` for a `host_id` with no stored hash get 401 and
  store nothing. The daemon always has its host socket connected before it creates an
  invite, so it is always enrolled by then.
- Every later connect and invite request must match that hash. The relay compares with
  `crypto.subtle.timingSafeEqual`. A mismatch gets 401.

There is only one host socket at a time. A newer authenticated connect replaces the old
socket, which closes with code **4000**. Its guests close with 1001 `host_offline`.

### Framing

A guest socket carries raw bytes: each binary message is one DATA payload.

Messages on the host socket are binary frames: `type u8 | session u32 BE | payload`.

| Type | Direction | Payload |
| --- | --- | --- |
| `0x01` OPEN | relay → host | Empty. A guest connected. |
| `0x02` DATA | both ways | The bytes from or for that guest. |
| `0x03` CLOSE | both ways | Host → relay: an optional UTF-8 reason of at most 123 bytes, which becomes the guest's close reason. Relay → host: always empty. |

Session ids start at 1 and increase. They are stored per `host_id`, so they keep
increasing across host reconnects and Durable Object restarts. After 2^32−1 they wrap
to 1, and allocation skips any id that a socket still holds.

### Close propagation and limits

- **Guest closes:** the host gets CLOSE for that session.
- **Host sends CLOSE:** the guest closes with 1000 and the host's reason. A reason that
  is over 123 bytes or isn't valid UTF-8 is sent empty.
- **Host socket drops or is replaced:** every one of its guests closes with 1001
  `host_offline`.
- **Oversize message:** a message over **70000 bytes** closes the socket that sent it
  with **1009**. For a host frame, the 5-byte header counts toward the limit.
- **Guest protocol errors:**
  - text other than `ping` closes the guest with 1003;
  - when the relay closes a guest itself (1009 or 1003), the host gets CLOSE for that
    session.
- **Host protocol errors:**
  - text other than `ping` closes the host with 1003;
  - a frame under 5 bytes, an OPEN from the host, or an unknown type closes it with 1002;
  - DATA or CLOSE for a session that isn't open is dropped.
- **Keepalive:** a text `ping` from either side gets a text `pong` from the hibernation
  auto-response, without waking the Durable Object. The host pings every 25 s.

The Durable Object uses the WebSocket Hibernation API. Routing lives in socket tags and
attachments, and the secret hash and session counter live in SQLite, so an idle host
costs nothing while its object hibernates.

### Short invites

A short invite link is `https://guest.herdrup.app/i/<id><key>`: one path
segment of exactly 34 b64url characters, the 12-character `id` and then the 22-character
key (16 random bytes). Any other `/i/<payload>` is a long v1 link, which stays valid.

- **Blob:** the v1 invite JSON, encrypted with AES-128-GCM under the key, a random
  12-byte nonce, and the ASCII `id` as additional data. The blob is
  `nonce (12) || ciphertext || tag (16)`, at most 2048 bytes.
- **Store:** the host daemon `PUT`s the blob with its expiry. The blob's Durable Object
  keeps the blob, the owning `host_id` and the expiry, and sets an alarm that deletes all
  three at expiry. A blob past its expiry is already gone to `GET` before the alarm runs.
- **Retry:** a `PUT` of the same bytes again from the host that stored them, as the daemon
  sends after a slow first `PUT`, gets 201 and changes nothing (the first expiry stands).
  If the first blob lapsed before the retry reached it, the retry stores it anew under its
  own expiry. Any other `PUT` to a live `id` gets 409 `exists`.
- **Cap:** the host's own Durable Object keeps the ids and expiries of its live invites,
  each at the expiry its blob holds, and refuses a 201st with 429 `too_many_invites`. A
  retry takes no second slot.
- **Delete:** the daemon deletes the blob when the invite is revoked or redeemed. Another
  host gets 403 `forbidden`.
- **Open:** the landing page fetches `GET /v1/invite/<id>` from its own origin (never
  sending the key), decrypts the blob in the browser with WebCrypto, requires the
  invite's `relay` to equal the page's origin, and renders the payload like a long link.

### Usage ping

HerdrUp counts its daily, weekly and monthly active installs, by platform and version,
from an anonymous ping. App Store Connect counts only users who opted in to share with
developers. The apps send it on by default, with a switch in Settings › About:

```
POST /v1/ping
Content-Type: application/json

{"v":1,"install":"<id>","app":"ios","version":"1.4.0","build":"212"}
```

- `v` is `1`.
- `install` is 16 random bytes as b64url without padding (22 characters), made on the
  device on first launch.
- `app` is one of `ios`, `ipados`, `macos-catalyst`, `android`, `desktop-macos`,
  `desktop-linux`, `desktop-windows` or `web` (the guest web app).
- `version` and `build` are 1 to 32 characters of `0-9 A-Z a-z . _ -`.

No other key is allowed. A client sends at most one ping per UTC day, when it comes to
the foreground or starts. The guest web keeps its install id in the browser's local
storage and pings at most once per UTC day.

The Worker writes one data point to the `USAGE` binding (dataset `herdrup_usage`):
`index1` is the install id, `blob1` the app, `blob2` the version, `blob3` the build and
`double1` is `1`. Analytics Engine keeps data points for three months.

To read the numbers, query the
[Analytics Engine SQL API](https://developers.cloudflare.com/analytics/analytics-engine/sql-api/)
with an account API token that has Account Analytics Read (keyring `cloudflare-vcf`).
For example, daily installs by app over the last 30 days:

```sh
curl "https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID/analytics_engine/sql" \
  --header "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
  --data "SELECT toStartOfDay(timestamp) AS day, blob1 AS app, count(DISTINCT index1) AS installs
          FROM herdrup_usage WHERE timestamp > NOW() - INTERVAL '30' DAY
          GROUP BY day, app ORDER BY day"
```

Weekly and monthly actives are the same `count(DISTINCT index1)` over 7 and 30 days.
Group by `blob2` for versions.

### First steps

During a new install's first 14 days, under the same Settings switch as the daily ping,
the native apps report once each when a first-use milestone happens:

```
POST /v1/first-step
Content-Type: application/json

{"v":1,"install":"<id>","app":"ios","version":"1.4.0","build":"212","step":"connected","herdr":"ordinary"}
```

- `v`, `install`, `version` and `build` follow the same rules as `/v1/ping`.
- `app` is one of `ios`, `ipados`, `macos-catalyst`, `android`, `desktop-macos`,
  `desktop-linux` or `desktop-windows` (not `web`).
- `step` is one of `opened`, `connect_tried`, `connect_failed`, `connected`,
  `agent_seen`, `message_sent` or `push_allowed`.
- `herdr` (`ordinary` or `ours`) is required with `connected` and forbidden with every
  other step.
- `reason` (`no_answer`, `login_refused`, `host_key`, `herdr_missing`, `herdr_too_old` or
  `other`) is required with `connect_failed` and forbidden with every other step.

No other key is allowed, and the body is at most 512 bytes. The Worker shares `PING_LIMIT`
with `/v1/ping` and writes one data point to the `FIRST_STEPS` binding (dataset
`herdrup_first_steps`): `index1` is `install`, `blob1..blob6` are `app`, `version`,
`build`, `step`, `herdr` (or `""`) and `reason` (or `""`), and `double1` is `1`.

### Crash reports

The app collects its own crash and hang diagnostics from MetricKit (owner decision
2026-11-13), because TestFlight's crash logs often never reach App Store Connect's API. It
sends them only while Settings › About › "Share anonymous usage count" is on, and turning
that off deletes any report still queued on the device. MetricKit hands the app a crash or
hang on its next launch; the app reduces it to this, and sends at most 5 a UTC day,
keeping up to 20 on the device until the relay accepts them:

```
POST /v1/crash
Content-Type: application/json

{"v":1,"kind":"crash","version":"1.3.4","build":"245","os":"iPhone OS 27.2 (24C101)",
 "device":"iPhone19,4","exception":{"code":0,"signal":6,"type":10},
 "termination":"Namespace SIGNAL, Code 6 Abort trap: 6",
 "binaries":[{"name":"Herdr","uuid":"913AE206-9644-328F-9952-176ECA385CA0"}, …],
 "stacks":[{"attributed":true,"frames":[[0,740520],[0,3347124], …]}, …]}
```

- `v` is `1`; `kind` is `crash` or `hang`.
- `version` and `build` are 1 to 32 characters of `0-9 A-Z a-z . _ -`; `device` the same
  plus `,` (a model identifier such as `iPhone19,4`); `os` 1 to 64 printable ASCII
  characters, as MetricKit writes it.
- A crash may carry `exception` (any of `type`, `code`, `signal`, integers: the Mach
  exception type and code and the signal) and `termination` (MetricKit's termination
  reason, 1 to 512 printable ASCII characters). A hang may carry `hangSeconds`, 0 to 86400.
- `binaries` lists each binary the stacks name once: its file name (1 to 128 printable
  ASCII characters) and its Mach-O UUID, upper-case. At most 8192.
- `stacks` is one entry per thread (more if a frame had more than one caller), `attributed`
  true for the thread MetricKit blames. Each frame is `[binary index, offset into that
  binary's __TEXT segment]`, the top of the stack first. 1 to 512 frames a stack, at most
  1024 stacks and 8192 frames in all.
- `truncated: true` when the app dropped threads or frames to fit 64 KB.

No other key is allowed, so nothing else MetricKit reports can arrive: not the Objective-C
exception message (which can quote app data), the region format, the PID, the bundle id or
memory region details. The body is at most 65536 bytes (413 `too_large` above that).

The Worker rebuilds the report from its validated fields and stores it as one object in
the `CRASHES` R2 bucket (`herdrup-crash-reports`), keyed
`v1/<UTC day>/<version>-<build>/<kind>-<22 random b64url characters>.json`, with nothing
else: not the IP, headers, country or user agent. The bucket's lifecycle rule deletes each
object 90 days after upload, the time GitHub keeps the matching dSYMs.

**Why R2.** Analytics Engine can't hold a 64 KB blob. R2 is already enabled on the account
and, at this volume, free (10 GB-month and a million writes a month; at most 64 KB a report).
One object per report lists by day and build through a key prefix, a bucket lifecycle rule
enforces the 90 days whatever the code does, and reads are free of egress charges. KV with an
`expirationTtl` would also fit, but its free tier stops at 1000 writes and 1000 lists a day
and it lists eventually consistently; nothing here needs KV's edge caching.

**Reading them.** `GET /v1/crash/reports?prefix=v1/2026-11-13/` lists keys (500 a page,
`cursor` for the next) and `GET /v1/crash/reports/<key>` returns one report. Both need
`Authorization: Bearer <CRASH_ADMIN_TOKEN>`, a Worker secret of at least 32 characters;
without the secret they are 404 and with another bearer 401. They spend no rate limit.
`Tools/crash/symbolicate.py` (repo root) reads them, fetches the TestFlight run's
`dSYMs-<build>` artifact and symbolicates each report with `atos` or `llvm-symbolizer`:

```sh
CRASH_ADMIN_TOKEN=… Tools/crash/symbolicate.py --prefix v1/2026-11-13/ --out /tmp/crashes
```

## MCP gateway entrypoint

The hosted MCP gateway (`McpGateway/`, herdrup-mcp) opens its guest sockets through a service
binding to the named entrypoint `McpGatewayRelay`, not the public route. The entrypoint serves
only the guest upgrade `GET /v1/guest/<host_id>` and is otherwise the same as a browser guest:
the same Durable Object, the same Noise session admitted by the host, the same close-code
refusals. What differs is the limit. The gateway calls from the AI apps' shared server
addresses, so instead of `CF-Connecting-IP` it is keyed by the HerdrUp account the gateway
names in `X-Herdr-Mcp-Account` (`[A-Za-z0-9_-]{1,128}`, else 400 `bad_request`), on its own
`GATEWAY_CONNECT_LIMIT`. No route reaches a named entrypoint, only a service binding from a
Worker on this Cloudflare account, so a browser can't name an account; on the public route the
header is ignored and the per-IP limit applies.

## Bindings

| Binding | Kind | Purpose |
| --- | --- | --- |
| `HOSTS` | Durable Object `HostRelay` (SQLite, migration `v1`) | One object per `host_id` |
| `INVITES` | Durable Object `InviteBlob` (SQLite, migration `v2`) | One object per short invite `id` |
| `GUEST_CONNECT_LIMIT` | Rate limit, 30 per 60 s | Guest connects, keyed by `CF-Connecting-IP` |
| `GATEWAY_CONNECT_LIMIT` | Rate limit, 120 per 60 s | Guest connects from herdrup-mcp through the `McpGatewayRelay` entrypoint, keyed by the HerdrUp account it names. See [MCP gateway entrypoint](#mcp-gateway-entrypoint). |
| `HOST_CONNECT_LIMIT` | Rate limit, 10 per 60 s | Host connects plus invite `PUT`/`DELETE`, keyed by `CF-Connecting-IP` |
| `PING_LIMIT` | Rate limit, 60 per 60 s | `POST /v1/ping` and `POST /v1/first-step`, keyed by `CF-Connecting-IP`; its own budget, apart from the connect limits |
| `USAGE` | Analytics Engine dataset `herdrup_usage` | One data point per accepted ping. Analytics Engine creates the dataset on the first write. |
| `FIRST_STEPS` | Analytics Engine dataset `herdrup_first_steps` | One data point per accepted first-step signal. Analytics Engine creates the dataset on the first write. |
| `CRASH_LIMIT` | Rate limit, 10 per 60 s | `POST /v1/crash`, keyed by `CF-Connecting-IP`; its own budget |
| `CRASHES` | R2 bucket `herdrup-crash-reports` | One object per accepted crash or hang report; a lifecycle rule deletes it after 90 days |
| `ASSETS` | Static assets from `public/` | The `/i` page and the `/web/` browser guest. The Worker serves `/i` for `/i/<payload>`, and `/web/` for any `/web/` path that matches no file. |

One optional secret: `CRASH_ADMIN_TOKEN` (at least 32 characters) for the crash admin
reads. Without it they are 404 and everything else works.

## Browser guest

`public/web/` is the browser build of herdrup-desktop's guest screens (web guest
contract, "Hosting"), copied unchanged from that repo's `dist-web/`. Its `manifest.json`
names the source commit, the build command and every file's SHA-256. `npm test` runs
`scripts/web-bundle.mjs` under `node --test`, which fails when a file differs from the
manifest, is missing, or isn't listed in it, and when `index.html` links to a same-origin file
outside the bundle (`/static/*`, `/favicon.ico`, or one on a `relays.json` origin) that
`public/` doesn't have. To update it, build at a herdrup-desktop
commit on `main` and replace the directory:

```sh
git -C herdrup-desktop checkout <commit>
(cd herdrup-desktop && bun install --frozen-lockfile && bun run build:guest-web)
rm -rf GuestRelay/public/web && cp -r herdrup-desktop/dist-web GuestRelay/public/web
node GuestRelay/scripts/web-bundle.mjs
```

`npm test` then runs `scripts/web-fragment.test.mjs` (`npm run test:web-fragment`), which
loads `public/web` in headless Chrome (set `CHROME` if it isn't at a usual path) with every
fragment the invite landing links: `<payload>`, `<payload>&bind=1` and
`<payload>&bind=1&provider=apple|google`. The plain link must reach the invite's host; a bind
link must show the invite for the account choice. Every host but the local server fails to
resolve, so nothing reaches the network. A bundle built before herdrup-desktop #543 (account
shares, step 6) fails the bind links.

`public/_headers` sends every `/web/` response the policy below, `Referrer-Policy:
no-referrer` and `X-Content-Type-Options: nosniff`. `index.html` is `Cache-Control:
no-store`; `/web/assets/*`, whose names carry a content hash, are cached for a year as
`immutable`. The bundle's `index.html` carries the same policy as a meta tag, less
`frame-ancestors`, which only a header can set.

```
default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' blob: data:; media-src 'self' blob:; font-src 'self'; connect-src 'self' wss://guest.herdrup.app wss://guest.herdrup.themartian.app https://accounts.herdrup.app; frame-src https://sandbox.herdrup.app; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; object-src 'none'
```

`'unsafe-inline'` is for styles only, as the owner approved; the build has no inline
script.

## Develop and deploy

Needs Node 22 or later (`engines` in `package.json`), because the pinned wrangler
requires it.

```sh
cd GuestRelay
npm install
npm test                 # public/web against its manifest, vitest in workerd, then the bundle's invite links in Chrome
npm run typecheck
npx wrangler deploy --dry-run --outdir /tmp/guestrelay-dry   # bundle check only
wrangler deploy
```

Before the first deploy with crash reports, create the bucket, its 90-day lifecycle rule
and the admin secret once (a deploy fails while a bound bucket is missing):

```sh
wrangler r2 bucket create herdrup-crash-reports
wrangler r2 bucket lifecycle add herdrup-crash-reports expire-90-days --expire-days 90 --force
wrangler r2 bucket lifecycle list herdrup-crash-reports
openssl rand -base64 33 | tr '+/' '-_' | tr -d '=\n' | wrangler secret put CRASH_ADMIN_TOKEN
```

`wrangler.toml` routes two custom domains with `custom_domain = true`, so a deploy
attaches both: `guest.herdrup.app` (current) and `guest.herdrup.themartian.app` (the
name before 2026-11-02). Keep the old one attached: invites, guests and herdr hosts that
were set up earlier name it as their relay, and an invite only opens on the relay it names.
Both zones must be on the deploying account. To attach a domain by hand, remove the
`routes` entry and use the dashboard: Workers → herdrup-guest → Settings → Domains & Routes.

## Rollback

- **Bad code in a later version:** run `wrangler deployments list` and then
  `wrangler rollback <version-id>`. You can also pick a version in the dashboard under
  Deployments. Rollback can't cross a Durable Object migration. For a version from
  before a migration, deploy a fixed version instead.
- **Take guest access offline:** detach both `guest.herdrup.app` and `guest.herdrup.themartian.app` in Domains &
  Routes. The Worker and its stored host hashes stay intact.
  - Host daemons keep retrying with backoff: 2 s, doubling to 60 s.
  - Guests see the relay as unreachable.
  - Reattach the domain to restore service. Hosts reconnect by themselves.
- **Remove the relay entirely:** run `wrangler delete`. This also deletes every host's
  stored secret hash. A redeploy then trusts the first connect again, as on day one.
  Hosts reconnect with their existing `host.json`. Until a host reconnects, anyone who
  knows its `host_id` from an invite could claim it first. Noise still stops them from
  posing as the host, but the real host gets 401 until it makes a new `host.json`, and
  that invalidates its invites.
- **Revoke one guest:** this happens on the host, not the relay. Run
  `herdr guest revoke <id>` there.
