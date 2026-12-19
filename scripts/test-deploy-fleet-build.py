#!/usr/bin/env python3
"""回归：deploy-fleet.sh 的 build_on —— 构建机不是求值机时不在构建机求值，PSI/内存吃紧停掉构建。

使用 /bin/bash（macOS 上即 bash 3.2）运行，不连任何机器。
"""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SRC = Path(os.environ.get("DEPLOY_FLEET", REPO / "scripts/deploy-fleet.sh"))
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"


def build_on_source():
    s = SRC.read_text(encoding="utf-8")
    start = s.index("min_avail_mb=")
    end = s.index("\n}\n", s.index("build_on() {")) + 3
    return s[start:end]


FAKE_SSH = r'''#!/bin/bash
args=(); while [ $# -gt 0 ]; do case "$1" in -n) shift ;; -o) shift 2 ;; *) args+=("$1"); shift ;; esac; done
host="${args[0]}"; cmd="${args[*]:1}"
echo "$host :: $cmd" >> "$T/calls"
case "$cmd" in
  *drvPath*)
    if [ -n "${BAD_DRV:-}" ]; then
      printf '%s\n' "$BAD_DRV"
    else
      for h in $HOSTS; do echo "/nix/store/aaaa-system-manager-$h.drv"; done
    fi ;;
  *"nix-store --export"*) echo "EXPORT-BYTES" ;;
  *"nix-store --import"*) cat > "$T/imported" ;;
  *systemd-run*) printf '%s' "$cmd" > "$T/job" ;;
  *"baxian-build-fleet.rc"*)
     n=$(cat "$T/poll" 2>/dev/null || echo 0); echo $((n + 1)) > "$T/poll"
     line=$(sed -n "$((n + 1))p" "$T/script")
     case "$line" in SSHFAIL) exit 255 ;; EMPTY) echo "" ;; "") echo 0 ;; *) echo "$line" ;; esac ;;
  *"systemctl stop baxian-build-fleet"*) echo stopped >> "$T/events" ;;
  *"cat ~/baxian-build-fleet.json"*) printf '['; i=0; for h in $HOSTS; do [ $i = 0 ] || printf ','; printf '{"outputs":{"out":"/nix/store/out-%s"}}' "$h"; i=1; done; echo ']' ;;
  *"cat ~/baxian-build-fleet.out"*) for h in $HOSTS; do echo "/nix/store/out-$h"; done ;;
  *"tail -20"*) echo "build log tail" ;;
esac
exit 0
'''


def run(builder, hosts, poll_script, planner="arm-big", extra_env=None):
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "bin").mkdir()
        (t / "scripts").mkdir()
        (t / "bin/ssh").write_text(FAKE_SSH)
        (t / "bin/ssh").chmod(0o755)
        (t / "scripts/deploy.sh").write_text("#!/bin/bash\nexit 0\n")
        (t / "scripts/deploy.sh").chmod(0o755)
        (t / "bin/rsync").write_text('#!/bin/bash\necho "rsync $*" >> "$T/calls"\n')
        (t / "bin/rsync").chmod(0o755)
        (t / "script").write_text("\n".join(poll_script) + "\n")
        body = f"""set -euo pipefail
REPO={t}
planner={planner}
ssh_opts=(-o BatchMode=yes)
nixenv=". /nix/profile"
log() {{ echo "LOG $*" >&2; }}
sleep() {{ :; }}
{build_on_source()}
build_on {builder} {' '.join(hosts)}
"""
        env = dict(os.environ, PATH=f"{t}/bin:" + os.environ["PATH"], T=str(t), HOSTS=" ".join(hosts))
        if extra_env:
            env.update(extra_env)
        r = subprocess.run([BASH, "-c", body], env=env, capture_output=True, text=True, timeout=60)
        read = lambda n: (t / n).read_text() if (t / n).exists() else ""
        return r.returncode, r.stdout, r.stderr, read("calls"), read("job"), read("imported"), read("events")


