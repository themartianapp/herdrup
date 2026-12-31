// The payloads of sealed tokens (seal.ts). Field names are short because every MCP request
// carries the access token.

/** A machine a connection reaches: what the relay and the Noise handshake need. */
export interface TokenMachine {
  host_id: string;
  node_pub: string;
  relay_url: string;
  grant_id: string;
  machine_label: string;
}

/** Access token, one hour. `priv` is the connection's Noise static secret, base64url. `inv` is
 *  the invite id of a connection made through an invite: its tokens work at that invite's
 *  addresses only, and other tokens never do. */
export interface AccessToken {
  cid: string;
  acct: string;
  exp: number;
  priv: string;
  machines: TokenMachine[];
  inv?: string;
}

/** Refresh token, 90 days, rotating: `gen` must equal the connection's current generation, and
 *  `ch` is the hash of the client id it was issued to. */
export interface RefreshToken extends AccessToken {
  gen: number;
  ch: string;
}

/** A one-time authorization code: the pending request it redeems, and the code's own id. */
export interface CodeToken {
  rid: string;
  jti: string;
  exp: number;
}

/** A one-time code of an invite: the invite, its owner's account, the authorization that
 *  claimed it, and the code's own id. Sealed as its own type, so it never opens as a CodeToken. */
export interface InviteCodeToken {
  inv: string;
  acct: string;
  aid: string;
  jti: string;
  exp: number;
}
