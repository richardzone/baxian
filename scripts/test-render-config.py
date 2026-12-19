#!/usr/bin/env python3
"""用假命令跑 modules/proxy-sm.nix 里的 baxian-render-config --check（离线，不碰真凭据）。"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = Path(os.environ.get("PROXY_SM", ROOT / "modules/proxy-sm.nix"))
TEMPLATE = {"inbounds": [{"type": "vless", "users": [{"uuid": "@@user:alice:vless_uuid@@"}],
                          "tls": {"reality": {"private_key": "@@host:reality_private_key@@"}}}]}
SECRETS = {"users": {"alice": {"vless_uuid": "11111111-1111-4111-8111-111111111111"}}}
HOST_SECRETS = {"reality_private_key": "K" * 43}


def script_text():
    s = SRC.read_text(encoding="utf-8")
    start = s.index('name = "baxian-render-config";')
    body = s[s.index("text = ''\n", start) + len("text = ''\n"):]
    return body[:body.index("\n    '';")]


def run(singbox_check_ok=True, live_same=False, missing_field=False, no_host_file=False, check_mode=True):
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "run").mkdir()
        (t / "bin").mkdir()
        (t / "tmpbase").mkdir()
        (t / "tpl.json").write_text(json.dumps(TEMPLATE))
        secrets = json.loads(json.dumps(SECRETS))
        if missing_field:
            del secrets["users"]["alice"]["vless_uuid"]
        (t / "secrets.json").write_text(json.dumps(secrets))
        (t / "host.json").write_text(json.dumps(HOST_SECRETS))
        if not no_host_file:
            (t / "host-secrets.sops.yaml").write_text("stub\n")
        for name, body in {
            "sops": f'case "$*" in *host-secrets*) cat {t}/host.json ;; *) cat {t}/secrets.json ;; esac',
            "ssh-to-age": "echo AGE-SECRET-KEY-FAKE",
            "sing-box": f'echo "$*" >> {t}/singbox.calls; case "$*" in *config.json.new*) [ "$SINGBOX_CHECK" = ok ] ;; *) true ;; esac',
        }.items():
            (t / "bin" / name).write_text(f"#!/bin/bash\n{body}\n")
            (t / "bin" / name).chmod(0o755)
        text = (script_text()
                .replace("${secretsPath}", f"{t}/secrets.sops.yaml")
                .replace("${hostSecretsPath}", f"{t}/host-secrets.sops.yaml")
                .replace("${configTemplate}", f"{t}/tpl.json")
                .replace("${lib.escapeShellArg name}", "testhost")
                .replace("${name}", "testhost")
                .replace("${singboxPkg}/bin/sing-box", f"{t}/bin/sing-box")
                .replace("''${", "${")
                .replace("/run/baxian", f"{t}/run"))
        rendered = json.loads(json.dumps(TEMPLATE))
        rendered["inbounds"][0]["users"][0]["uuid"] = SECRETS["users"]["alice"]["vless_uuid"]
        rendered["inbounds"][0]["tls"]["reality"]["private_key"] = "K" * 43
        live = t / "run" / "config.json"
        if live_same:
            out = subprocess.run(["jq", ".", "-"], input=json.dumps(rendered), text=True, capture_output=True, check=True).stdout
            live.write_text(out)
        else:
            live.write_text('{"old": true}\n')
        env = dict(
            os.environ,
            PATH=f"{t}/bin:" + os.environ["PATH"],
            SINGBOX_CHECK="ok" if singbox_check_ok else "fail",
            RENDER_TMP_BASE=str(t / "tmpbase"),
        )
        args = ["bash", "-c", text, "baxian-render-config"] + (["--check"] if check_mode else [])
        r = subprocess.run(args, env=env, text=True, capture_output=True)
        calls = (t / "singbox.calls").read_text() if (t / "singbox.calls").exists() else ""
        run.last_run_files = sorted(p.name for p in (t / "run").iterdir())
        run.last_tmpbase_files = sorted(p.name for p in (t / "tmpbase").iterdir())
        return r.returncode, r.stdout + r.stderr, calls, live.read_text()


@unittest.skipIf(shutil.which("jq") is None, "需要 jq")
class RenderCheck(unittest.TestCase):
    def test_audit_hardening_invariants(self):
        # P0-1：renderConfig / egressGuard 走 shellDryRun 防 1GB VPS Haskell shellcheck OOM，且补齐 gnugrep + diffutils
        nix_src = SRC.read_text(encoding="utf-8")
        self.assertIn("gnugrep diffutils", nix_src)
        self.assertGreaterEqual(nix_src.count("pkgs.stdenv.shellDryRun"), 2)
        self.assertIn("ufw", nix_src)
        # P0-2：fleet-ui.js 零内联 style= 属性（兼容严格 CSP style-src 'self'），pill 转义 cls
        ui_src = (ROOT / "cloudflare/fleet-ui.js").read_text(encoding="utf-8")
        self.assertNotIn('style="', ui_src)
        self.assertIn("${e(cls)}", ui_src)
        # P1-1：publish-subscriptions.sh 关闭 workers.dev 子域
        pub_sub = (ROOT / "scripts/publish-subscriptions.sh").read_text(encoding="utf-8")
        self.assertIn('/subdomain"', pub_sub)
        # P1-2：deploy.sh 拒绝非法 store 路径，add-host.sh 拒绝 --ssh 中的 host:port 与换行符
        r_bad_out = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts/deploy.sh"), "node1", "--activate", "/nix/store/bad'path"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(r_bad_out.returncode, 0)
        r_nl = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts/add-host.sh"), "node1", "--ssh", "u@203.0.113.10\nProxyCommand x"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(r_nl.returncode, 0)
        r_hp = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts/add-host.sh"), "node1", "--ssh", "u@203.0.113.10:2222"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(r_hp.returncode, 0)
        self.assertIn("--port", r_hp.stderr)

    def test_host_file_missing_reports_placeholder(self):
        rc, out, _, live = run(no_host_file=True)
        self.assertNotEqual(rc, 0, out)
        self.assertIn("@@host:reality_private_key@@", out)
        self.assertEqual(live, '{"old": true}\n')

    def test_changed_and_valid_is_3(self):
        rc, out, calls, _ = run()
        self.assertEqual(rc, 3, out)
        self.assertIn("check -c", calls)
        self.assertIn("config.json.new", calls)

    def test_invalid_new_config_is_4_not_3(self):
        rc, out, _, live = run(singbox_check_ok=False)
        self.assertEqual(rc, 4, out)
        self.assertEqual(live, '{"old": true}\n')

    def test_invalid_even_if_same_is_4(self):
        rc, out, _, _ = run(singbox_check_ok=False, live_same=True)
        self.assertEqual(rc, 4, out)

    def test_same_and_valid_is_0(self):
        rc, out, _, _ = run(live_same=True)
        self.assertEqual(rc, 0, out)

    def test_missing_secret_field_is_1(self):
        rc, out, calls, _ = run(missing_field=True)
        self.assertEqual(rc, 1, out)
        self.assertEqual(calls, "")
        self.assertEqual(run.last_tmpbase_files, [])

    def test_normal_mode_cleans_plaintext_temp_files_on_failure(self):
        rc, out, _, _ = run(missing_field=True, check_mode=False)
        self.assertEqual(rc, 1, out)
        self.assertEqual(run.last_run_files, ["config.json"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
