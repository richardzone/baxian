#!/usr/bin/env python3
"""scripts/install-deps.sh 的 100% 离线单元测试（无网络请求、不改动宿主机）。"""
import hashlib
import io
import os
import re
import shutil
import stat
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/install-deps.sh"
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"

CORE_TOOLS = ["sops", "age-keygen", "jq", "sing-box", "rsync", "curl", "openssl", "python3", "git", "ssh", "dig"]


def make_stub(path: Path, body: str) -> None:
    path.write_text(f"#!/bin/bash\n{body}\n", encoding="utf-8")
    path.chmod(0o755)


def make_base_bin(tmp: Path, *, os_name: str, arch: str, present_tools, extra_stubs=None) -> Path:
    """构造隔离的最小 PATH（仅包含基础 POSIX 命令行工具 + 指定模拟工具）。"""
    b = tmp / "bin"
    b.mkdir(parents=True, exist_ok=True)
    # 链接必要的系统工具以便脚本在隔离 PATH 中运行
    for cmd in ("bash", "sh", "awk", "sed", "grep", "date", "dirname", "mkdir", "mktemp", "rm", "cp", "mv", "chmod", "id", "tar", "gzip", "sha256sum", "shasum", "env"):
        real = shutil.which(cmd)
        if real and not (b / cmd).exists():
            os.symlink(real, b / cmd)
    make_stub(b / "uname", f'case "${{1:-}}" in -s) echo {os_name} ;; -m) echo {arch} ;; *) echo {os_name} ;; esac')
    for t in present_tools:
        if not (b / t).exists():
            make_stub(b / t, 'exit 0')
    for name, body in (extra_stubs or {}).items():
        make_stub(b / name, body)
    return b


