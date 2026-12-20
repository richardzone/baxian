#!/usr/bin/env python3
"""回归测试：scripts/add-host.sh 内置纯 Python ssh-ed25519→age1 转换、参数防护及离线 mock-SSH 全流程。"""

import base64
import hashlib
import importlib.util
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ADD_HOST_SH = ROOT / "scripts/add-host.sh"
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"

sys.path.insert(0, str(ROOT / "scripts"))
import fleet_yaml  # noqa: E402


def load_client_config():
    spec = importlib.util.spec_from_file_location("client_config", ROOT / "scripts/client-config.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def load_embedded_converter():
    """直接从 scripts/add-host.sh 提取内置纯 Python 转换函数，确保测试覆盖真实生产代码。"""
    src = ADD_HOST_SH.read_text(encoding="utf-8")
    start_marker = "# BAXIAN_SSH_ED25519_TO_AGE_START"
    end_marker = "# BAXIAN_SSH_ED25519_TO_AGE_END"
    s = src.index(start_marker) + len(start_marker)
    e = src.index(end_marker, s)
    code = src[s:e]
    ns: dict = {}
    exec(compile(code, str(ADD_HOST_SH), "exec"), ns)
    return ns["ssh_ed25519_to_age"], ns["_bech32_encode"]


def derive_age_secret_from_openssh_ed25519(priv_pem: str, bech32_encode) -> str:
    """从无口令 OpenSSH Ed25519 私钥提取 32 字节 seed，按 RFC 8032 / ssh-to-age 派生 age 私钥。"""
    lines = [ln.strip() for ln in priv_pem.splitlines() if ln.strip() and not ln.startswith("-----")]
    raw = base64.b64decode("".join(lines))
    magic = b"openssh-key-v1\0"
    if not raw.startswith(magic):
        raise ValueError("not openssh-key-v1")
    off = len(magic)

    def read_str(buf: bytes, pos: int):
        (n,) = struct.unpack(">I", buf[pos : pos + 4])
        return buf[pos + 4 : pos + 4 + n], pos + 4 + n

    cipher, off = read_str(raw, off)
    kdf, off = read_str(raw, off)
    _, off = read_str(raw, off)
    if cipher != b"none" or kdf != b"none":
        raise ValueError("expected unencrypted key")
    (nkeys,) = struct.unpack(">I", raw[off : off + 4])
    off += 4
    if nkeys != 1:
        raise ValueError("expected 1 key")
    _, off = read_str(raw, off)
    priv_blob, off = read_str(raw, off)
    po = 8  # skip checkint1, checkint2
    kt, po = read_str(priv_blob, po)
    if kt != b"ssh-ed25519":
        raise ValueError("not ssh-ed25519")
    pub, po = read_str(priv_blob, po)
    priv64, po = read_str(priv_blob, po)
    if len(priv64) != 64 or priv64[32:] != pub:
        raise ValueError("invalid ed25519 private key layout")
    seed = priv64[:32]
    h = bytearray(hashlib.sha512(seed).digest()[:32])
    h[0] &= 248
    h[31] &= 127
    h[31] |= 64
    return bech32_encode("age-secret-key-", bytes(h)).upper()


TEMPLATE_FLEET = """updated: 2026-01-01
site:
  base_domain: example.com
  default_user: owner
  acme_email: you@example.com
  planner: ""
  builder_x86: ""
  builder_arm: ""
hosts: []
"""

TEMPLATE_USERS = """{ lib, ... }:
{
  baxian.proxy.users = {
    owner = {
      protocols = [ "reality" "hysteria2" ];
      dedicatedInbound = false;
      note = "主用户";
    };
  };
}
"""


class AddHostTests(unittest.TestCase):
    def test_help_and_admin_rejected(self):
        for flag in ("-h", "--help"):
            p = subprocess.run([BASH, str(ADD_HOST_SH), flag], capture_output=True, text=True, timeout=15)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("add-host.sh", p.stdout)

        p = subprocess.run([BASH, str(ADD_HOST_SH), "admin"], capture_output=True, text=True, timeout=15)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("admin", p.stderr)

    def test_invalid_ssh_target_rejected(self):
        for bad_ssh in ("203.0.113.10", "@203.0.113.10", "ubuntu@", "a b@203.0.113.10", "u@h@extra"):
            with self.subTest(ssh=bad_ssh):
                p = subprocess.run(
                    [BASH, str(ADD_HOST_SH), "node1", "--ssh", bad_ssh, "--key", "~/.ssh/id_ed25519"],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(p.returncode, 0)
                self.assertIn("user@host", p.stderr)

    def test_init_rejects_invalid_domain(self):
        init_sh = ROOT / "scripts/init.sh"
        for bad_domain in (
            "example.com", "example.invalid", "https://myproxy.invalid", "http://myproxy.invalid",
            "my proxy.invalid", "myproxy.invalid/path", "203.0.113.10", "2001:db8::1", "myproxy.invalid:443",
        ):
            with self.subTest(domain=bad_domain):
                p = subprocess.run(
                    [BASH, str(init_sh), "--domain", bad_domain, "--email", "ops@myproxy.invalid", "--user", "alice", "--non-interactive"],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(p.returncode, 0)
                self.assertIn("根域名", p.stderr)

        for bad_host_domain in ("example.com", "203.0.113.10", "a.invalid # comment", "a.invalid:443"):
            with self.subTest(add_host_domain=bad_host_domain):
                p = subprocess.run(
                    [BASH, str(ADD_HOST_SH), "node1", "--domain", bad_host_domain],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(p.returncode, 0)

        for bad_email in ("not-an-email", "ops @myproxy.invalid", "ops#comment@myproxy.invalid"):
            with self.subTest(email=bad_email):
                p = subprocess.run(
                    [BASH, str(init_sh), "--domain", "myproxy.invalid", "--email", bad_email, "--user", "alice", "--non-interactive"],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(p.returncode, 0)
                self.assertIn("邮箱", p.stderr)

    def test_ed25519_rejects_non_canonical_and_low_order_points(self):
        ssh_ed25519_to_age, _ = load_embedded_converter()
        p = (1 << 255) - 19

        def wrap_ed_pub(raw32: bytes) -> str:
            blob = b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20" + raw32
            return "ssh-ed25519 " + base64.b64encode(blob).decode("ascii")

        # 1) 非规范编码：(x=0, y=-1=P-1, sign=1)
        non_canon = bytearray((p - 1).to_bytes(32, "little"))
        non_canon[31] |= 0x80
        with self.assertRaisesRegex(ValueError, "非规范编码"):
            ssh_ed25519_to_age(wrap_ed_pub(bytes(non_canon)))

        # 2) order-2 低阶点：(x=0, y=-1=P-1, sign=0) -> u = 0
        order2 = (p - 1).to_bytes(32, "little")
        with self.assertRaisesRegex(ValueError, "低阶点"):
            ssh_ed25519_to_age(wrap_ed_pub(order2))

        # 3) order-4 低阶点：(y=0, sign=0/1) -> u = 1
        for sign in (0, 0x80):
            order4 = bytearray(32)
            order4[31] |= sign
            with self.subTest(order="4", sign=sign), self.assertRaisesRegex(ValueError, "低阶点"):
                ssh_ed25519_to_age(wrap_ed_pub(bytes(order4)))

        # 4) order-8 低阶点（其余 2 个有限 y 对应的 X25519 低阶 u）
        for u in (
            325606250916557431795983626356110631294008115727848805560023387167927233504,
            39382357235489614581723060781553021112529911719440698176882885853963445705823,
        ):
            y = ((u - 1) * pow((u + 1) % p, p - 2, p)) % p
            with self.subTest(order="8", u=u), self.assertRaisesRegex(ValueError, "低阶点"):
                ssh_ed25519_to_age(wrap_ed_pub(y.to_bytes(32, "little")))

    @unittest.skipUnless(
        all(shutil.which(c) for c in ("ssh-keygen", "age", "age-keygen")),
        "需要 ssh-keygen / age / age-keygen",
    )
    def test_pure_python_ssh_ed25519_to_age_roundtrip_with_real_age(self):
        ssh_ed25519_to_age, bech32_encode = load_embedded_converter()
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            for i in range(4):
                key_path = t / f"host_key_{i}"
                subprocess.run(
                    ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key_path)],
                    check=True,
                )
                pub_line = Path(f"{key_path}.pub").read_text(encoding="utf-8")
                age_pub = ssh_ed25519_to_age(pub_line)
                self.assertTrue(age_pub.startswith("age1") and len(age_pub) == 62, age_pub)

                # 与真实 age-keygen -y 推导结果完全一致
                age_sec = derive_age_secret_from_openssh_ed25519(
                    key_path.read_text(encoding="utf-8"), bech32_encode
                )
                sec_file = t / f"host_key_{i}.age"
                sec_file.write_text(age_sec + "\n", encoding="utf-8")
                sec_file.chmod(0o600)
                derived_pub = subprocess.run(
                    ["age-keygen", "-y", str(sec_file)],
                    capture_output=True, text=True, check=True,
                ).stdout.strip()
                self.assertEqual(age_pub, derived_pub)

                # 真实 age 加密并用对应私钥解密闭环
                plaintext = f"baxian-roundtrip-secret-{i}\n".encode("utf-8")
                cipher = subprocess.run(
                    ["age", "-r", age_pub], input=plaintext, capture_output=True, check=True
                ).stdout
                decrypted = subprocess.run(
                    ["age", "-d", "-i", str(sec_file)], input=cipher, capture_output=True, check=True
                ).stdout
                self.assertEqual(decrypted, plaintext)

        # 非法输入应明确拒绝
        for bad in (
            "ssh-rsa AAAAB3NzaC1yc2E=",
            "ssh-ed25519 not-valid-base64!!!",
            "ssh-ed25519 " + base64.b64encode(b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x04abcd").decode(),
            "ssh-ed25519 " + base64.b64encode(b"\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20" + b"\x01" + b"\x00" * 31).decode(),
        ):
            with self.subTest(bad=bad), self.assertRaises(Exception):
                ssh_ed25519_to_age(bad)

    @unittest.skipUnless(
        all(shutil.which(c) for c in ("ssh-keygen", "sops", "age-keygen", "jq", "openssl")),
        "需要 ssh-keygen / sops / age-keygen / jq / openssl",
    )
    def test_add_host_empty_fleet_then_rekey_with_mock_ssh(self):
        _, bech32_encode = load_embedded_converter()
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            home = t / "home"
            home.mkdir()
            (home / ".ssh").mkdir(mode=0o700)
            repo = t / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "modules").mkdir()
            (repo / "hosts-sm").mkdir()
            (repo / "secrets").mkdir()

            shutil.copy2(ROOT / ".sops.yaml.example", repo / ".sops.yaml.example")
            (repo / "fleet.yaml").write_text(TEMPLATE_FLEET, encoding="utf-8")
            (repo / "fleet.json").write_text(
                fleet_yaml.render_json(fleet_yaml.load(repo / "fleet.yaml", force_subset=True)),
                encoding="utf-8",
            )
            (repo / "modules/users.nix").write_text(TEMPLATE_USERS, encoding="utf-8")
            for name in ("init.sh", "add-host.sh", "fleet_yaml.py", "keygen.sh"):
                shutil.copy2(ROOT / "scripts" / name, repo / "scripts" / name)
            # mock deploy.sh（仅响应 --prepare-nix-only）
            mock_deploy = repo / "scripts/deploy.sh"
            mock_deploy.write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
            mock_deploy.chmod(0o755)

            # 生成两代真实的 SSH Ed25519 host key（模拟首次接入 + 重装后 --rekey）
            hk1 = t / "hk1"
            hk2 = t / "hk2"
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(hk1)], check=True)
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(hk2)], check=True)
            active_hk = t / "active_hk.pub"
            active_hk.write_text(Path(f"{hk1}.pub").read_text(encoding="utf-8"), encoding="utf-8")

            # 初始化 git 仓库与 init.sh
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
            age_key = home / ".config/sops/age/keys.txt"
            base_env = dict(os.environ, HOME=str(home), SOPS_AGE_KEY_FILE=str(age_key))
            r_init = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--domain", "demo.invalid",
                    "--email", "ops@demo.invalid",
                    "--user", "alice",
                    "--age-key", str(age_key),
                    "--non-interactive",
                ],
                cwd=repo, env=base_env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_init.returncode, 0, r_init.stderr)

            # 构造 mock bin（故意不提供 ssh-to-age，强迫走内置纯 Python 零依赖路径）
            bin_dir = t / "bin"
            bin_dir.mkdir()
            (bin_dir / "ssh").write_text(
                f'''#!/bin/bash
cmd="$*"
case "$cmd" in
  *"sudo -n true"*) exit 0 ;;
  *"uname -m"*) echo x86_64 ;;
  *"ssh_host_ed25519_key.pub"*) cat "{active_hk}" ;;
  *"os-release"*"ID"*) echo 'ubuntu Ubuntu 24.04 LTS' ;;
  *"os-release"*) echo 'Ubuntu 24.04 LTS' ;;
  *"MemTotal"*) echo '0.95' ;;
  *"nproc"*) echo '1' ;;
  *"df -P -BG"*) echo '20' ;;
  *) exit 0 ;;
esac
''',
                encoding="utf-8",
            )
            (bin_dir / "curl").write_text(
                '#!/bin/bash\n'
                'echo \'{"username":"u1","password":"p1-secret","subdomain":"sub123","fulldomain":"sub123.auth.acme-dns.io"}\'\n',
                encoding="utf-8",
            )
            (bin_dir / "dig").write_text(
                '#!/bin/bash\necho "sub123.auth.acme-dns.io."\n',
                encoding="utf-8",
            )
            (bin_dir / "sing-box").write_text(
                '#!/bin/bash\n'
                'echo "PrivateKey: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"\n'
                'echo "PublicKey: BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"\n',
                encoding="utf-8",
            )
            for tool in ("ssh", "curl", "dig", "sing-box"):
                (bin_dir / tool).chmod(0o755)

            # 过滤掉任何可能装有 ssh-to-age 的目录（若本机有），但保留 sops / jq / python3 / git / openssl
            # 用一个不会命中 ssh-to-age 的 PATH 包装：若存在 ssh-to-age，本测试目录不放它
            env = dict(base_env, PATH=f"{bin_dir}:" + os.environ["PATH"])

            # 1) 空 hosts: [] -> 接入第 1 台（tag 含 #、"、${、\ 特殊字符）
            special_tag = 'SG #1 "vip" ${x} \\ node'
            r1 = subprocess.run(
                [
                    BASH, str(repo / "scripts/add-host.sh"), "node1",
                    "--ssh", "ubuntu@203.0.113.10",
                    "--key", "~/.ssh/id_ed25519",
                    "--tag", special_tag,
                ],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertNotIn("p1-secret", r1.stdout + r1.stderr)
            self.assertNotIn("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", r1.stdout + r1.stderr)

            # 验证 .sops.yaml、secrets/hosts/node1.sops.yaml、hosts-sm/node1.nix、fleet.yaml/fleet.json
            sops_yaml = (repo / ".sops.yaml").read_text(encoding="utf-8")
            self.assertIn("&node1", sops_yaml)
            self.assertIn("secrets/hosts/node1\\.sops\\.ya?ml$", sops_yaml)
            host_sec = repo / "secrets/hosts/node1.sops.yaml"
            self.assertTrue(host_sec.exists())
            self.assertEqual(host_sec.read_text(encoding="utf-8").count("recipient: age1"), 2)

            # 验证 node1 的 SSH host key 派生出的 age 私钥能直接解开 secrets/hosts/node1.sops.yaml！
            hk1_age = t / "hk1.age"
            hk1_age.write_text(
                derive_age_secret_from_openssh_ed25519(hk1.read_text(encoding="utf-8"), bech32_encode) + "\n",
                encoding="utf-8",
            )
            hk1_age.chmod(0o600)
            dec_by_host = subprocess.run(
                ["sops", "-d", "--output-type", "json", str(host_sec)],
                env=dict(base_env, SOPS_AGE_KEY_FILE=str(hk1_age)),
                capture_output=True, text=True, check=True,
            )
            hdata = json.loads(dec_by_host.stdout)
            self.assertEqual(hdata["acmedns_password"], "p1-secret")
            self.assertEqual(hdata["reality_private_key"], "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")

            # 验证 hosts-sm/node1.nix 的 tag 转义被 client-config.py 准确还原
            cc = load_client_config()
            attrs = cc.nix_attrs(repo / "hosts-sm/node1.nix")
            self.assertEqual(attrs["tag"], special_tag)

            # 验证 fleet.yaml 与 fleet.json 同步且写入了 host_key
            fdata = fleet_yaml.load(repo / "fleet.yaml", force_subset=True)
            self.assertEqual([h["name"] for h in fdata["hosts"]], ["node1"])
            self.assertEqual(fdata["hosts"][0]["host_key"], " ".join(Path(f"{hk1}.pub").read_text().split()[:2]))
            self.assertEqual(
                (repo / "fleet.json").read_text(encoding="utf-8"),
                fleet_yaml.render_json(fdata),
            )

            # 2) 更换目标机 SSH host key：不传 --rekey 应拒绝
            active_hk.write_text(Path(f"{hk2}.pub").read_text(encoding="utf-8"), encoding="utf-8")
            r_fail = subprocess.run(
                [BASH, str(repo / "scripts/add-host.sh"), "node1"],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertNotEqual(r_fail.returncode, 0)
            self.assertIn("--rekey", r_fail.stderr)

            # 3) 传 --rekey 应更新公钥、重加密收件人并更新 fleet.yaml host_key
            r_rekey = subprocess.run(
                [BASH, str(repo / "scripts/add-host.sh"), "node1", "--rekey"],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_rekey.returncode, 0, r_rekey.stderr)
            hk2_age = t / "hk2.age"
            hk2_age.write_text(
                derive_age_secret_from_openssh_ed25519(hk2.read_text(encoding="utf-8"), bech32_encode) + "\n",
                encoding="utf-8",
            )
            hk2_age.chmod(0o600)
            dec_by_host2 = subprocess.run(
                ["sops", "-d", "--output-type", "json", str(host_sec)],
                env=dict(base_env, SOPS_AGE_KEY_FILE=str(hk2_age)),
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(json.loads(dec_by_host2.stdout)["acmedns_password"], "p1-secret")
            fdata2 = fleet_yaml.load(repo / "fleet.yaml", force_subset=True)
            self.assertEqual(fdata2["hosts"][0]["host_key"], " ".join(Path(f"{hk2}.pub").read_text().split()[:2]))

            # 4) keygen.sh --user bob --write-sops 静默写入 secrets/secrets.sops.yaml（stdout 零明文，且幂等不覆盖）
            r_kg = subprocess.run(
                [BASH, str(repo / "scripts/keygen.sh"), "--user", "bob", "--write-sops"],
                cwd=repo, env=base_env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_kg.returncode, 0, r_kg.stderr)
            self.assertEqual(r_kg.stdout, "", f"--write-sops 不得向 stdout 打印任何内容: {r_kg.stdout!r}")
            dec_users = json.loads(
                subprocess.run(
                    ["sops", "-d", "--output-type", "json", str(repo / "secrets/secrets.sops.yaml")],
                    env=base_env, capture_output=True, text=True, check=True,
                ).stdout
            )["users"]
            self.assertIn("alice", dec_users)
            self.assertIn("bob", dec_users)
            bob_before = dict(dec_users["bob"])
            for k in ("vless_uuid", "hysteria2_password", "tuic_uuid", "tuic_password", "naive_password"):
                self.assertTrue(bob_before.get(k), f"缺少字段 {k}")
                self.assertNotIn(bob_before[k], r_kg.stderr)
            # 再次运行应保持幂等、不覆盖已有凭据
            r_kg2 = subprocess.run(
                [BASH, str(repo / "scripts/keygen.sh"), "--user", "bob", "--write-sops"],
                cwd=repo, env=base_env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_kg2.returncode, 0, r_kg2.stderr)
            self.assertEqual(r_kg2.stdout, "")
            dec_users2 = json.loads(
                subprocess.run(
                    ["sops", "-d", "--output-type", "json", str(repo / "secrets/secrets.sops.yaml")],
                    env=base_env, capture_output=True, text=True, check=True,
                ).stdout
            )["users"]
            self.assertEqual(dec_users2["bob"], bob_before)

    def test_keygen_missing_arg_errors_cleanly(self):
        p = subprocess.run(
            [BASH, str(ROOT / "scripts/keygen.sh"), "--user"],
            capture_output=True, text=True, timeout=15,
        )
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("--user", p.stderr)

    @unittest.skipUnless(
        all(shutil.which(c) for c in ("ssh-keygen", "sops", "age-keygen", "jq", "openssl")),
        "需要 ssh-keygen / sops / age-keygen / jq / openssl",
    )
    def test_add_host_ip_only_ipv4_ipv6_rekey_and_upgrade_to_domain(self):
        _, bech32_encode = load_embedded_converter()
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            home = t / "home"
            home.mkdir()
            (home / ".ssh").mkdir(mode=0o700)
            repo = t / "repo"
            (repo / "scripts").mkdir(parents=True)
            (repo / "modules").mkdir()
            (repo / "hosts-sm").mkdir()
            (repo / "secrets").mkdir()

            shutil.copy2(ROOT / ".sops.yaml.example", repo / ".sops.yaml.example")
            (repo / "fleet.yaml").write_text(TEMPLATE_FLEET, encoding="utf-8")
            (repo / "fleet.json").write_text(
                fleet_yaml.render_json(fleet_yaml.load(repo / "fleet.yaml", force_subset=True)),
                encoding="utf-8",
            )
            (repo / "modules/users.nix").write_text(TEMPLATE_USERS, encoding="utf-8")
            for name in ("init.sh", "add-host.sh", "fleet_yaml.py", "keygen.sh"):
                shutil.copy2(ROOT / "scripts" / name, repo / "scripts" / name)
            mock_deploy = repo / "scripts/deploy.sh"
            mock_deploy.write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
            mock_deploy.chmod(0o755)

            hk1 = t / "hk1"
            hk2 = t / "hk2"
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(hk1)], check=True)
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(hk2)], check=True)
            active_hk = t / "active_hk.pub"
            active_hk.write_text(Path(f"{hk1}.pub").read_text(encoding="utf-8"), encoding="utf-8")

            subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
            age_key = home / ".config/sops/age/keys.txt"
            base_env = dict(os.environ, HOME=str(home), SOPS_AGE_KEY_FILE=str(age_key))

            # 1) 无域名初始化
            r_init = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--no-domain", "--user", "alice",
                    "--age-key", str(age_key), "--non-interactive",
                ],
                cwd=repo, env=base_env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_init.returncode, 0, r_init.stderr)

            # 2) mock bin：curl 与 dig 故意失败，验证纯 IP 模式绝不调用 acme-dns 或 dig
            bin_dir = t / "bin"
            bin_dir.mkdir()
            (bin_dir / "ssh").write_text(
                f'''#!/bin/bash
cmd="$*"
case "$cmd" in
  *"sudo -n true"*) exit 0 ;;
  *"uname -m"*) echo x86_64 ;;
  *"ssh_host_ed25519_key.pub"*) cat "{active_hk}" ;;
  *"os-release"*"ID"*) echo 'ubuntu Ubuntu 24.04 LTS' ;;
  *"os-release"*) echo 'Ubuntu 24.04 LTS' ;;
  *"MemTotal"*) echo '1.95' ;;
  *"nproc"*) echo '2' ;;
  *"df -P -BG"*) echo '30' ;;
  *) exit 0 ;;
esac
''',
                encoding="utf-8",
            )
            (bin_dir / "curl").write_text("#!/bin/bash\necho 'curl must not run in ip-only mode' >&2\nexit 99\n", encoding="utf-8")
            (bin_dir / "dig").write_text("#!/bin/bash\necho 'dig must not run in ip-only mode' >&2\nexit 99\n", encoding="utf-8")
            (bin_dir / "sing-box").write_text(
                '#!/bin/bash\n'
                'echo "PrivateKey: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"\n'
                'echo "PublicKey: BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"\n',
                encoding="utf-8",
            )
            for tool in ("ssh", "curl", "dig", "sing-box"):
                (bin_dir / tool).chmod(0o755)
            env = dict(base_env, PATH=f"{bin_dir}:" + os.environ["PATH"])

            # 非公网 IP 应拒绝（含 0.0.0.0/8 与 240.0.0.0/4）
            for bad_ip in ("0.1.2.3", "10.0.0.5", "100.64.0.1", "198.18.0.1", "127.0.0.1", "240.0.0.1"):
                with self.subTest(bad_ip=bad_ip):
                    rb = subprocess.run(
                        [
                            BASH, str(repo / "scripts/add-host.sh"), "badnode",
                            "--ssh", f"ubuntu@{bad_ip}", "--ip", bad_ip, "--key", "~/.ssh/id_ed25519", "--ip-only",
                        ],
                        cwd=repo, env=env, capture_output=True, text=True, timeout=30,
                    )
                    self.assertNotEqual(rb.returncode, 0)
                    self.assertIn("公网 IP", rb.stderr)

            # 3) 接入 IPv4 纯 IP 节点（未传 --ip-only 也应从空 base_domain 自动推断）
            r1 = subprocess.run(
                [
                    BASH, str(repo / "scripts/add-host.sh"), "node1",
                    "--ssh", "ubuntu@203.0.113.10", "--key", "~/.ssh/id_ed25519", "--tag", "SG Direct",
                ],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertIn("hysteria2 = false;", (repo / "hosts-sm/node1.nix").read_text(encoding="utf-8"))
            host_sec = repo / "secrets/hosts/node1.sops.yaml"
            dec1 = json.loads(
                subprocess.run(
                    ["sops", "-d", "--output-type", "json", str(host_sec)],
                    env=base_env, capture_output=True, text=True, check=True,
                ).stdout
            )
            self.assertEqual(dec1["reality_private_key"], "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
            self.assertNotIn("acmedns_password", dec1)
            self.assertNotIn("hysteria2_obfs", dec1)
            fd1 = fleet_yaml.load(repo / "fleet.yaml", force_subset=True)
            self.assertEqual(fd1["hosts"][0]["domain"], "")
            self.assertEqual(fd1["hosts"][0]["ip"], "203.0.113.10")
            self.assertEqual(fd1["hosts"][0]["protocols"], ["REALITY"])

            # 4) 接入 IPv6 纯 IP 节点（方括号 --ssh）
            r_v6 = subprocess.run(
                [
                    BASH, str(repo / "scripts/add-host.sh"), "node6",
                    "--ssh", "ubuntu@[2001:db8::1]", "--key", "~/.ssh/id_ed25519", "--tag", "JP v6", "--ip-only",
                ],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_v6.returncode, 0, r_v6.stderr)
            fd_v6 = fleet_yaml.load(repo / "fleet.yaml", force_subset=True)
            node6 = [h for h in fd_v6["hosts"] if h["name"] == "node6"][0]
            self.assertEqual(node6["domain"], "")
            self.assertEqual(node6["ip"], "2001:db8::1")
            self.assertEqual(node6["protocols"], ["REALITY"])

            # 5) 纯 IP 节点 --rekey --ip 应保持纯 IP、不调 curl/dig，并更新 fleet.yaml/fleet.json 中的新公网 IP
            active_hk.write_text(Path(f"{hk2}.pub").read_text(encoding="utf-8"), encoding="utf-8")
            r_rk = subprocess.run(
                [BASH, str(repo / "scripts/add-host.sh"), "node1", "--rekey", "--ip", "203.0.113.99"],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_rk.returncode, 0, r_rk.stderr)
            fd_rk = fleet_yaml.load(repo / "fleet.yaml", force_subset=True)
            self.assertEqual(fd_rk["hosts"][0]["ip"], "203.0.113.99")
            self.assertEqual(json.loads((repo / "fleet.json").read_text(encoding="utf-8"))["hosts"]["node1"]["ip"], "203.0.113.99")

            # 6) 无痛升级到域名双协议：先 init.sh --domain，再 add-host.sh node1 --enable-domain
            r_init2 = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--domain", "demo.invalid", "--email", "ops@demo.invalid", "--user", "alice",
                    "--age-key", str(age_key), "--non-interactive",
                ],
                cwd=repo, env=base_env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_init2.returncode, 0, r_init2.stderr)
            (bin_dir / "curl").write_text(
                '#!/bin/bash\n'
                'echo \'{"username":"u2","password":"p2-secret","subdomain":"sub456","fulldomain":"sub456.auth.acme-dns.io"}\'\n',
                encoding="utf-8",
            )
            (bin_dir / "dig").write_text('#!/bin/bash\necho "sub456.auth.acme-dns.io."\n', encoding="utf-8")
            (bin_dir / "curl").chmod(0o755)
            (bin_dir / "dig").chmod(0o755)

            # 模拟手写省略 domain: 行且带行尾注释的 hysteria2 = false; 后仍可干净升级
            n1_nix = repo / "hosts-sm/node1.nix"
            n1_nix.write_text(
                n1_nix.read_text(encoding="utf-8").replace("hysteria2 = false;", "hysteria2 = false; # ip-only"),
                encoding="utf-8",
            )
            fy_path = repo / "fleet.yaml"
            fy_path.write_text(
                fy_path.read_text(encoding="utf-8").replace('    domain: ""\n', "", 1),
                encoding="utf-8",
            )
            subprocess.run([sys.executable, str(repo / "scripts/fleet_yaml.py"), "--write-json"], cwd=repo, check=True)

            r_up = subprocess.run(
                [BASH, str(repo / "scripts/add-host.sh"), "node1", "--enable-domain"],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_up.returncode, 0, r_up.stderr)
            self.assertNotIn("p2-secret", r_up.stdout + r_up.stderr)
            self.assertNotIn("hysteria2 = false;", (repo / "hosts-sm/node1.nix").read_text(encoding="utf-8"))
            dec_up = json.loads(
                subprocess.run(
                    ["sops", "-d", "--output-type", "json", str(host_sec)],
                    env=base_env, capture_output=True, text=True, check=True,
                ).stdout
            )
            self.assertEqual(dec_up["reality_private_key"], "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
            self.assertEqual(dec_up["acmedns_password"], "p2-secret")
            self.assertTrue(dec_up.get("hysteria2_obfs"), "升级必须补齐 hysteria2_obfs")
            fd_up = fleet_yaml.load(repo / "fleet.yaml", force_subset=True)
            n1 = [h for h in fd_up["hosts"] if h["name"] == "node1"][0]
            self.assertEqual(n1["domain"], "node1.demo.invalid")
            self.assertEqual(n1["ip"], "203.0.113.99")
            self.assertEqual(n1["protocols"], ["REALITY", "Hysteria2"])
            # 7) 自定义域名节点 --rekey 时必须保留自定义 domain 与原有 protocols，不得覆盖成 <host>.<base_domain>
            fy_txt = (repo / "fleet.yaml").read_text(encoding="utf-8").replace(
                "    domain: node1.demo.invalid\n", "    domain: custom-sg.demo.invalid\n", 1
            ).replace("    protocols: [REALITY, Hysteria2]\n", "    protocols: [REALITY]\n", 1)
            (repo / "fleet.yaml").write_text(fy_txt, encoding="utf-8")
            subprocess.run([sys.executable, str(repo / "scripts/fleet_yaml.py"), "--write-json"], cwd=repo, check=True)
            r_keep = subprocess.run(
                [BASH, str(repo / "scripts/add-host.sh"), "node1", "--rekey"],
                cwd=repo, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_keep.returncode, 0, r_keep.stderr)
            n1_after = [h for h in fleet_yaml.load(repo / "fleet.yaml", force_subset=True)["hosts"] if h["name"] == "node1"][0]
            self.assertEqual(n1_after["domain"], "custom-sg.demo.invalid")
            self.assertEqual(n1_after["protocols"], ["REALITY"])
            # 确认 hk2 的 age 私钥依然能解开升级后的 secrets/hosts/node1.sops.yaml
            hk2_age = t / "hk2.age"
            hk2_age.write_text(
                derive_age_secret_from_openssh_ed25519(hk2.read_text(encoding="utf-8"), bech32_encode) + "\n",
                encoding="utf-8",
            )
            hk2_age.chmod(0o600)
            dec_host_up = json.loads(
                subprocess.run(
                    ["sops", "-d", "--output-type", "json", str(host_sec)],
                    env=dict(base_env, SOPS_AGE_KEY_FILE=str(hk2_age)),
                    capture_output=True, text=True, check=True,
                ).stdout
            )
            self.assertEqual(dec_host_up["hysteria2_obfs"], dec_up["hysteria2_obfs"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
