// Prints values the apps can check their own code against. The key is for tests only.
import { createPrivateKey, createPublicKey } from "node:crypto";
import { b64u, parseKey, sha256 } from "../src/crypto.ts";
import { vouchCode, vouchCommit } from "../src/vouch.ts";
import { inviteLookup, inviteProof } from "./helpers.ts";
const d = Buffer.alloc(32, 7);
const der = Buffer.concat([Buffer.from("303102010104", "hex"), Buffer.from("20", "hex"), d, Buffer.from("a00a06082a8648ce3d030107", "hex")]);
const pub = createPublicKey(createPrivateKey({ key: der, format: "der", type: "sec1" })), spki = b64u(pub.export({ format: "der", type: "spki" }));
const id = parseKey(spki)!.id, secret = b64u(Buffer.alloc(32, 9));
console.log(JSON.stringify({ privateKeyHex: d.toString("hex"), spki, deviceId: id, codeVerifier: "a".repeat(43), codeChallenge: b64u(sha256("a".repeat(43))), vouchCommit: vouchCommit(id, "n".repeat(43)), vouchCode: vouchCode(id, "T".repeat(43), "H".repeat(43), "n".repeat(43), "t".repeat(43)), inviteSecret: secret, inviteLookup: inviteLookup(secret), inviteProofUser: inviteProof(secret, id, "user", id) }, null, 1));
