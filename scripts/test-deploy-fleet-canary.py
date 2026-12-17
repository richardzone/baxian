#!/usr/bin/env python3
"""用假命令跑 scripts/deploy-fleet.sh 里「金丝雀 + 并行激活」段，验证兼容 macOS /bin/bash 3.2。"""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = Path(os.environ.get("DEPLOY_FLEET", REPO := ROOT / "scripts/deploy-fleet.sh"))
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"

STUBS = r'''
set -euo pipefail
builder_x86=x86-builder; builder_arm=arm-builder; smoke=1; logdir="$TMP"; start=$(date +%s)
state_dir="$TMP/state"; mkdir -p "$state_dir"
set_pid() { printf '%s\n' "$2" > "$state_dir/pid.$1"; }
get_pid() { cat "$state_dir/pid.$1"; }
pick_hy2_via() { echo ""; }
log() { printf '%s\n' "$*" >> "$TMP/log"; }
deploy_one() {
  echo "$1" >> "$TMP/order"
  echo "[x] $1 sing-box 正常运行（test）" > "$TMP/$1.log"
  [ "$1" != "${FAIL:-}" ] || { echo "[x] 部署失败" >> "$TMP/$1.log"; return 1; }
}
'''


def segment():
    text = SRC.read_text(encoding="utf-8")
    return text[text.index("# BAXIAN_CANARY_START"):]


def run(hosts, fail="", canary=""):
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, "pairs").write_text("".join(f"{h} /nix/store/x-{h}\n" for h in hosts))
        Path(tmp, "plan").write_text("".join(f"{h} /nix/store/x-{h} todo\n" for h in hosts))
        hosts_decl = "hosts=(" + " ".join(hosts) + ")\n"
        script = STUBS + 'pairs_file="$TMP/pairs"; plan_file="$TMP/plan"\n' + hosts_decl + segment()
        env = dict(os.environ, TMP=tmp, FAIL=fail, CANARY=canary)
        r = subprocess.run([BASH, "-c", script], env=env, text=True, capture_output=True)
        order = Path(tmp, "order").read_text().split() if Path(tmp, "order").exists() else []
        log = Path(tmp, "log").read_text() if Path(tmp, "log").exists() else ""
        return r.returncode, order, log, r.stdout + r.stderr


class Canary(unittest.TestCase):
    def test_single_host_has_no_canary(self):
        rc, order, log, out = run(["node1"])
        self.assertEqual(rc, 0, out)
        self.assertEqual(order, ["node1"])
        self.assertNotIn("金丝雀", log)

    def test_canary_is_first_non_builder_and_goes_first(self):
        rc, order, log, out = run(["x86-builder", "arm-builder", "node3", "node4"])
        self.assertEqual(rc, 0, out)
        self.assertEqual(order[0], "node3")
        self.assertEqual(sorted(order), ["arm-builder", "node3", "node4", "x86-builder"])
        for h in ["x86-builder", "arm-builder", "node3", "node4"]:
            self.assertRegex(out, rf"✅ {h} ")

    def test_canary_failure_stops_the_rest(self):
        rc, order, log, out = run(["x86-builder", "node3", "node4"], fail="node3")
        self.assertNotEqual(rc, 0)
        self.assertEqual(order, ["node3"])
        self.assertIn("其余机器都没有部署", log)
        self.assertIn("金丝雀部署失败", out)

    def test_non_canary_failure_does_not_stop_others(self):
        rc, order, _, out = run(["node3", "node4", "node5"], fail="node4")
        self.assertNotEqual(rc, 0)
        self.assertEqual(sorted(order), ["node3", "node4", "node5"])
        self.assertRegex(out, r"❌ node4 ")
        self.assertRegex(out, r"✅ node3 ")
        self.assertRegex(out, r"✅ node5 ")

    def test_canary_override(self):
        _, order, _, _ = run(["node3", "node4", "x86-builder"], canary="x86-builder")
        self.assertEqual(order[0], "x86-builder")
        _, order, log, _ = run(["node3", "node4"], canary="not-in-list")
        self.assertEqual(order[0], "node3")
        self.assertIn("不在这次要部署的机器里", log)

    def test_all_builders_uses_first(self):
        _, order, _, _ = run(["arm-builder", "x86-builder"])
        self.assertEqual(order[0], "arm-builder")

    def test_report_survives_unmatched_status_line_under_pipefail(self):
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "pairs").write_text("node1 /nix/store/x-node1\n")
            Path(tmp, "plan").write_text("node1 /nix/store/x-node1 todo\n")
            stubs = STUBS.replace(
                'echo "[x] $1 sing-box 正常运行（test）" > "$TMP/$1.log"',
                'echo "[x] $1 ok without known keyword" > "$TMP/$1.log"',
            )
            script = stubs + 'pairs_file="$TMP/pairs"; plan_file="$TMP/plan"\nhosts=(node1)\n' + segment()
            r = subprocess.run([BASH, "-c", script], env=dict(os.environ, TMP=tmp), text=True, capture_output=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertRegex(r.stdout + r.stderr, r"✅ node1 ")


if __name__ == "__main__":
    unittest.main(verbosity=2)
