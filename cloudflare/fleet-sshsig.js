// SSHSIG 验签：节点用 `ssh-keygen -Y sign -n baxian-fleet-report` 和自己的 SSH host key 签上报内容。
// 格式见 OpenSSH 的 PROTOCOL.sshsig。独立成模块以便在 Node.js 中离线单测（scripts/test-fleet-sshsig.mjs）。

export const SIG_NAMESPACE = "baxian-fleet-report";

const enc = new TextEncoder();

export function b64ToBytes(s) {
  const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/").replace(/\s+/g, ""));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function bytesEqual(a, b) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a[i] ^ b[i];
  return d === 0;
}

function concat(...parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0;
  for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}

function sshString(bytes) {
  const out = new Uint8Array(4 + bytes.length);
  new DataView(out.buffer).setUint32(0, bytes.length);
  out.set(bytes, 4);
  return out;
}

class Reader {
  constructor(buf) { this.b = buf; this.o = 0; this.v = new DataView(buf.buffer, buf.byteOffset, buf.byteLength); }
  u32() { const x = this.v.getUint32(this.o); this.o += 4; return x; }
  bytes(n) { if (this.o + n > this.b.length) throw new Error("truncated"); const x = this.b.subarray(this.o, this.o + n); this.o += n; return x; }
  str() { return this.bytes(this.u32()); }
}

export async function verifySshsig(armored, message, expectedKeyLine) {
  const b64 = armored.replace(/-----(BEGIN|END) SSH SIGNATURE-----/g, "");
  const r = new Reader(b64ToBytes(b64));
  if (new TextDecoder().decode(r.bytes(6)) !== "SSHSIG" || r.u32() !== 1) return false;
  const pubBlob = r.str();
  const namespace = r.str();
  const reserved = r.str();
  const hashAlg = new TextDecoder().decode(r.str());
  const sigBlob = r.str();

  const [type, keyB64] = (expectedKeyLine || "").trim().split(/\s+/);
  if (type !== "ssh-ed25519" || !keyB64) return false;
  if (!bytesEqual(pubBlob, b64ToBytes(keyB64))) return false;
  if (new TextDecoder().decode(namespace) !== SIG_NAMESPACE) return false;
  if (hashAlg !== "sha512" && hashAlg !== "sha256") return false;

  const pr = new Reader(pubBlob);
  if (new TextDecoder().decode(pr.str()) !== "ssh-ed25519") return false;
  const rawKey = pr.str();
  const sr = new Reader(sigBlob);
  if (new TextDecoder().decode(sr.str()) !== "ssh-ed25519") return false;
  const sig = sr.str();

  const digest = new Uint8Array(await crypto.subtle.digest(hashAlg === "sha512" ? "SHA-512" : "SHA-256", message));
  const signed = concat(enc.encode("SSHSIG"), sshString(namespace), sshString(reserved), sshString(enc.encode(hashAlg)), sshString(digest));
  const key = await crypto.subtle.importKey("raw", rawKey, { name: "Ed25519" }, false, ["verify"]);
  return crypto.subtle.verify({ name: "Ed25519" }, key, sig, signed);
}
