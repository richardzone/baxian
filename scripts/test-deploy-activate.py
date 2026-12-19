#!/usr/bin/env python3
"""用假命令跑 scripts/deploy.sh 里的 activate()，不连任何机器。

验证激活、渲染检查、健康检查、GC root 与 activated/deployed 状态记录，
并在 macOS /bin/bash（3.2）下通过。
"""
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEPLOY = Path(os.environ.get("DEPLOY_SH", ROOT / "scripts/deploy.sh"))
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"

STUBS = r'''
host=testhost; force=0; nixenv=":"; REPO_ROOT="$TMP"
log() { printf '%s\n' "$*" >> "$TMP/log"; }
register_profile() { return 0; }
tsh() {
  case "$1" in
    "systemctl is-active --quiet sing-box") return "${SINGBOX_DOWN:-0}" ;;
    *"/var/lib/baxian/deployed 2>/dev/null"*) return 1 ;;
    *"bin/activate"*) return "${ACTIVATE_FAIL:-0}" ;;
    *"--check"*) return "$RENDER_RC" ;;
    *"systemctl restart sing-box"*) echo restart >> "$TMP/events"; return 0 ;;
    *"tee /var/lib/baxian/deployed"*) echo deployed >> "$TMP/events"; return 0 ;;
    *"pending="*) echo pending >> "$TMP/events"; return 0 ;;
    *"gcroots/baxian-activated"*) echo activated >> "$TMP/events"; return "${ACTIVATED_FAIL:-0}" ;;
    *"MainPID"*) return "${HEALTH_FAIL:-0}" ;;
    *) return 0 ;;
  esac
}
'''


def all_active_line():
    m = re.search(r"^all_active='.*'$", DEPLOY.read_text(), re.M)
    return m.group(0) + "\n" if m else ""


def activate_source():
    text = DEPLOY.read_text()
    mv = re.search(r"^validate_store_path\(\) \{\n.*?^\}\n", text, re.S | re.M)
    m = re.search(r"^activate\(\) \{\n.*?^\}\n", text, re.S | re.M)
    assert m, "deploy.sh 里找不到 activate()"
    return (mv.group(0) if mv else "") + all_active_line() + m.group(0)


def run(render_rc, singbox_down=0, activate_fail=0, health_fail=0, activated_fail=0):
    with tempfile.TemporaryDirectory() as tmp:
        script = "set -euo pipefail\n" + STUBS + activate_source() + \
            "activate /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-system-manager\n"
        env = dict(
            os.environ, TMP=tmp, RENDER_RC=str(render_rc),
            SINGBOX_DOWN=str(singbox_down), ACTIVATE_FAIL=str(activate_fail),
            HEALTH_FAIL=str(health_fail), ACTIVATED_FAIL=str(activated_fail),
        )
        r = subprocess.run([BASH, "-c", script], env=env, text=True, capture_output=True)
        events = (Path(tmp) / "events").read_text().split() if (Path(tmp) / "events").exists() else []
        log = (Path(tmp) / "log").read_text() if (Path(tmp) / "log").exists() else ""
        return r.returncode, events, log, r.stderr


class Activate(unittest.TestCase):
    def test_unchanged_config_succeeds_without_restart(self):
        rc, events, _, err = run(0)
        self.assertEqual(rc, 0, err)
        self.assertEqual(events, ["pending", "activated", "deployed"])

    def test_changed_config_restarts_then_succeeds(self):
        rc, events, _, err = run(3)
        self.assertEqual(rc, 0, err)
        self.assertEqual(events, ["pending", "activated", "restart", "deployed"])

    def test_render_failure_fails_the_deploy(self):
        for code in (1, 2, 4, 128, 255):
            with self.subTest(code=code):
                rc, events, log, _ = run(code)
                self.assertNotEqual(rc, 0)
                self.assertNotIn("deployed", events)
                self.assertNotIn("restart", events)
                self.assertIn("配置检查失败", log)

    def test_render_failure_reports_actual_singbox_state(self):
        _, _, log, _ = run(1, singbox_down=0)
        self.assertIn("还在跑旧配置", log)
        _, _, log, _ = run(1, singbox_down=3)
        self.assertIn("节点现在是断的", log)
        self.assertNotIn("还在跑旧配置", log)

    def test_health_failure_does_not_write_deployed(self):
        rc, events, _, _ = run(0, health_fail=1)
        self.assertNotEqual(rc, 0)
        self.assertNotIn("deployed", events)


