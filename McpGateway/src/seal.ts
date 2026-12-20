// Sealed tokens: AES-256-GCM envelopes "v1.<kid>.<nonce>.<ciphertext>", each part base64url,
// with the token type as additional data, so a token of one type never opens as another. The
// keys come from the MCP_SEAL_KEYS secret; MCP_SEAL_KID names the one that seals. Retired kids
// stay in MCP_SEAL_KEYS until the tokens they sealed have expired, so rotation logs no one out.
//
// The gateway keeps no token state of its own: access and refresh tokens carry the connection's
// machines and its Noise private key, DCR client ids carry the client's metadata, and an
// authorization code carries the pending request's id.

import { x25519 } from "@noble/curves/ed25519.js";
import { b64url, fromB64any, fromB64url, fromUtf8, randomBytes, utf8 } from "./bytes";
import type { Env } from "./env";

export type TokenType = "at" | "rt" | "client" | "code";

const VERSION = "v1";
const KID = /^[A-Za-z0-9_-]{1,32}$/;
const NONCE_BYTES = 12;
const NOISE_INFO = utf8("herdrup-mcp noise v1");

export class ConfigError extends Error {}

export class Keyring {
  readonly #keys: Map<string, Uint8Array<ArrayBuffer>>;
  readonly #imported = new Map<string, Promise<CryptoKey>>();

  constructor(keys: Map<string, Uint8Array<ArrayBuffer>>, readonly current: string) {
    if (!keys.has(current)) throw new ConfigError("MCP_SEAL_KID names no key in MCP_SEAL_KEYS");
    this.#keys = keys;
  }

  /** Parses the MCP_SEAL_KEYS and MCP_SEAL_KID secrets; throws ConfigError when they are wrong. */
  static fromEnv(env: Pick<Env, "MCP_SEAL_KEYS" | "MCP_SEAL_KID">): Keyring {
    let parsed: unknown;
    try {
      parsed = JSON.parse(env.MCP_SEAL_KEYS ?? "");
    } catch {
      throw new ConfigError("MCP_SEAL_KEYS is not JSON");
    }
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) throw new ConfigError("MCP_SEAL_KEYS is not an object");
    const keys = new Map<string, Uint8Array<ArrayBuffer>>();
    for (const [kid, value] of Object.entries(parsed)) {
      const key = typeof value === "string" ? fromB64any(value) : null;
      if (!KID.test(kid) || key === null || key.length !== 32) throw new ConfigError("MCP_SEAL_KEYS has a bad entry");
      keys.set(kid, key);
    }
    return new Keyring(keys, env.MCP_SEAL_KID);
  }

  has(kid: string): boolean {
    return this.#keys.has(kid);
  }

  #cryptoKey(kid: string): Promise<CryptoKey> | null {
    const raw = this.#keys.get(kid);
    if (raw === undefined) return null;
    let key = this.#imported.get(kid);
    if (key === undefined) {
      key = crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
      this.#imported.set(kid, key);
    }
    return key;
  }

  /** Seals `payload` under the current kid. */
  async seal(typ: TokenType, payload: object): Promise<string> {
    const key = await this.#cryptoKey(this.current)!;
    const nonce = randomBytes(NONCE_BYTES);
    const plaintext = utf8(JSON.stringify({ ...payload, typ }));
    const ciphertext = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce, additionalData: utf8(typ) }, key, plaintext));
    return `${VERSION}.${this.current}.${b64url(nonce)}.${b64url(ciphertext)}`;
  }

  /** Opens a token of type `typ`; null when it is malformed, tampered with, of another type or
   *  sealed under a kid this keyring no longer has. Expiry is the caller's check. */
  async unseal<T extends object>(typ: TokenType, token: string): Promise<(T & { typ: TokenType }) | null> {
    const parts = token.split(".");
    if (parts.length !== 4 || parts[0] !== VERSION) return null;
    const [, kid, nonceText, ciphertextText] = parts as [string, string, string, string];
    const key = KID.test(kid) ? this.#cryptoKey(kid) : null;
    const nonce = fromB64url(nonceText);
    const ciphertext = fromB64url(ciphertextText);
    if (key === null || nonce === null || nonce.length !== NONCE_BYTES || ciphertext === null) return null;
    try {
      const plaintext = await crypto.subtle.decrypt({ name: "AES-GCM", iv: nonce, additionalData: utf8(typ) }, await key, ciphertext);
      const payload = JSON.parse(fromUtf8(new Uint8Array(plaintext))) as unknown;
      if (typeof payload !== "object" || payload === null || !("typ" in payload) || payload.typ !== typ) return null;
      return payload as T & { typ: TokenType };
    } catch {
      return null;
    }
  }

  /** The connection's Noise static secret for pending request `requestId`, sealed under `kid`:
   *  HKDF-SHA256(seal key, salt = request id, info = "herdrup-mcp noise v1"). The pending request
   *  stores only the kid and its own id; the secret itself lives only inside sealed tokens. */
  async noiseSecret(kid: string, requestId: string): Promise<Uint8Array<ArrayBuffer> | null> {
    const raw = this.#keys.get(kid);
    if (raw === undefined) return null;
    const base = await crypto.subtle.importKey("raw", raw, "HKDF", false, ["deriveBits"]);
    const bits = await crypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt: utf8(requestId), info: NOISE_INFO }, base, 256);
    return new Uint8Array(bits);
  }
}

/** The X25519 public key of a Noise static secret. */
export const noisePublic = (secret: Uint8Array): Uint8Array => x25519.getPublicKey(secret);
