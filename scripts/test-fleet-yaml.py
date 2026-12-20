#!/usr/bin/env python3
"""fleet_yaml.py、init.sh 与 add-host.sh 核心逻辑的离线回归测试。"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import fleet_yaml  # noqa: E402

BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"


TEMPLATE_FLEET_FIXTURE = """updated: 2026-01-01
site:
  base_domain: example.com
  default_user: owner
  acme_email: you@example.com
  planner: ""
  builder_x86: ""
  builder_arm: ""
hosts: []
"""

TEMPLATE_USERS_FIXTURE = """{ lib, ... }:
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


class FleetYamlTests(unittest.TestCase):
    def test_repo_fleet_yaml_invariants_and_matches_json(self):
        """对仓库当前 fleet.yaml 只测结构不变量，避免用户 init.sh 改域名/用户名后单测失败。"""
        data = fleet_yaml.load(ROOT / "fleet.yaml", force_subset=True)
        site = data.get("site") or {}
        self.assertIsInstance(site.get("base_domain"), str)
        self.assertTrue(isinstance(site.get("default_user"), str) and site["default_user"].strip())
        self.assertIsInstance(data.get("hosts"), list)
        expected = fleet_yaml.render_json(data)
        self.assertEqual((ROOT / "fleet.json").read_text(encoding="utf-8"), expected)

    def test_template_default_fixture_parses(self):
        with tempfile.TemporaryDirectory() as tmp:
            fy = Path(tmp) / "fleet.yaml"
            fy.write_text(TEMPLATE_FLEET_FIXTURE, encoding="utf-8")
            data = fleet_yaml.load(fy, force_subset=True)
            self.assertEqual(data["site"]["base_domain"], "example.com")
            self.assertEqual(data["site"]["default_user"], "owner")
            self.assertEqual(data["hosts"], [])
            exported = fleet_yaml.nix_export(data)
            self.assertEqual(exported["hosts"], {})

    def test_subset_and_auto_selectors(self):
        sample = """
updated: 2026-05-01
site:
  base_domain: demo.invalid
  default_user: alice
  acme_email: alice@demo.invalid
  planner: ""
  builder_x86: ""
  builder_arm: ""
hosts:
  - name: micro1
    domain: micro1.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 0.67
    stack: system-manager
    status: live
    ssh: micro1
  - name: nominal1g
    domain: nominal1g.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 0.95
    stack: system-manager
    status: pending
    ssh: nominal1g
  - name: planned1
    domain: planned1.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 8
    stack: system-manager
    status: planned
    ssh: planned1
  - name: x86big
    domain: x86big.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 4
    stack: system-manager
    status: live
    ssh: x86big
  - name: armbig
    domain: armbig.demo.invalid
    shape:
      arch: aarch64
      ram_gb: 12
    stack: system-manager
    status: live
    ssh: armbig
"""
        with tempfile.TemporaryDirectory() as tmp:
            fy = Path(tmp) / "fleet.yaml"
            fy.write_text(sample, encoding="utf-8")
            data = fleet_yaml.load(fy, force_subset=True)
            self.assertEqual(fleet_yaml.auto_planner(data), "armbig")
            self.assertEqual(fleet_yaml.auto_builder(data, "x86_64"), "x86big")
            self.assertEqual(fleet_yaml.auto_builder(data, "aarch64"), "armbig")
            exported = fleet_yaml.nix_export(data)
            self.assertEqual(exported["site"]["default_user"], "alice")
            # planned 不应导出进 fleet.json（避免 flake.nix 因缺少 hosts-sm/<name>.nix 崩溃）
            self.assertNotIn("planned1", exported["hosts"])
            self.assertEqual(sorted(exported["hosts"].keys()), ["armbig", "micro1", "nominal1g", "x86big"])

    def test_auto_selectors_accept_nominal_1gb_and_skip_micro(self):
        """标称 1 GB 实测 ~0.95 GB 可作为 planner/builder；< 0.85 GB 微型实例仍跳过。"""
        sample = """updated: 2026-05-01
site:
  base_domain: demo.invalid
  default_user: alice
  acme_email: alice@demo.invalid
hosts:
  - name: micro1
    domain: micro1.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 0.84
    stack: system-manager
    status: live
    ssh: micro1
  - name: vps1g
    domain: vps1g.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 0.95
    stack: system-manager
    status: live
    ssh: vps1g
"""
        with tempfile.TemporaryDirectory() as tmp:
            fy = Path(tmp) / "fleet.yaml"
            fy.write_text(sample, encoding="utf-8")
            data = fleet_yaml.load(fy, force_subset=True)
            self.assertEqual(fleet_yaml.auto_planner(data), "vps1g")
            self.assertEqual(fleet_yaml.auto_builder(data, "x86_64"), "vps1g")

            only_micro = sample.split("  - name: vps1g")[0]
            fy.write_text(only_micro, encoding="utf-8")
            data_micro = fleet_yaml.load(fy, force_subset=True)
            self.assertEqual(fleet_yaml.auto_planner(data_micro), "")
            self.assertEqual(fleet_yaml.auto_builder(data_micro, "x86_64"), "")

    def test_cli_site_and_get(self):
        expected_domain = fleet_yaml.load(ROOT / "fleet.yaml", force_subset=True)["site"]["base_domain"]
        r = subprocess.run(
            [sys.executable, str(ROOT / "scripts/fleet_yaml.py"), "--site", "base_domain"],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(r.stdout.strip(), expected_domain)

    def test_ip_only_fleet_export_ipv4_and_ipv6(self):
        sample = """updated: 2026-05-01
site:
  base_domain: ""
  default_user: alice
  acme_email: ""
  planner: ""
  builder_x86: ""
  builder_arm: ""
hosts:
  - name: sg1
    domain: ""
    ip: "203.0.113.10"
    protocols: [REALITY]
    shape:
      arch: x86_64
      ram_gb: 2
    stack: system-manager
    status: live
    ssh: sg1
  - name: jp6
    domain: ""
    ip: "2001:db8::1"
    protocols: [REALITY]
    shape:
      arch: aarch64
      ram_gb: 2
    stack: system-manager
    status: pending
    ssh: jp6
"""
        with tempfile.TemporaryDirectory() as tmp:
            fy = Path(tmp) / "fleet.yaml"
            fy.write_text(sample, encoding="utf-8")
            data = fleet_yaml.load(fy, force_subset=True)
            self.assertEqual(data["site"]["base_domain"], "")
            self.assertEqual(data["site"]["acme_email"], "")
            exported = fleet_yaml.nix_export(data)
            self.assertEqual(exported["hosts"]["sg1"]["domain"], "")
            self.assertEqual(exported["hosts"]["sg1"]["ip"], "203.0.113.10")
            self.assertEqual(exported["hosts"]["jp6"]["domain"], "")
            self.assertEqual(exported["hosts"]["jp6"]["ip"], "2001:db8::1")

    def test_check_sanitized_auto_template_with_empty_base_domain(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "fleet.yaml").write_text(
                'updated: 2026-05-01\nsite:\n  base_domain: ""\n  default_user: alice\n  acme_email: ""\nhosts: []\n',
                encoding="utf-8",
            )
            (root / ".sops.yaml").write_text("keys: []\n", encoding="utf-8")
            r = subprocess.run(
                [sys.executable, str(ROOT / "scripts/check-sanitized.py"), "--root", str(root), "--auto-template"],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("常规安全模式", r.stdout)

    @unittest.skipUnless(
        all(shutil.which(c) for c in ("sops", "age-keygen", "jq", "openssl", "uuidgen")),
        "需要 sops / age-keygen / jq / openssl / uuidgen",
    )
    def test_init_sh_no_domain_and_later_upgrade_offline(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            (repo / "scripts").mkdir()
            (repo / "modules").mkdir()
            (repo / "secrets").mkdir()
            shutil.copy2(ROOT / ".sops.yaml.example", repo / ".sops.yaml.example")
            (repo / "fleet.yaml").write_text(TEMPLATE_FLEET_FIXTURE, encoding="utf-8")
            (repo / "fleet.json").write_text(
                fleet_yaml.render_json(fleet_yaml.load(repo / "fleet.yaml", force_subset=True)),
                encoding="utf-8",
            )
            (repo / "modules/users.nix").write_text(TEMPLATE_USERS_FIXTURE, encoding="utf-8")
            for name in ("init.sh", "fleet_yaml.py"):
                shutil.copy2(ROOT / "scripts" / name, repo / "scripts" / name)
            age_key = Path(tmp) / "keys.txt"

            # --no-domain 与 --domain 同时传入必须拒绝
            r_conflict = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--no-domain", "--domain", "demo.invalid", "--user", "alice",
                    "--age-key", str(age_key), "--non-interactive",
                ],
                cwd=repo, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_conflict.returncode, 0)

            # 1) 无域名初始化
            r = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--no-domain", "--user", "alice",
                    "--age-key", str(age_key), "--non-interactive",
                ],
                cwd=repo, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("AGE-SECRET-KEY-", r.stdout + r.stderr)
            fj = json.loads((repo / "fleet.json").read_text(encoding="utf-8"))
            self.assertEqual(fj["site"]["base_domain"], "")
            self.assertEqual(fj["site"]["acme_email"], "")
            self.assertEqual(fj["site"]["default_user"], "alice")
            env = dict(os.environ, SOPS_AGE_KEY_FILE=str(age_key))
            sec1 = json.loads(
                subprocess.run(
                    ["sops", "-d", "--output-type", "json", str(repo / "secrets/secrets.sops.yaml")],
                    env=env, capture_output=True, text=True, check=True,
                ).stdout
            )
            alice_uuid = sec1["users"]["alice"]["vless_uuid"]

            # 2) 后续升级加域名：保留原有 alice 凭据，更新 base_domain 与 acme_email
            r_up = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--domain", "demo.invalid", "--email", "ops@demo.invalid", "--user", "alice",
                    "--age-key", str(age_key), "--non-interactive",
                ],
                cwd=repo, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_up.returncode, 0, r_up.stderr)
            fj2 = json.loads((repo / "fleet.json").read_text(encoding="utf-8"))
            self.assertEqual(fj2["site"]["base_domain"], "demo.invalid")
            self.assertEqual(fj2["site"]["acme_email"], "ops@demo.invalid")
            sec2 = json.loads(
                subprocess.run(
                    ["sops", "-d", "--output-type", "json", str(repo / "secrets/secrets.sops.yaml")],
                    env=env, capture_output=True, text=True, check=True,
                ).stdout
            )
            self.assertEqual(sec2["users"]["alice"]["vless_uuid"], alice_uuid)

    def test_check_sanitized_auto_template_uses_parsed_base_domain(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # 注释里含 base_domain: example.com，但实际 site.base_domain 已改为真实域名
            (root / "fleet.yaml").write_text(
                "# 示例原先是 base_domain: example.com\n"
                "updated: 2026-05-01\n"
                "site:\n"
                "  base_domain: myproxy.invalid\n"
                "  default_user: alice\n"
                "  acme_email: ops@myproxy.invalid\n"
                "hosts: []\n",
                encoding="utf-8",
            )
            (root / ".sops.yaml").write_text("keys: []\n", encoding="utf-8")
            r = subprocess.run(
                [sys.executable, str(ROOT / "scripts/check-sanitized.py"), "--root", str(root), "--auto-template"],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("常规安全模式", r.stdout)

    @unittest.skipUnless(
        all(shutil.which(c) for c in ("sops", "age-keygen", "jq", "openssl", "uuidgen")),
        "需要 sops / age-keygen / jq / openssl / uuidgen",
    )
    def test_init_sh_end_to_end_offline(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            (repo / "scripts").mkdir()
            (repo / "modules").mkdir()
            (repo / "secrets").mkdir()
            shutil.copy2(ROOT / ".sops.yaml.example", repo / ".sops.yaml.example")
            (repo / "fleet.yaml").write_text(TEMPLATE_FLEET_FIXTURE, encoding="utf-8")
            (repo / "fleet.json").write_text(
                fleet_yaml.render_json(fleet_yaml.load(repo / "fleet.yaml", force_subset=True)),
                encoding="utf-8",
            )
            (repo / "modules/users.nix").write_text(TEMPLATE_USERS_FIXTURE, encoding="utf-8")
            for name in ("init.sh", "fleet_yaml.py"):
                shutil.copy2(ROOT / "scripts" / name, repo / "scripts" / name)
            age_key = Path(tmp) / "keys.txt"
            r = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--domain", "demo.invalid",
                    "--email", "ops@demo.invalid",
                    "--user", "alice",
                    "--age-key", str(age_key),
                    "--non-interactive",
                ],
                cwd=repo, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            # 私钥绝不能出现在输出中
            self.assertNotIn("AGE-SECRET-KEY-", r.stdout + r.stderr)
            self.assertTrue(age_key.exists())
            self.assertTrue((repo / ".sops.yaml").exists())
            self.assertTrue((repo / "secrets/secrets.sops.yaml").exists())
            self.assertIn("ENC[", (repo / "secrets/secrets.sops.yaml").read_text(encoding="utf-8"))
            # 验证解密后确实包含 alice 凭据
            env = dict(os.environ, SOPS_AGE_KEY_FILE=str(age_key))
            dec = subprocess.run(
                ["sops", "-d", "--output-type", "json", str(repo / "secrets/secrets.sops.yaml")],
                env=env, capture_output=True, text=True, check=True,
            )
            sec = json.loads(dec.stdout)
            self.assertIn("alice", sec["users"])
            self.assertIn("vless_uuid", sec["users"]["alice"])
            alice_uuid = sec["users"]["alice"]["vless_uuid"]
            # 验证 fleet.json 同步且 users.nix 已替换主用户
            fj = json.loads((repo / "fleet.json").read_text(encoding="utf-8"))
            self.assertEqual(fj["site"]["base_domain"], "demo.invalid")
            self.assertEqual(fj["site"]["default_user"], "alice")
            self.assertIn("alice = {", (repo / "modules/users.nix").read_text(encoding="utf-8"))
            # 幂等重跑（相同用户，凭据不变）
            r2 = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--domain", "demo.invalid",
                    "--email", "ops@demo.invalid",
                    "--user", "alice",
                    "--age-key", str(age_key),
                    "--non-interactive",
                ],
                cwd=repo, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            # 更换 --user 重跑：合并新用户 bob 凭据，同时保留 alice 凭据，且不打印明文
            r3 = subprocess.run(
                [
                    BASH, str(repo / "scripts/init.sh"),
                    "--domain", "demo.invalid",
                    "--email", "ops@demo.invalid",
                    "--user", "bob",
                    "--age-key", str(age_key),
                    "--non-interactive",
                ],
                cwd=repo, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r3.returncode, 0, r3.stderr)
            dec3 = subprocess.run(
                ["sops", "-d", "--output-type", "json", str(repo / "secrets/secrets.sops.yaml")],
                env=env, capture_output=True, text=True, check=True,
            )
            sec3 = json.loads(dec3.stdout)
            self.assertEqual(sec3["users"]["alice"]["vless_uuid"], alice_uuid)
            self.assertIn("bob", sec3["users"])
            self.assertIn("vless_uuid", sec3["users"]["bob"])
            self.assertNotIn(sec3["users"]["bob"]["hysteria2_password"], r3.stdout + r3.stderr)
            self.assertNotIn("AGE-SECRET-KEY-", r3.stdout + r3.stderr)
            self.assertIn("bob = {", (repo / "modules/users.nix").read_text(encoding="utf-8"))

    def test_audit_and_traffic_use_fleet_yaml_ssh(self):
        import importlib.util

        sample = """updated: 2026-05-01
site:
  base_domain: demo.invalid
  default_user: owner
  acme_email: ops@demo.invalid
hosts:
  - name: sg1
    domain: sg1.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 2
    stack: system-manager
    status: live
    ssh: my-sg1-alias
  - name: old1
    domain: old1.demo.invalid
    shape:
      arch: x86_64
    stack: system-manager
    status: retired
    ssh: old1-alias
"""
        with tempfile.TemporaryDirectory() as tmp:
            fy = Path(tmp) / "fleet.yaml"
            fy.write_text(sample, encoding="utf-8")
            old_default = fleet_yaml.DEFAULT_PATH
            fleet_yaml.DEFAULT_PATH = fy
            try:
                for mod_name, script in (("audit_log", "audit-log.py"), ("traffic_report", "traffic-report.py")):
                    spec = importlib.util.spec_from_file_location(mod_name, ROOT / "scripts" / script)
                    mod = importlib.util.module_from_spec(spec)
                    spec.loader.exec_module(mod)
                    self.assertEqual(mod.load_host_targets(), [("sg1", "my-sg1-alias")])
                    self.assertEqual(mod.load_host_targets(["sg1"]), [("sg1", "my-sg1-alias")])
                    self.assertEqual(mod.load_host_targets(["custom-ssh"]), [("custom-ssh", "custom-ssh")])
            finally:
                fleet_yaml.DEFAULT_PATH = old_default


if __name__ == "__main__":
    unittest.main(verbosity=2)
