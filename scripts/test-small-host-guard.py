#!/usr/bin/env python3
"""回归：deploy.sh 小内存构建保护、fleet.json 同步检查与 git 跟踪检查（离线）。"""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
DEPLOY = Path(os.environ.get("DEPLOY_SH", REPO / "scripts/deploy.sh"))
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"

FLEET_FIXTURE = """updated: 2026-05-01
site:
  base_domain: demo.invalid
  default_user: owner
  acme_email: ops@demo.invalid
hosts:
  - name: micro1
    domain: micro1.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 0.67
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
  - name: big-x86
    domain: big-x86.demo.invalid
    shape:
      arch: x86_64
      ram_gb: 4
    stack: system-manager
    status: live
    ssh: big-x86
  - name: big-arm
    domain: big-arm.demo.invalid
    shape:
      arch: aarch64
      ram_gb: 12
    stack: system-manager
    status: live
    ssh: big-arm
"""


def make_temp_repo(tmp: Path, sync_json=True, git_track=True):
    repo = tmp / "repo"
    (repo / "scripts").mkdir(parents=True)
    (repo / "hosts-sm").mkdir()
    (repo / "secrets/hosts").mkdir(parents=True)
    shutil.copy2(DEPLOY, repo / "scripts/deploy.sh")
    shutil.copy2(REPO / "scripts/fleet_yaml.py", repo / "scripts/fleet_yaml.py")
    (repo / "fleet.yaml").write_text(FLEET_FIXTURE, encoding="utf-8")
    if sync_json:
        subprocess.run([sys.executable, str(repo / "scripts/fleet_yaml.py"), "--write-json"], cwd=repo, check=True)
    else:
        (repo / "fleet.json").write_text('{"hosts":{}}\n', encoding="utf-8")
    (repo / ".sops.yaml").write_text("keys: []\n", encoding="utf-8")
    (repo / "secrets/secrets.sops.yaml").write_text("users:\n  owner: ENC[AES256_GCM,data:x]\n", encoding="utf-8")
    for h in ("micro1", "vps1g", "big-x86", "big-arm"):
        (repo / "hosts-sm" / f"{h}.nix").write_text("{ ... }: {}\n", encoding="utf-8")
        (repo / "secrets/hosts" / f"{h}.sops.yaml").write_text(
            "reality_private_key: ENC[AES256_GCM,data:x]\nsops:\n  age:\n    - recipient: age1a\n    - recipient: age1b\n",
            encoding="utf-8",
        )
    subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
    if git_track:
        subprocess.run(["git", "add", "."], cwd=repo, check=True)
    return repo


def run(*args, env=None, sync_json=True, git_track=True):
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        repo = make_temp_repo(t, sync_json=sync_json, git_track=git_track)
        b = t / "bin"; b.mkdir()
        calls = t / "calls"
        for name in ("ssh", "rsync", "scp"):
            (b / name).write_text(f'#!/bin/sh\necho {name} >> "{calls}"\nexit 1\n')
            (b / name).chmod(0o755)
        e = dict(os.environ, PATH=f"{b}:" + os.environ["PATH"], DEPLOY_POLL_SECS="1")
        e.update(env or {})
        p = subprocess.run([BASH, str(repo / "scripts/deploy.sh"), *args], cwd=repo, env=e,
                           capture_output=True, text=True, timeout=60)
        return p.returncode, p.stderr, calls.read_text().split() if calls.exists() else []


class SmallHostGuard(unittest.TestCase):
    def assertBlocked(self, *args, env=None):
        rc, err, calls = run(*args, env=env)
        self.assertNotEqual(rc, 0)
        self.assertIn("--builder big-x86", err)
        self.assertEqual(calls, [], "被拦时不应该连任何机器")

    def assertNotBlocked(self, *args, env=None):
        rc, err, calls = run(*args, env=env)
        self.assertNotIn("不在它上面构建", err)
        self.assertIn("ssh", calls, f"放行时应该走到 ssh，stderr={err}")

    def test_small_hosts_blocked_for_build_modes(self):
        for args in ((), ("--build",)):
            with self.subTest(args=args):
                self.assertBlocked("micro1", *args)

    def test_explicit_builder_passes(self):
        self.assertNotBlocked("micro1", "--build", "--builder", "big-x86")

    def test_small_builder_blocked(self):
        self.assertBlocked("big-arm", "--build", "--builder", "micro1")
        self.assertBlocked("micro1", "--builder", "micro1")

    def test_activate_passes(self):
        self.assertNotBlocked("micro1", "--activate", "/nix/store/aaaa-system-manager", "--builder", "big-x86")
        self.assertNotBlocked("micro1", "--activate", "/nix/store/aaaa-system-manager")

    def test_override_env_passes(self):
        self.assertNotBlocked("micro1", "--build", env={"ALLOW_SMALL_BUILD": "1"})

    def test_non_build_modes_pass(self):
        for args in (("--prepare-nix-only",), ("--prepare",)):
            with self.subTest(args=args):
                self.assertNotBlocked("micro1", *args)

    def test_big_hosts_pass(self):
        for host in ("vps1g", "big-x86", "big-arm"):
            with self.subTest(host=host):
                self.assertNotBlocked(host, "--build")

    def test_help_flag_as_first_arg(self):
        for flag in ("-h", "--help"):
            p = subprocess.run([BASH, str(DEPLOY), flag], capture_output=True, text=True, timeout=15)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("deploy.sh", p.stdout)

    def test_unsynced_fleet_json_blocked_before_ssh(self):
        rc, err, calls = run("big-x86", "--build", sync_json=False)
        self.assertNotEqual(rc, 0)
        self.assertIn("fleet.json 和 fleet.yaml 不一致", err)
        self.assertEqual(calls, [])

    def test_untracked_files_blocked_before_ssh(self):
        rc, err, calls = run("big-x86", "--build", git_track=False)
        self.assertNotEqual(rc, 0)
        self.assertIn("还没有被 git 跟踪", err)
        self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
