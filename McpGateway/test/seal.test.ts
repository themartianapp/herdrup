import { describe, expect, it } from "vitest";
import { b64url, fromB64url } from "../src/bytes";
import { ConfigError, Keyring } from "../src/seal";

const key = (fill: number): string => b64url(new Uint8Array(32).fill(fill));
const ring = (keys: Record<string, string>, current: string): Keyring => Keyring.fromEnv({ MCP_SEAL_KEYS: JSON.stringify(keys), MCP_SEAL_KID: current });

describe("sealed tokens", () => {
  it("round-trips a payload and binds its type", async () => {
    const keys = ring({ a: key(1) }, "a");
    const token = await keys.seal("at", { cid: "c", exp: 5 });
    expect(token.split(".").slice(0, 2)).toEqual(["v1", "a"]);
    expect(await keys.unseal("at", token)).toEqual({ cid: "c", exp: 5, typ: "at" });
    expect(await keys.unseal("rt", token)).toBeNull();
    expect(await keys.unseal("code", token)).toBeNull();
  });

  it("seals under the new kid and still opens the retired one until it is removed", async () => {
    const before = ring({ a: key(1) }, "a");
    const old = await before.seal("rt", { n: 1 });
    const rotated = ring({ a: key(1), b: key(2) }, "b");
    const fresh = await rotated.seal("rt", { n: 2 });
    expect(fresh.split(".")[1]).toBe("b");
    expect(await rotated.unseal("rt", old)).toEqual({ n: 1, typ: "rt" });
    expect(await before.unseal("rt", fresh)).toBeNull();
    const retired = ring({ b: key(2) }, "b");
    expect(await retired.unseal("rt", old)).toBeNull();
    expect(await retired.unseal("rt", fresh)).toEqual({ n: 2, typ: "rt" });
  });

  it("rejects tampering in any part", async () => {
    const keys = ring({ a: key(1), b: key(1) }, "a");
    const token = await keys.seal("at", { cid: "c" });
    const [version, kid, nonce, ciphertext] = token.split(".") as [string, string, string, string];
    const flip = (text: string): string => {
      const bytes = fromB64url(text)!;
      bytes[bytes.length - 1]! ^= 1;
      return b64url(bytes);
    };
    for (const forged of [
      `${version}.${kid}.${flip(nonce)}.${ciphertext}`,
      `${version}.${kid}.${nonce}.${flip(ciphertext)}`,
      `v2.${kid}.${nonce}.${ciphertext}`,
      `${version}.zz.${nonce}.${ciphertext}`,
      `${version}.${kid}.${nonce}`,
      "",
      "not a token",
    ]) {
      expect(await keys.unseal("at", forged)).toBeNull();
    }
    // The same key under another kid still opens: the kid only selects the key.
    expect(await keys.unseal("at", `${version}.b.${nonce}.${ciphertext}`)).toEqual({ cid: "c", typ: "at" });
    // Another key does not.
    expect(await ring({ a: key(3) }, "a").unseal("at", token)).toBeNull();
  });

  it("derives the same Noise secret per request and kid, and none for a removed kid", async () => {
    const keys = ring({ a: key(1), b: key(2) }, "a");
    const first = await keys.noiseSecret("a", "rid-1");
    expect(first).toHaveLength(32);
    expect(await keys.noiseSecret("a", "rid-1")).toEqual(first);
    expect(await keys.noiseSecret("a", "rid-2")).not.toEqual(first);
    expect(await keys.noiseSecret("b", "rid-1")).not.toEqual(first);
    expect(await keys.noiseSecret("c", "rid-1")).toBeNull();
  });

  it("refuses a malformed keyring", () => {
    expect(() => ring({ a: key(1) }, "b")).toThrow(ConfigError);
    expect(() => ring({ a: "short" }, "a")).toThrow(ConfigError);
    expect(() => Keyring.fromEnv({ MCP_SEAL_KEYS: "[]", MCP_SEAL_KID: "a" })).toThrow(ConfigError);
    expect(() => Keyring.fromEnv({ MCP_SEAL_KEYS: "{", MCP_SEAL_KID: "a" })).toThrow(ConfigError);
  });
});