class BuildOn(unittest.TestCase):
    def test_builder_is_planner_builds_in_place(self):
        rc, out, err, calls, job, _, _ = run("arm-big", ["arm1", "arm-big"], ["run 0 9000", "0"])
        self.assertEqual(rc, 0, err)
        self.assertIn("nix build --no-link --json .#systemConfigs.arm1 .#systemConfigs.arm-big", job)
        self.assertNotIn("drvPath", calls)
        self.assertEqual(out.split("\n")[:2], ["arm1 /nix/store/out-arm1", "arm-big /nix/store/out-arm-big"])

    def test_other_builder_does_not_evaluate(self):
        rc, out, err, calls, job, imported, _ = run("x86-builder", ["micro1", "micro2"], ["run 0 600", "run 1 500", "0"])
        self.assertEqual(rc, 0, err)
        eval_calls = [c for c in calls.splitlines() if "drvPath" in c]
        self.assertEqual(len(eval_calls), 1)
        self.assertTrue(eval_calls[0].startswith("arm-big :: "), eval_calls)
        self.assertIn("arm-big :: ", next(c for c in calls.splitlines() if "nix-store --export" in c))
        self.assertIn("x86-builder :: ", next(c for c in calls.splitlines() if "nix-store --import" in c))
        self.assertEqual(imported.strip(), "EXPORT-BYTES")
        self.assertIn("nix-store --realise /nix/store/aaaa-system-manager-micro1.drv /nix/store/aaaa-system-manager-micro2.drv", job)
        self.assertNotIn("nix build", job)
        self.assertNotIn("nix eval", job)
        self.assertEqual(out.split("\n")[:2], ["micro1 /nix/store/out-micro1", "micro2 /nix/store/out-micro2"])

    def test_memory_pressure_stops_build(self):
        rc, _, err, _, _, _, events = run("x86-builder", ["micro1"], ["run 30 300", "run 55 300", "run 60 250", "run 80 200", "0"])
        self.assertNotEqual(rc, 0)
        self.assertIn("stopped", events)
        self.assertIn("内存吃紧连续 3 次", err)

    def test_no_psi_falls_back_to_mem_available(self):
        rc, _, _, _, _, _, events = run("x86-builder", ["micro1"], ["run - 90", "run - 80", "run - 70", "0"])
        self.assertNotEqual(rc, 0)
        self.assertIn("stopped", events)

    def test_dip_then_recover_does_not_stop(self):
        rc, _, err, _, _, _, events = run("x86-builder", ["micro1"], ["run 60 300", "run 60 300", "run 0 600", "run 60 300", "0"])
        self.assertEqual(rc, 0, err)
        self.assertNotIn("stopped", events)

    def test_empty_rc_is_not_failure(self):
        rc, _, err, *_ = run("x86-builder", ["micro1"], ["run 0 600", "EMPTY", "0"])
        self.assertEqual(rc, 0, err)

    def test_unreachable_builder_warns(self):
        rc, _, err, *_ = run("x86-builder", ["micro1"], ["SSHFAIL"] * 6 + ["0"])
        self.assertEqual(rc, 0, err)
        self.assertIn("可能被构建拖到卡死", err)

    def test_hosts_map_to_their_outputs(self):
        rc, out, err, *_ = run("x86-builder", ["micro1", "micro2", "node3"], ["run 0 600"] * 5 + ["0"])
        self.assertEqual(rc, 0, err)
        self.assertEqual(out.split("\n")[:3], ["micro1 /nix/store/out-micro1", "micro2 /nix/store/out-micro2", "node3 /nix/store/out-node3"])

    def test_progress_is_logged(self):
        rc, _, err, *_ = run("x86-builder", ["micro1"], ["run 0 600"] * 8 + ["0"])
        self.assertEqual(rc, 0, err)
        self.assertIn("构建中", err)
        self.assertIn("内存压力", err)

    def test_build_failure_reports(self):
        rc, _, err, _, _, _, events = run("x86-builder", ["micro1"], ["run 0 600", "1"])
        self.assertNotEqual(rc, 0)
        self.assertIn("构建失败（rc=1）", err)
        self.assertIn("stopped", events)

    def test_garbage_poll_output_stops_build(self):
        rc, _, _, _, _, _, events = run("x86-builder", ["micro1"], ["welcome banner"])
        self.assertNotEqual(rc, 0)
        self.assertIn("stopped", events)

    def test_poll_reads_psi_avg60(self):
        rc, _, err, calls, *_ = run("x86-builder", ["micro1"], ["run 0 600", "0"])
        self.assertEqual(rc, 0, err)
        self.assertIn("/proc/pressure/memory", calls)
        self.assertIn("avg60", calls)
        self.assertNotIn("avg10", calls)

    def test_rejects_malicious_drv_path_from_planner(self):
        for bad in (
            "/nix/store/aaaa'; id #.drv",
            "/nix/store/aaaa$(id).drv",
            "/nix/store/../evil.drv",
            "--option sandbox false /nix/store/a.drv",
        ):
            with self.subTest(bad=bad):
                rc, _, err, calls, job, imported, _ = run(
                    "x86-builder", ["micro1"], ["0"], extra_env={"BAD_DRV": bad}
                )
                self.assertNotEqual(rc, 0)
                self.assertIn("非法的 .drv 路径", err)
                self.assertEqual(job, "")
                self.assertEqual(imported, "")
                self.assertNotIn("x86-builder :: ", calls)


if __name__ == "__main__":
    unittest.main(verbosity=2)