class InstallDepsTests(unittest.TestCase):
    def test_help_and_static_security_invariants(self):
        p = subprocess.run([BASH, str(SCRIPT), "--help"], capture_output=True, text=True, timeout=15)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("install-deps.sh", p.stdout)

        src = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("umask 077", src)
        self.assertIn("--proto '=https'", src)
        self.assertIn("--tlsv1.2", src)
        self.assertIn("--no-same-owner", src)
        code_only = "\n".join(ln for ln in src.splitlines() if not ln.lstrip().startswith("#"))
        self.assertNotRegex(code_only, r"curl[^\n]*\|\s*(ba)?sh")
        self.assertNotRegex(code_only, r">>\s*~/\.(bashrc|zshrc)")
        for var in ("SOPS_SHA256_AMD64", "SOPS_SHA256_ARM64", "SINGBOX_SHA256_AMD64", "SINGBOX_SHA256_ARM64"):
            m = re.search(rf'^{var}="([0-9a-f]{{64}})"$', src, re.M)
            self.assertIsNotNone(m, f"缺少固定 64 位 SHA256 常量: {var}")

    def test_check_exit_codes_and_ip_only_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            b_all = make_base_bin(t / "all", os_name="Linux", arch="x86_64", present_tools=CORE_TOOLS)
            r0 = subprocess.run(
                [BASH, str(SCRIPT), "--check", "--bin-dir", str(t / "empty_bin")],
                env={"PATH": str(b_all), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r0.returncode, 0, r0.stdout + r0.stderr)

            # 仅缺 dig 时：默认模式返回 2，--ip-only 返回 0
            no_dig = [c for c in CORE_TOOLS if c != "dig"]
            b_nodig = make_base_bin(t / "nodig", os_name="Linux", arch="x86_64", present_tools=no_dig)
            r_miss = subprocess.run(
                [BASH, str(SCRIPT), "--check", "--bin-dir", str(t / "empty_bin")],
                env={"PATH": str(b_nodig), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_miss.returncode, 2, r_miss.stdout + r_miss.stderr)
            self.assertIn("dig", r_miss.stderr)

            r_ip = subprocess.run(
                [BASH, str(SCRIPT), "--check", "--ip-only", "--bin-dir", str(t / "empty_bin")],
                env={"PATH": str(b_nodig), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ip.returncode, 0, r_ip.stdout + r_ip.stderr)

    def test_dry_run_darwin_and_linux_and_non_interactive_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            present = [c for c in CORE_TOOLS if c not in ("sops", "age-keygen", "sing-box")]

            # Darwin + brew dry-run
            b_mac = make_base_bin(
                t / "mac", os_name="Darwin", arch="arm64", present_tools=present,
                extra_stubs={"brew": 'echo "brew should not run" >&2; exit 99'},
            )
            r_mac = subprocess.run(
                [BASH, str(SCRIPT), "--dry-run", "--bin-dir", str(t / "localbin")],
                env={"PATH": str(b_mac), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_mac.returncode, 0, r_mac.stderr)
            self.assertIn("install sops age sing-box", r_mac.stdout)

            # 非交互不传 --yes 必须拒绝安装
            r_deny = subprocess.run(
                [BASH, str(SCRIPT), "--bin-dir", str(t / "localbin")],
                stdin=subprocess.DEVNULL,
                env={"PATH": str(b_mac), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_deny.returncode, 0)
            self.assertIn("--yes", r_deny.stderr)

            # Linux apt aarch64 dry-run
            b_lin = make_base_bin(
                t / "lin", os_name="Linux", arch="aarch64", present_tools=present,
                extra_stubs={"apt-get": 'echo "apt should not run" >&2; exit 99'},
            )
            r_lin = subprocess.run(
                [BASH, str(SCRIPT), "--dry-run", "--bin-dir", str(t / "localbin")],
                env={"PATH": str(b_lin), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_lin.returncode, 0, r_lin.stderr)
            self.assertIn("apt-get install -y age", r_lin.stdout)
            self.assertIn("linux.arm64", r_lin.stdout)
            self.assertIn("linux-arm64.tar.gz", r_lin.stdout)

            # Alpine apk dry-run 必须映射 dig -> bind-tools，且缺 tar 时补齐 tar
            b_apk = make_base_bin(
                t / "apk", os_name="Linux", arch="x86_64",
                present_tools=[c for c in CORE_TOOLS if c not in ("dig", "sing-box")],
                extra_stubs={"apk": 'echo "apk should not run" >&2; exit 99'},
            )
            (b_apk / "tar").unlink(missing_ok=True)
            r_apk = subprocess.run(
                [BASH, str(SCRIPT), "--dry-run", "--bin-dir", str(t / "localbin")],
                env={"PATH": str(b_apk), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_apk.returncode, 0, r_apk.stderr)
            self.assertIn("apk add --no-cache bind-tools tar", r_apk.stdout)

            # 原生 Windows (MSYS/MINGW) 拒绝并提示 WSL2
            b_win = make_base_bin(t / "win", os_name="MINGW64_NT-10.0", arch="x86_64", present_tools=present)
            r_win = subprocess.run(
                [BASH, str(SCRIPT), "--yes", "--bin-dir", str(t / "localbin")],
                env={"PATH": str(b_win), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_win.returncode, 0)
            self.assertIn("WSL2", r_win.stderr)

    def test_sha256_mismatch_aborts_before_install_on_unmodified_script(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            present = [c for c in CORE_TOOLS if c != "sops"]
            bin_dir = t / "localbin"
            # curl 写入被篡改的二进制（SHA256 绝不匹配真实固定值）
            curl_stub = '''
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi
done
printf '#!/bin/bash\\necho tampered\\n' > "$out"
'''
            b = make_base_bin(t, os_name="Linux", arch="x86_64", present_tools=present, extra_stubs={"curl": curl_stub})
            r = subprocess.run(
                [BASH, str(SCRIPT), "--yes", "--bin-dir", str(bin_dir)],
                env={"PATH": str(b), "HOME": str(t)}, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("SHA256 校验失败", r.stderr)
            self.assertFalse((bin_dir / "sops").exists(), "校验失败绝不得落盘安装")

    def test_mocked_linux_install_with_matching_sha256_and_targeted_extract(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            src = SCRIPT.read_text(encoding="utf-8")
            sb_ver = re.search(r'^SINGBOX_VERSION="([^"]+)"$', src, re.M).group(1)

            # 构造合成 sops 二进制与 sing-box tar.gz（内含额外诱饵文件，验证仅定点解压 sing-box）
            fake_sops = t / "payload_sops"
            fake_sops.write_text("#!/bin/bash\necho 'sops 3.9.4 (test)'\n", encoding="utf-8")
            sops_sha = hashlib.sha256(fake_sops.read_bytes()).hexdigest()

            fake_sb_tar = t / "payload_sb.tar.gz"
            sb_bin_bytes = b"#!/bin/bash\necho 'sing-box version 1.13.19 (test)'\n"
            with tarfile.open(fake_sb_tar, "w:gz") as tf:
                info = tarfile.TarInfo(name=f"sing-box-{sb_ver}-linux-amd64/sing-box")
                info.size = len(sb_bin_bytes)
                info.mode = 0o755
                tf.addfile(info, io.BytesIO(sb_bin_bytes))
                decoy = tarfile.TarInfo(name=f"sing-box-{sb_ver}-linux-amd64/LICENSE")
                decoy.size = 5
                tf.addfile(decoy, io.BytesIO(b"decoy"))
            sb_sha = hashlib.sha256(fake_sb_tar.read_bytes()).hexdigest()

            # 仅替换副本脚本中的两个 amd64 SHA256 常量以测试完整下载→校验→定点解压→原子安装闭环
            patched = re.sub(r'^SOPS_SHA256_AMD64="[^"]+"$', f'SOPS_SHA256_AMD64="{sops_sha}"', src, flags=re.M)
            patched = re.sub(r'^SINGBOX_SHA256_AMD64="[^"]+"$', f'SINGBOX_SHA256_AMD64="{sb_sha}"', patched, flags=re.M)
            test_script = t / "install-deps.sh"
            test_script.write_text(patched, encoding="utf-8")
            test_script.chmod(0o755)

            present = [c for c in CORE_TOOLS if c not in ("sops", "sing-box")]
            curl_stub = f'''
url=""
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
case "$url" in
  *sops-v*) cp "{fake_sops}" "$out" ;;
  *sing-box-*) cp "{fake_sb_tar}" "$out" ;;
  *) echo "unexpected url: $url" >&2; exit 1 ;;
esac
'''
            bin_dir = t / "localbin"
            b = make_base_bin(t, os_name="Linux", arch="x86_64", present_tools=present, extra_stubs={"curl": curl_stub})
            r = subprocess.run(
                [BASH, str(test_script), "--yes", "--bin-dir", str(bin_dir)],
                env={"PATH": str(b), "HOME": str(t)}, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(sorted(p.name for p in bin_dir.iterdir()), ["sing-box", "sops"])
            for name in ("sops", "sing-box"):
                mode = stat.S_IMODE((bin_dir / name).stat().st_mode)
                self.assertEqual(mode, 0o755, f"{name} 权限应为 0755，实际 {oct(mode)}")
            # 再次 --check 应全部就绪（退出码 0）
            r_chk = subprocess.run(
                [BASH, str(test_script), "--check", "--bin-dir", str(bin_dir)],
                env={"PATH": f"{bin_dir}:{b}", "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_chk.returncode, 0, r_chk.stdout + r_chk.stderr)

    def test_macos_brew_fallback_dir_passes_post_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            brew_dir = t / "opt_hb/bin"
            brew_dir.mkdir(parents=True)
            make_stub(
                brew_dir / "brew",
                f'if [ "$1" = install ]; then\n  printf "#!/bin/bash\\nexit 0\\n" > "{brew_dir}/sops"\n  chmod 0755 "{brew_dir}/sops"\nfi\n',
            )
            src = SCRIPT.read_text(encoding="utf-8").replace("/opt/homebrew/bin/brew", str(brew_dir / "brew"))
            test_script = t / "install-deps.sh"
            test_script.write_text(src, encoding="utf-8")
            test_script.chmod(0o755)
            present = [c for c in CORE_TOOLS if c != "sops"]
            b = make_base_bin(t, os_name="Darwin", arch="arm64", present_tools=present)
            r = subprocess.run(
                [BASH, str(test_script), "--yes", "--bin-dir", str(t / "localbin")],
                env={"PATH": str(b), "HOME": str(t)}, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("shellenv", r.stderr)
            # 同环境紧接着跑 --check 也必须返回 0 并提示 shellenv，不能误报缺失
            r_chk = subprocess.run(
                [BASH, str(test_script), "--check", "--bin-dir", str(t / "localbin")],
                env={"PATH": str(b), "HOME": str(t)}, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_chk.returncode, 0, r_chk.stdout + r_chk.stderr)
            self.assertIn("shellenv", r_chk.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
