const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });

// encode() always returns a fresh, unshared ArrayBuffer; workers-types widens it to ArrayBufferLike.
export const utf8 = (text: string): Uint8Array<ArrayBuffer> => encoder.encode(text) as Uint8Array<ArrayBuffer>;
/** Throws on invalid UTF-8. */
export const fromUtf8 = (bytes: Uint8Array): string => decoder.decode(bytes);

export function b64url(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

const B64URL = /^[A-Za-z0-9_-]*$/;

/** Decodes unpadded base64url; null for anything else. */
export function fromB64url(text: string): Uint8Array<ArrayBuffer> | null {
  if (!B64URL.test(text) || text.length % 4 === 1) return null;
  try {
    const binary = atob(text.replace(/-/g, "+").replace(/_/g, "/"));
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
    return out;
  } catch {
    return null;
  }
}

/** Decodes standard or url-safe base64, padded or not; null for anything else. */
export function fromB64any(text: string): Uint8Array<ArrayBuffer> | null {
  return fromB64url(text.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, ""));
}

export function randomBytes(length: number): Uint8Array<ArrayBuffer> {
  return crypto.getRandomValues(new Uint8Array(length));
}

/** A random id of `bytes` bytes, base64url. 16 bytes is a 22-character, 128-bit id. */
export const randomId = (bytes = 16): string => b64url(randomBytes(bytes));

export async function sha256(data: Uint8Array | string): Promise<Uint8Array<ArrayBuffer>> {
  const bytes = typeof data === "string" ? utf8(data) : data;
  return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes as Uint8Array<ArrayBuffer>));
}

export const sha256b64 = async (data: Uint8Array | string): Promise<string> => b64url(await sha256(data));

/** Compares two strings without an early exit on the first difference. */
export function constantTimeEqual(a: string, b: string): boolean {
  const left = utf8(a);
  const right = utf8(b);
  if (left.length !== right.length) return false;
  return crypto.subtle.timingSafeEqual(left, right);
}

/** A 128-bit id as this gateway mints them: 22 base64url characters. */
export const ID_PATTERN = /^[A-Za-z0-9_-]{22}$/;
