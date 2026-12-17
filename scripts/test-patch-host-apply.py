#!/usr/bin/env python3
"""回归测试：scripts/patch-host.sh 的参数校验、preflight、--apply（NEEDRESTART_SUSPEND=1 + wait_patch）与 --reboot。"""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATCH_SH = Path(os.environ.get("PATCH_HOST_SH", ROOT / "scripts/patch-host.sh"))
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"


def run_patch(args, ssh_script):
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        b = t / "bin"
        b.mkdir()
        (b / "ssh").write_text(f"#!/bin/bash\n{ssh_script}\n")
        (b / "ssh").chmod(0o755)
        (b / "sleep").write_text("#!/bin/bash\nexit 0\n")
        (b / "sleep").chmod(0o755)
        env = dict(os.environ, PATH=f"{b}:" + os.environ["PATH"], PATCH_POLL_SECS="5", T=str(t))
        r = subprocess.run([BASH, str(PATCH_SH), *args], env=env, capture_output=True, text=True, errors="replace", timeout=30)
        calls = (t / "calls").read_text(encoding="utf-8", errors="replace") if (t / "calls").exists() else ""
        return r.returncode, r.stdout, r.stderr, calls


class PatchHostApplyTests(unittest.TestCase):
    def test_help_flag_as_first_arg(self):
        for flag in ("-h", "--help"):
            p = subprocess.run([BASH, str(PATCH_SH), flag], capture_output=True, text=True, timeout=15)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("patch-host.sh", p.stdout)

    def test_invalid_arguments_rejected(self):
        rc, _, err, _ = run_patch(["node1", "--bogus"], "exit 0")
        self.assertNotEqual(rc, 0)
        self.assertIn("未知参数", err)
        rc, _, err, _ = run_patch(["node1", "--apply", "extra"], "exit 0")
        self.assertNotEqual(rc, 0)
        self.assertIn("多余的参数", err)

    def test_apply_launches_transient_unit_with_needrestart_suspend_and_waits(self):
        fake_ssh = r'''
cmd="${@: -1}"
echo "$cmd" >> "$T/calls"
case "$cmd" in
  *"sudo -n bash -s --"*)
    # preflight 或 report：前者返回 0，后者输出摘要
    cat >/dev/null
    echo "系统        Ubuntu 24.04"
    exit 0 ;;
  *"tee /root/baxian-patch.sh"*)
    cat > "$T/apply_script"
    exit 0 ;;
  *"systemd-run --unit=baxian-patch"*)
    exit 0 ;;
  *"systemctl is-active baxian-patch"*)
    n=$(cat "$T/poll" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$T/poll"
    if [ "$n" = 1 ]; then
      printf 'active\nUnpacking openssl...\n'
    else
      printf 'inactive\nEXIT=0\n'
    fi
    exit 0 ;;
  *"stat -c %y"*)
    echo "2026-01-01 00:00:00"
    exit 0 ;;
esac
exit 0
'''
        rc, out, err, calls = run_patch(["node1", "--apply"], fake_ssh)
        self.assertEqual(rc, 0, err)
        self.assertIn("NEEDRESTART_SUSPEND=1", calls)
        self.assertIn("systemd-run --unit=baxian-patch", calls)
        self.assertIn("更新装完了", err)
        self.assertIn("Ubuntu 24.04", out)

    def test_apply_reports_failure_exit_code(self):
        fake_ssh = r'''
cmd="${@: -1}"
echo "$cmd" >> "$T/calls"
case "$cmd" in
  *"sudo -n bash -s --"*) cat >/dev/null; exit 0 ;;
  *"tee /root/baxian-patch.sh"*) cat >/dev/null; exit 0 ;;
  *"systemd-run --unit=baxian-patch"*) exit 0 ;;
  *"systemctl is-active baxian-patch"*) printf 'failed\nEXIT=100\n'; exit 0 ;;
  *"tail -30"*) echo "E: Unable to fetch archives"; exit 0 ;;
esac
exit 0
'''
        rc, _, err, _ = run_patch(["node1", "--apply"], fake_ssh)
        self.assertNotEqual(rc, 0)
        self.assertIn("更新失败（100）", err)
        self.assertIn("Unable to fetch archives", err)

    def test_reboot_aborts_when_busy_check_non_empty(self):
        fake_ssh = r'''
cmd="${@: -1}"
echo "$cmd" >> "$T/calls"
case "$cmd" in
  *"boot_id"*) echo "boot-1"; exit 0 ;;
  *"sudo -n true"*) exit 0 ;;
  *"sudo -n bash -s -- baxian-patch"*) cat >/dev/null; echo "unit baxian-patch 正在运行"; exit 0 ;;
esac
exit 0
'''
        rc, _, err, calls = run_patch(["node1", "--reboot"], fake_ssh)
        self.assertNotEqual(rc, 0)
        self.assertIn("不能重启", err)
        self.assertNotIn("baxian-reboot", calls)

    def test_reboot_succeeds_when_boot_id_changes(self):
        fake_ssh = r'''
cmd="${@: -1}"
echo "$cmd" >> "$T/calls"
case "$cmd" in
  *"boot_id"*)
    n=$(cat "$T/bid" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$T/bid"
    if [ "$n" -le 2 ]; then echo "boot-old"; else echo "boot-new"; fi
    exit 0 ;;
  *"sudo -n true"*) exit 0 ;;
  *"sudo -n bash -s -- baxian-patch"*) cat >/dev/null; exit 0 ;;
  *"baxian-reboot"*) exit 0 ;;
  *"uname -r"*) echo "6.8.0-117-generic"; echo "active"; exit 0 ;;
  *"sudo -n bash -s --"*) cat >/dev/null; echo "系统        Ubuntu 24.04"; exit 0 ;;
esac
exit 0
'''
        rc, out, err, calls = run_patch(["node1", "--reboot"], fake_ssh)
        self.assertEqual(rc, 0, err)
        self.assertIn("baxian-reboot", calls)
        self.assertIn("已重启回来", err)
        self.assertIn("Ubuntu 24.04", out)

    def test_preflight_requires_unattended_upgrade_and_dnf_handles_non_ol8(self):
        src = PATCH_SH.read_text(encoding="utf-8")
        self.assertIn("command -v unattended-upgrade", src)
        self.assertIn("sudo apt-get install -y unattended-upgrades", src)
        self.assertIn('[ "${ID:-}" = ol ] && [[ "${VERSION_ID:-}" == 8* ]]', src)
        self.assertIn("dnf -y --security upgrade", src)


if __name__ == "__main__":
    unittest.main(verbosity=2)