def health_snippet():
    src = activate_source()
    start = src.index("for i in \\$(seq 1 10); do ")
    end = src.index('" || healthy=0', start)
    m = re.search(r"^all_active='(.*)'$", DEPLOY.read_text(), re.M)
    prefix = (m.group(1) + " ") if m else ""
    return prefix + src[start:end].replace("\\$", "$").replace('\\"', '"')


def run_health(pids, active=True, inactive_units=()):
    with tempfile.TemporaryDirectory() as tmp:
        b = Path(tmp, "bin"); b.mkdir()
        Path(tmp, "pids").write_text("\n".join(pids) + "\n")
        down = " ".join(inactive_units) if active else "sing-box baxian-firewall baxian-sysctl"
        (b / "systemctl").write_text(f'''#!/bin/bash
case "$1" in
  is-active)
    shift; [ "$1" = --quiet ] && shift
    [ $# = 1 ] || {{ echo "is-active 一次只能查一个 unit" >&2; exit 99; }}
    case " {down} " in *" $1 "*) exit 3 ;; esac ;;
  show) f={tmp}/pids; head -1 $f; sed -i.bak 1d $f ;;
esac
''')
        (b / "sleep").write_text(f'#!/bin/bash\necho "$1" >> {tmp}/sleeps\n')
        for f in b.iterdir():
            f.chmod(0o755)
        env = dict(os.environ, PATH=f"{b}:" + os.environ["PATH"])
        rc = subprocess.run([BASH, "-c", health_snippet()], env=env, text=True, capture_output=True).returncode
        sleeps = Path(tmp, "sleeps").read_text().split() if Path(tmp, "sleeps").exists() else []
        return rc, sleeps


class HealthCheck(unittest.TestCase):
    def test_stable_pid_is_healthy(self):
        rc, sleeps = run_health(["4242", "4242"])
        self.assertEqual(rc, 0)
        self.assertTrue(any(float(x) >= 6 for x in sleeps), sleeps)

    def test_pid_changed_is_unhealthy(self):
        self.assertNotEqual(run_health(["4242", "4300"])[0], 0)

    def test_pid_zero_is_unhealthy(self):
        self.assertNotEqual(run_health(["0", "0"])[0], 0)

    def test_inactive_is_unhealthy(self):
        self.assertNotEqual(run_health(["4242", "4242"], active=False)[0], 0)

    def test_one_inactive_unit_is_unhealthy(self):
        for u in ("baxian-firewall", "baxian-sysctl", "sing-box"):
            with self.subTest(unit=u):
                self.assertNotEqual(run_health(["4242", "4242"], inactive_units=(u,))[0], 0)


class Activated(unittest.TestCase):
    def test_activation_failure_leaves_pending(self):
        rc, events, _, _ = run(0, activate_fail=1)
        self.assertNotEqual(rc, 0)
        self.assertEqual(events, ["pending"])

    def test_activated_write_failure_does_not_abort(self):
        rc, events, log, err = run(0, activated_fail=1)
        self.assertEqual(rc, 0, err)
        self.assertEqual(events, ["pending", "activated", "deployed"])
        self.assertIn("没能记下 activated", log)

    def test_later_failures_keep_activated_but_not_deployed(self):
        for kw in ({"health_fail": 1}, {}):
            code = 1 if not kw else 0
            with self.subTest(**kw, render=code):
                rc, events, _, _ = run(code, **kw)
                self.assertNotEqual(rc, 0)
                self.assertIn("activated", events)
                self.assertNotIn("deployed", events)


def skip_snippet(out, base):
    src = activate_source()
    start = src.index("grep -qx 'out=${out}' /var/lib/baxian/deployed")
    end = src.index('"; then', start)
    m = re.search(r"^all_active='(.*)'$", DEPLOY.read_text(), re.M)
    body = src[start:end].replace("\\\n", " ").replace("${out}", out).replace("/var/lib/baxian", base)
    return m.group(1) + " " + body.replace("\\$", "$").replace('\\"', '"')


def run_skip(deployed=None, activated=None):
    out = "/nix/store/aaaa-system-manager"
    with tempfile.TemporaryDirectory() as tmp:
        b = Path(tmp, "bin"); b.mkdir()
        (b / "systemctl").write_text("#!/bin/bash\ntrue\n"); (b / "systemctl").chmod(0o755)
        if deployed:
            Path(tmp, "deployed").write_text(f"out={deployed}\ncommit=x\n")
        if activated == "PENDING":
            Path(tmp, "activated").write_text(f"pending={out}\n")
        elif activated:
            Path(tmp, "activated").write_text(f"out={activated}\n")
        env = dict(os.environ, PATH=f"{b}:" + os.environ["PATH"])
        return subprocess.run([BASH, "-c", skip_snippet(out, tmp)], env=env, capture_output=True, text=True).returncode


