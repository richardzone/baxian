// 测 cloudflare/fleet-sshsig.js 的验签：用临时 ed25519 密钥和本机 ssh-keygen -Y sign 生成真签名。
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const { verifySshsig, SIG_NAMESPACE } = await import(path.join(here, "..", "cloudflare", "fleet-sshsig.js"));

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "fleet-sshsig-"));
const key = (n) => {
  const p = path.join(dir, n);
  execFileSync("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", p]);
  return { priv: p, pub: fs.readFileSync(p + ".pub", "utf8").trim().split(" ").slice(0, 2).join(" ") };
};
const sign = (k, file, ns = SIG_NAMESPACE) => {
  execFileSync("ssh-keygen", ["-q", "-Y", "sign", "-f", k.priv, "-n", ns, file]);
  return fs.readFileSync(file + ".sig", "utf8");
};

let failed = 0;
const check = (name, got, want) => {
  const ok = got === want;
  if (!ok) failed++;
  console.log(`${ok ? "ok  " : "FAIL"} ${name}（得到 ${got}）`);
};

try {
  const a = key("a"), b = key("b");
  const msg = path.join(dir, "msg.json");
  const body = JSON.stringify({ host: "node1", ts: 1794862000, raw: "@now 1\n@end\n" });
  fs.writeFileSync(msg, body);
  const sig = sign(a, msg);
  const bytes = new TextEncoder().encode(body);

  check("正确签名通过", await verifySshsig(sig, bytes, a.pub), true);
  check("签名去掉 armor、压成一行也通过", await verifySshsig(sig.replace(/-----[^-]+-----/g, "").replace(/\s+/g, ""), bytes, a.pub), true);
  check("内容改了一个字节被拒绝", await verifySshsig(sig, new TextEncoder().encode(body.replace("node1", "node2")), a.pub), false);
  check("用别的机器的公钥被拒绝", await verifySshsig(sig, bytes, b.pub), false);
  fs.rmSync(msg + ".sig");
  const wrongNs = sign(a, msg, "file");
  check("namespace 不对被拒绝", await verifySshsig(wrongNs, bytes, a.pub), false);
  let threw = false, res;
  try { res = await verifySshsig("garbage", bytes, a.pub); } catch { threw = true; }
  check("垃圾签名被拒绝（抛错或 false）", threw || res === false, true);
  check("公钥不是 ed25519 被拒绝", await verifySshsig(sig, bytes, "ssh-rsa AAAA"), false);
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}
process.exit(failed ? 1 : 0);
