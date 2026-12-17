#!/usr/bin/env python3
"""回归测试：scripts/patch-host.sh 的 busy_check（重启前事务完整性、锁文件、initramfs 与日志清理检查）。"""
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATCH_SH = Path(os.environ.get("PATCH_HOST_SH", ROOT / "scripts/patch-host.sh"))
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"


def extract_busy_check():
    text = PATCH_SH.read_text(encoding="utf-8")
    m = re.search(r"^busy_check='\n(.*?)'$", text, re.S | re.M)
    assert m, "patch-host.sh 里找不到 busy_check"
    return m.group(1)


def run_busy_check(
    unit_active=False,
    dpkg_audit="",
    dpkg_fail=False,
    rpm_pkgs=None,
    grubby_kernel=None,
    initramfs_exists=True,
    log_content=None,
):
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        b = t / "bin"
        b.mkdir()
        boot = t / "boot"
        boot.mkdir()

        (b / "systemctl").write_text(f"#!/bin/bash\nexit {0 if unit_active else 3}\n")
        (b / "pgrep").write_text("#!/bin/bash\nexit 1\n")
        if dpkg_fail:
            (b / "dpkg").write_text("#!/bin/bash\necho 'dpkg database locked' >&2; exit 2\n")
        else:
            (b / "dpkg").write_text(f"#!/bin/bash\nprintf '%s' {dpkg_audit!r}\n")

        if rpm_pkgs is not None:
            out = "\\n".join(rpm_pkgs) + "\\n"
            (b / "rpm").write_text(f"#!/bin/bash\nprintf '{out}'\n")
        if grubby_kernel is not None:
            (b / "grubby").write_text(f"#!/bin/bash\necho {grubby_kernel!r}\n")
            if initramfs_exists and grubby_kernel.startswith("/boot/vmlinuz-"):
                ver = grubby_kernel[len("/boot/vmlinuz-"):]
                (boot / f"initramfs-{ver}.img").write_text("img")

        for f in b.iterdir():
            f.chmod(0o755)

        log_path = t / "baxian-patch.log"
        if log_content is not None:
            log_path.write_text(log_content, encoding="utf-8")

        snippet = extract_busy_check()
        # 把测试里的 /boot 替换到临时目录，且让 PATH 优先指向假命令
        snippet = snippet.replace("PATH=/usr/sbin:/usr/bin:/sbin:/bin", f"PATH={b}:/usr/bin:/bin")
        snippet = snippet.replace("/boot/initramfs-", f"{boot}/initramfs-")

        r = subprocess.run(
            [BASH, "-c", snippet, "busy_check", "baxian-patch", str(log_path)],
            capture_output=True,
            text=True,
            timeout=30,
        )
        return r.returncode, r.stdout.strip(), r.stderr.strip()


class PatchCleanupChecks(unittest.TestCase):
    def test_clean_state_produces_no_warnings(self):
        rc, out, err = run_busy_check(log_content="all good\nEXIT=0\n")
        self.assertEqual(rc, 0, err)
        self.assertEqual(out, "")

    def test_active_patch_unit_blocks_reboot(self):
        rc, out, _ = run_busy_check(unit_active=True)
        self.assertEqual(rc, 0)
        self.assertIn("unit baxian-patch 正在运行", out)

    def test_dirty_dpkg_audit_blocks_reboot(self):
        rc, out, _ = run_busy_check(dpkg_audit="openssl unpacked\n")
        self.assertEqual(rc, 0)
        self.assertIn("dpkg --audit 报告有没装完的包", out)

    def test_failed_dpkg_audit_blocks_reboot(self):
        rc, out, _ = run_busy_check(dpkg_fail=True)
        self.assertEqual(rc, 0)
        self.assertIn("dpkg --audit 执行失败", out)

    def test_duplicate_rpm_blocks_reboot_but_multiple_kernels_allowed(self):
        rc, out, _ = run_busy_check(rpm_pkgs=["kernel.x86_64", "kernel.x86_64", "gpg-pubkey.noarch", "gpg-pubkey.noarch"])
        self.assertEqual(rc, 0)
        self.assertEqual(out, "")
        rc, out, _ = run_busy_check(rpm_pkgs=["glibc.x86_64", "glibc.x86_64"])
        self.assertIn("rpm 里有重复的包", out)
        self.assertIn("glibc.x86_64", out)

    def test_missing_initramfs_blocks_reboot(self):
        rc, out, _ = run_busy_check(grubby_kernel="/boot/vmlinuz-5.4.17-test", initramfs_exists=False)
        self.assertIn("没有 initramfs", out)
        rc, out, _ = run_busy_check(grubby_kernel="/boot/vmlinuz-5.4.17-test", initramfs_exists=True)
        self.assertEqual(out, "")

    def test_bad_previous_apply_log_blocks_reboot(self):
        _, out, _ = run_busy_check(log_content="installing...\nEXIT=1\n")
        self.assertIn("没以 EXIT=0 结尾", out)
        _, out, _ = run_busy_check(log_content="warning: %post scriptlet failure\nEXIT=0\n")
        self.assertIn("scriptlet", out)


if __name__ == "__main__":
    unittest.main(verbosity=2)
