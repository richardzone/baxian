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


class FleetYamlTests(unittest.TestCase):
    def test_starter_fleet_yaml_parses_and_matches_json(self):
        data = fleet_yaml.load(ROOT / "fleet.yaml", force_subset=True)
        self.assertEqual(data["site"]["base_domain"], "example.com")
        self.assertEqual(data["site"]["default_user"], "owner")
        self.assertEqual(data["hosts"], [])
        expected = fleet_yaml.render_json(data)
        self.assertEqual((ROOT / "fleet.json").read_text(encoding="utf-8"), expected)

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
            self.assertEqual(sorted(exported["hosts"].keys()), ["armbig", "micro1", "x86big"])

    def test_cli_site_and_get(self):
        r = subprocess.run(
            [sys.executable, str(ROOT / "scripts/fleet_yaml.py"), "--site", "base_domain"],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(r.stdout.strip(), "example.com")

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
            for name in ("fleet.yaml", "fleet.json", ".sops.yaml.example"):
                shutil.copy2(ROOT / name, repo / name)
            shutil.copy2(ROOT / "modules/users.nix", repo / "modules/users.nix")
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
            # 验证 fleet.json 同步且 users.nix 已替换主用户
            fj = json.loads((repo / "fleet.json").read_text(encoding="utf-8"))
            self.assertEqual(fj["site"]["base_domain"], "demo.invalid")
            self.assertEqual(fj["site"]["default_user"], "alice")
            self.assertIn("alice = {", (repo / "modules/users.nix").read_text(encoding="utf-8"))
            # 幂等重跑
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