class SameOutSkip(unittest.TestCase):
    X = "/nix/store/aaaa-system-manager"
    Y = "/nix/store/bbbb-system-manager"

    def test_old_host_without_activated_skips_on_deployed(self):
        self.assertEqual(run_skip(deployed=self.X), 0)

    def test_both_match_skips(self):
        self.assertEqual(run_skip(deployed=self.X, activated=self.X), 0)

    def test_activated_differs_does_not_skip(self):
        self.assertNotEqual(run_skip(deployed=self.X, activated=self.Y), 0)

    def test_pending_does_not_skip(self):
        self.assertNotEqual(run_skip(deployed=self.X, activated="PENDING"), 0)

    def test_deployed_differs_does_not_skip(self):
        self.assertNotEqual(run_skip(deployed=self.Y, activated=self.X), 0)
        self.assertNotEqual(run_skip(), 0)


class DeployHardening(unittest.TestCase):
    def test_validate_store_paths_rejects_option_injection(self):
        text = DEPLOY.read_text(encoding="utf-8")
        mv = re.search(r"^validate_store_path\(\) \{\n.*?^\}\n\nvalidate_store_paths\(\) \{\n.*?^\}\n", text, re.S | re.M)
        self.assertIsNotNone(mv)
        for bad in (
            "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-ok\n--option\nsandbox\nfalse",
            "/nix/store/bad'quote",
            "/nix/store/../escape",
        ):
            with self.subTest(bad=bad):
                script = "set -euo pipefail\nlog() { printf '%s\\n' \"$*\" >&2; }\n" + mv.group(0) + 'validate_store_paths "$PATHS"\n'
                r = subprocess.run([BASH, "-c", script], env=dict(os.environ, PATHS=bad), capture_output=True, text=True)
                self.assertNotEqual(r.returncode, 0)

    def test_prepare_host_uses_dd_not_fallocate_and_swap_before_dnf(self):
        text = DEPLOY.read_text(encoding="utf-8")
        m = re.search(r"^prepare_host\(\) \{\n.*?^REMOTE\n", text, re.S | re.M)
        self.assertIsNotNone(m)
        body = m.group(0)
        code_lines = "\n".join(ln for ln in body.splitlines() if not ln.lstrip().startswith("#"))
        self.assertNotIn("fallocate", code_lines)
        self.assertIn("dd if=/dev/zero of=/swapfile", code_lines)
        self.assertIn("rm -f /swapfile", code_lines)
        self.assertLess(code_lines.index("/swapfile"), code_lines.index("selinux-policy-targeted"))

        # 实测执行回滚逻辑：dd 失败时（即便后续 mkswap/swapon 返回 0），必须短路回滚并删除 /swapfile
        swap_block = re.search(r"    if ! \{.*?    fi\n", body, re.S)
        self.assertIsNotNone(swap_block)
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            swapfile = t / "swapfile"
            logf = t / "calls"
            snippet = (
                "set -euo pipefail\n"
                "gb=1\n"
                f'sudo() {{ echo "$*" >> "{logf}"; '
                'case "$1" in '
                f'truncate) : > "{swapfile}" ;; '
                'dd) return 1 ;; '
                f'rm) rm -f "{swapfile}" ;; '
                '*) return 0 ;; '
                'esac; }\n'
                + swap_block.group(0).replace("/swapfile", str(swapfile))
            )
            r = subprocess.run([BASH, "-c", snippet], capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            self.assertFalse(swapfile.exists(), "dd 失败后必须删除残余 swapfile")
            calls = logf.read_text(encoding="utf-8")
            self.assertNotIn("mkswap", calls)
            self.assertNotIn("swapon", calls)
            self.assertIn("rm -f", calls)

    def test_rsync_uses_staging_swap_not_ineffective_delete_with_files_from(self):
        for rel in ("scripts/deploy.sh", "scripts/deploy-fleet.sh"):
            src = (ROOT / rel).read_text(encoding="utf-8")
            self.assertNotIn("--delete --from0 --files-from=-", src, rel)
            self.assertIn("--link-dest=", src, rel)


if __name__ == "__main__":
    unittest.main(verbosity=2)
