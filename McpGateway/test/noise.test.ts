import { x25519 } from "@noble/curves/ed25519.js";
import { describe, expect, it } from "vitest";
import { Initiator, guestPrologue } from "../src/noise";
import { Responder } from "./helpers";
import vector from "./vectors/noise_ik_vector.json";

// herdr's IK transcript (snow), which herdrup-desktop's Go and web guests also pin: the gateway's
// initiator must produce it byte for byte, and the test responder must read and answer it.

const hex = (text: string): Uint8Array => Uint8Array.from(text.match(/../g)!.map((byte) => parseInt(byte, 16)));
const toHex = (bytes: Uint8Array): string => Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");

describe("Noise IK vector", () => {
  it("binds the prologue to the host id", () => {
    expect(toHex(guestPrologue(vector.host_id))).toBe(vector.init_prologue);
  });

  it("reproduces herdr's handshake and transport messages", async () => {
    const staticSecret = hex(vector.init_static);
    const initiator = new Initiator({
      hostID: vector.host_id,
      hostPublicKey: hex(vector.init_remote_static),
      staticKey: { publicKey: x25519.getPublicKey(staticSecret), dh: async (peer) => x25519.getSharedSecret(staticSecret, peer) },
      ephemeralSecret: hex(vector.init_ephemeral),
    });
    const [hello, reply, ping, pong] = vector.messages;

    const helloMessage = await initiator.writeHello(hex(hello!.payload));
    expect(toHex(helloMessage)).toBe(hello!.ciphertext);

    const responder = new Responder(vector.host_id, hex(vector.resp_static), hex(vector.resp_ephemeral));
    expect(toHex(responder.readHello(helloMessage))).toBe(hello!.payload);
    expect(toHex(responder.guestPublic)).toBe(vector.init_static_public);
    const host = responder.writeReply(hex(reply!.payload));
    expect(toHex(host.message)).toBe(reply!.ciphertext);

    const { payload, session } = await initiator.readReply(host.message);
    expect(toHex(payload)).toBe(reply!.payload);
    expect(toHex(session.handshakeHash)).toBe(vector.handshake_hash);
    expect(toHex(host.hash)).toBe(vector.handshake_hash);

    const request = session.encrypt(hex(ping!.payload));
    expect(toHex(request)).toBe(ping!.ciphertext);
    expect(toHex(host.receive.decryptWithAd(new Uint8Array(0), request))).toBe(ping!.payload);
    const response = host.send.encryptWithAd(new Uint8Array(0), hex(pong!.payload));
    expect(toHex(response)).toBe(pong!.ciphertext);
    expect(toHex(session.decrypt(response))).toBe(pong!.payload);
  });

  it("rejects a reply from another host key", async () => {
    const staticSecret = hex(vector.init_static);
    const initiator = new Initiator({
      hostID: vector.host_id,
      hostPublicKey: hex(vector.init_remote_static),
      staticKey: { publicKey: x25519.getPublicKey(staticSecret), dh: async (peer) => x25519.getSharedSecret(staticSecret, peer) },
    });
    await initiator.writeHello(new Uint8Array(0));
    const forged = hex(vector.messages[1]!.ciphertext);
    forged[forged.length - 1]! ^= 1;
    await expect(initiator.readReply(forged)).rejects.toThrow();
  });
});
