#!/usr/bin/env python3
"""回归：smoke-test.sh 支持单节点本机直测和 --hy2-via 远端测，不污染 build/<user>/，清理远端临时目录。"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
SMOKE = Path(os.environ.get("SMOKE_SH", REPO / "scripts/smoke-test.sh"))
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"
IP = "203.0.113.7"


def run(
    host="testnode",
    args=(),
    outbounds=("vless", "hysteria2"),
    remote_sb=True,
    cc_fail=False,
    store=(),
    dig_body=None,
    host_domain=None,
    host_ip="",
    curl_ip=None,
):
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "scripts").mkdir()
        (t / "bin").mkdir()
        (t / "remote").mkdir()
        (t / "scripts/smoke-test.sh").write_text(SMOKE.read_text(encoding="utf-8"), encoding="utf-8")
        dom_val = f"{host}.example.invalid" if host_domain is None else host_domain
        server_val = dom_val or host_ip
        out_ip = curl_ip if curl_ip is not None else (host_ip or IP)
        (t / "scripts/fleet_yaml.py").write_text(
            'import sys\n'
            'if sys.argv[1] == "--site": print("owner")\n'
            f'elif sys.argv[1] == "--get" and sys.argv[3] == "domain": print({dom_val!r})\n'
            f'elif sys.argv[1] == "--get" and sys.argv[3] == "ip": print({host_ip!r})\n'
            'else: print("")\n'
        )
        cfg = {"outbounds": [{"type": ty, "server": server_val, "tag": ty} for ty in outbounds]}
        (t / "scripts/client-config.py").write_text(f'''import json, sys
from pathlib import Path
if {cc_fail!r}: sys.exit("boom")
a = sys.argv[1:]
out = Path(a[a.index("--out-dir") + 1]) if "--out-dir" in a else Path({str(t)!r}) / "build" / a[0]
out.mkdir(parents=True, exist_ok=True)
(out / "sing-box.json").write_text(json.dumps(json.loads({json.dumps(cfg)!r})))
''')
        dig_script = dig_body if dig_body is not None else f'echo "$*" >> "{t}/dig.calls"\necho {IP}'
        stubs = {
            "dig": dig_script.replace("__DIG_LOG__", f"{t}/dig.calls"),
            "sing-box": "sleep 30",
            "curl": f'echo "$*" >> "{t}/curl.calls"\necho -n {out_ip}',
            "timeout": 'shift; exec "$@"',
            "ssh": (
                'cmd="${@: -1}"\n'
                f"cmd=${{cmd//\\/run\\/system-manager\\/sw\\/bin\\/sing-box/{t}/rsb}}\n"
                f"cmd=${{cmd//\\/nix\\/store/{t}/store}}\n"
                f"export TMPDIR={t}/remote PATH={t}/bin:$PATH\n"
                'exec bash -c "$cmd"'
            ),
        }
        for name, body in stubs.items():
            (t / "bin" / name).write_text(f"#!/bin/bash\n{body}\n")
            (t / "bin" / name).chmod(0o755)
        if remote_sb:
            (t / "rsb").write_text(f"#!/bin/bash\necho deployed > {t}/chosen\nsleep 30\n")
            (t / "rsb").chmod(0o755)
        for ver in store:
            b = t / "store" / f"aaaa{ver.replace('.', '')}-sing-box-{ver}" / "bin"
            b.mkdir(parents=True)
            (b / "sing-box").write_text(f"#!/bin/bash\necho {ver} > {t}/chosen\nsleep 30\n")
            (b / "sing-box").chmod(0o755)
        env = dict(os.environ, PATH=f"{t}/bin:" + os.environ["PATH"], SMOKE_PORT="17999")
        r = subprocess.run([BASH, str(t / "scripts/smoke-test.sh"), host, *args], cwd=t, env=env,
                           capture_output=True, text=True, timeout=120)
        leftovers = [p.name for p in (t / "remote").iterdir()]
        build = (t / "build").exists()
        chosen = (t / "chosen").read_text().strip() if (t / "chosen").exists() else None
        run.last_dig = (t / "dig.calls").read_text().splitlines() if (t / "dig.calls").exists() else []
        run.last_curl = (t / "curl.calls").read_text().splitlines() if (t / "curl.calls").exists() else []
        if store or remote_sb:
            run.last_chosen = chosen
        if store:
            return r.returncode, r.stdout + r.stderr, leftovers, build, chosen
        return r.returncode, r.stdout + r.stderr, leftovers, build


class Smoke(unittest.TestCase):
    def test_single_node_local_both_pass(self):
        # 单节点起步：不传 --hy2-via 时，REALITY 和 Hysteria2 均在本机直测
        rc, out, left, build = run()
        self.assertEqual(rc, 0, out)
        self.assertEqual(out.count("✅"), 2, out)
        self.assertIn("REALITY（本机）", out)
        self.assertIn("Hysteria2（本机", out)
        self.assertFalse(build, "客户端配置不能写进 build/<user>/")
        self.assertEqual(left, [])

    def test_hy2_via_remote_passes_and_cleans_up(self):
        rc, out, left, build = run(args=("--hy2-via", "relay1"))
        self.assertEqual(rc, 0, out)
        self.assertEqual(out.count("✅"), 2, out)
        self.assertEqual(left, [], "远端临时目录要删掉")
        self.assertFalse(build)
        self.assertEqual(run.last_chosen, "deployed")

    def test_missing_hy2_outbound_fails(self):
        rc, out, _, _ = run(outbounds=("vless",))
        self.assertNotEqual(rc, 0, out)

    def test_missing_reality_outbound_fails(self):
        rc, out, _, _ = run(outbounds=("hysteria2",))
        self.assertNotEqual(rc, 0, out)

    def test_no_remote_singbox_fails(self):
        rc, out, left, _ = run(args=("--hy2-via", "relay1"), remote_sb=False)
        self.assertNotEqual(rc, 0, out)
        self.assertIn("没有 Nix 版 sing-box", out)
        self.assertEqual(left, [])

    def test_client_config_failure_fails(self):
        rc, out, _, _ = run(cc_fail=True)
        self.assertNotEqual(rc, 0, out)

    def test_store_fallback_picks_newest_release(self):
        rc, out, _, _, chosen = run(args=("--hy2-via", "relay1"), remote_sb=False,
                                    store=("1.9.0", "1.13.14", "1.12.0-beta.3"))
        self.assertEqual(rc, 0, out)
        self.assertEqual(chosen, "1.13.14")

    def test_no_hy2_flag_skips_explicitly(self):
        rc, out, _, _ = run(args=("--no-hy2",), outbounds=("vless",))
        self.assertEqual(rc, 0, out)
        self.assertEqual(out.count("✅"), 1, out)
        self.assertTrue(run.last_dig and "@1.1.1.1" in run.last_dig[0], run.last_dig)

    def test_dig_fallback_to_8888_and_fake_ip_rejected(self):
        # 1.1.1.1 失败时回退 8.8.8.8
        rc, out, _, _ = run(
            args=("--no-hy2",),
            outbounds=("vless",),
            dig_body=f'echo "$*" >> "__DIG_LOG__"\ncase "$*" in *@8.8.8.8*) echo {IP} ;; esac',
        )
        self.assertEqual(rc, 0, out)
        self.assertEqual(len(run.last_dig), 2)
        self.assertIn("@1.1.1.1", run.last_dig[0])
        self.assertIn("@8.8.8.8", run.last_dig[1])

        # 解析到 198.18.0.0/15 Fake-IP 时报错拦下
        rc2, out2, _, _ = run(args=("--no-hy2",), outbounds=("vless",), dig_body='echo 198.18.0.5')
        self.assertNotEqual(rc2, 0, out2)
        self.assertIn("Fake-IP", out2)

    def test_help_flag_as_first_arg(self):
        for flag in ("-h", "--help"):
            p = subprocess.run([BASH, str(SMOKE), flag], capture_output=True, text=True, timeout=15)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("smoke-test.sh", p.stdout)

    def test_ip_only_ipv4_skips_dig_and_hy2_even_with_hy2_via(self):
        rc, out, left, build = run(
            args=("--hy2-via", "relay1"),
            outbounds=("vless",),
            host_domain="",
            host_ip="203.0.113.42",
            dig_body='echo "dig should not run" >&2; exit 99',
        )
        self.assertEqual(rc, 0, out)
        self.assertEqual(out.count("✅"), 1, out)
        self.assertEqual(run.last_dig, [])
        self.assertIn("纯 IP 模式", out)
        self.assertFalse(build)
        self.assertEqual(left, [])

    def test_ip_only_ipv6_uses_api6_and_normalizes_comparison(self):
        rc, out, _, _ = run(
            outbounds=("vless",),
            host_domain="",
            host_ip="2001:db8::1",
            curl_ip="2001:0db8:0000:0000:0000:0000:0000:0001",
            dig_body='echo "dig should not run" >&2; exit 99',
        )
        self.assertEqual(rc, 0, out)
        self.assertEqual(out.count("✅"), 1, out)
        self.assertEqual(run.last_dig, [])
        self.assertTrue(any("api6.ipify.org" in c for c in run.last_curl), run.last_curl)


if __name__ == "__main__":
    unittest.main(verbosity=2)
