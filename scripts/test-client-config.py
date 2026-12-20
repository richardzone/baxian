#!/usr/bin/env python3
"""离线假数据回归：scripts/client-config.py 的用户表解析、端口推导与配置生成。"""
import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import fleet_yaml  # noqa: E402


def load(path):
    spec = importlib.util.spec_from_file_location("client_config", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


cc = load(os.environ.get("CLIENT_CONFIG_SOURCE", ROOT / "scripts/client-config.py"))
PROTOCOLS = ["reality", "hysteria2", "tuic", "naive"]


def perm(dedicated=False, enabled=True):
    return dict(protocols=PROTOCOLS[:], dedicated=dedicated, enabled=enabled)


def fixtures():
    hosts = {}
    for name, base in [("one", 31000), ("two", 32000)]:
        hosts[name] = dict(
            domain=f"{name}.invalid", tag=name, dedicated_base=base,
            reality_port=443, hy2_port=30000, hop_start=30000,
            hop_end=30030, tuic_port=30443, naive_port=443,
            public_key="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            short_id="0123456789abcdef", handshake="example.invalid",
            protocols=set(PROTOCOLS),
        )
    users = {
        "bob": perm(True),
        "aaa-inactive": perm(True, False),
        "alice": perm(True),
        "shared": perm(),
    }
    creds = dict(
        vless_uuid="00000000-0000-4000-8000-000000000001",
        tuic_uuid="00000000-0000-4000-8000-000000000002",
        hysteria2_password="fake-hy2",
        tuic_password="fake-tuic",
        naive_password="fake-naive",
    )
    secrets = dict(
        users={u: creds.copy() for u in users},
        hosts={h: dict(hysteria2_obfs="fake-obfs") for h in hosts},
    )
    return hosts, users, secrets


class ClientConfigTests(unittest.TestCase):
    def setUp(self):
        self.hosts, self.users, self.secrets = fixtures()

    def build(self, kind, user="bob"):
        with patch.object(cc, "load_users", return_value=self.users):
            return getattr(cc, "build_" + kind)(user, self.users[user], self.hosts, self.secrets)

    def clash(self, user="bob"):
        with patch.object(cc, "_yaml", side_effect=lambda cfg: json.dumps(cfg)):
            return json.loads(self.build("clash", user))

    def assert_dedicated(self, user, index):
        expected = [h["dedicated_base"] + index for h in self.hosts.values()]
        for kind in ("links", "uris"):
            links = [line for line in self.build(kind, user).splitlines()
                     if line and not line.startswith("#")]
            self.assertEqual([urlsplit(line).port for line in links], expected)
            self.assertTrue(all(urlsplit(line).scheme == "hysteria2" for line in links))
            self.assertTrue(all("mport=" not in line for line in links))
        sb = [o for o in self.build("singbox", user)["outbounds"] if "server" in o]
        clash = self.clash(user)["proxies"]
        for proxies, key in [(sb, "server_port"), (clash, "port")]:
            self.assertEqual([p[key] for p in proxies], expected)
            self.assertTrue(all(p["type"] == "hysteria2" for p in proxies))
            self.assertTrue(all(not {"server_ports", "hop_interval", "ports", "hop-interval"} & p.keys()
                                for p in proxies))
            self.assertEqual([p["password"] for p in proxies], ["fake-hy2"] * 2)

    def test_sorted_active_users_and_host_bases(self):
        self.assert_dedicated("bob", 1)
        self.assert_dedicated("alice", 0)

    def test_single_dedicated_ignores_shared_protocol_switches(self):
        self.users = {"bob": perm(True)}
        self.users["bob"]["protocols"] = []
        for host in self.hosts.values():
            host["protocols"] = {"hysteria2"}
        self.assert_dedicated("bob", 0)

    def test_dedicated_skips_domain_host_with_hysteria2_disabled(self):
        self.hosts["two"]["protocols"] = {"reality"}
        sb = self.build("singbox", "bob")
        outs = [o for o in sb["outbounds"] if "server" in o]
        self.assertEqual([o["server"] for o in outs], ["one.invalid"])
        clash = self.clash("bob")["proxies"]
        self.assertEqual([p["server"] for p in clash], ["one.invalid"])
        uris = [ln for ln in self.build("uris", "bob").splitlines() if ln.strip()]
        self.assertEqual(len(uris), 1)
        self.assertIn("@one.invalid:", uris[0])

    def test_disabled_dedicated_rejected_all_formats(self):
        for kind in ("links", "uris", "singbox", "clash"):
            with self.subTest(kind=kind), self.assertRaises(ValueError):
                self.build(kind, "aaa-inactive")

    def parse(self, body):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "modules").mkdir()
            (root / "modules/users.nix").write_text("{ lib, ... }: {\n  baxian.proxy.users = {\n" + body + "\n  };\n}")
            with patch.object(cc, "REPO", root):
                return cc.load_users()

    def test_repo_default_users_nix_parses(self):
        default_user = (fleet_yaml.load(ROOT / "fleet.yaml").get("site") or {}).get("default_user")
        self.assertTrue(default_user, "fleet.yaml 缺少 site.default_user")
        users = cc.load_users()
        self.assertIn(default_user, users)
        self.assertTrue(users[default_user]["enabled"])

    def test_nix_attrs_preserves_hash_and_escapes_in_strings(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "node.nix"
            p.write_text(
                '{ ... }: {\n'
                '  baxian.proxy = {\n'
                '    tag = "SG #1 \\"vip\\" \\${x} \\\\ node; reality = false; realityPort = 999;"; # trailing comment\n'
                '    realityPort = 443; # inline comment\n'
                '    tuic = false;\n'
                '  };\n'
                '}\n',
                encoding="utf-8",
            )
            attrs = cc.nix_attrs(p)
            self.assertEqual(attrs["tag"], 'SG #1 "vip" ${x} \\ node; reality = false; realityPort = 999;')
            self.assertEqual(attrs["realityPort"], 443)
            self.assertNotIn("reality", attrs)
            self.assertFalse(attrs["tuic"])

    def test_missing_user_creds_rejected_for_all_formats(self):
        self.secrets["users"].pop("shared")
        for kind in ("links", "uris", "singbox", "clash"):
            with self.subTest(build=kind), self.assertRaisesRegex(ValueError, "凭据"):
                self.build(kind, "shared")
        for fmt in ("all", "links", "singbox", "clash", "uris"):
            with self.subTest(cli_format=fmt), tempfile.TemporaryDirectory() as tmp, \
                    patch.object(cc, "REPO", Path(tmp)), \
                    patch.object(cc, "load_hosts", return_value=self.hosts), \
                    patch.object(cc, "deployed", return_value=True), \
                    patch.object(cc, "load_users", return_value=self.users), \
                    patch.object(cc, "load_secrets", return_value=self.secrets), \
                    patch.object(sys, "argv", ["client-config.py", "shared", "--format", fmt]), \
                    contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit):
                    cc.main()
                self.assertFalse((Path(tmp) / "build").exists())

    def test_empty_outbounds_and_naive_only_clash_rejected(self):
        # 1) 用户协议与节点协议完全无交集：所有格式都应拒绝，不生成空 url-test
        self.users["shared"]["protocols"] = ["tuic"]
        for h in self.hosts.values():
            h["protocols"] = {"reality", "hysteria2"}
        for kind in ("links", "uris", "singbox", "clash"):
            with self.subTest(no_overlap=kind), self.assertRaises(ValueError):
                self.build(kind, "shared")

        # 2) 仅开 naive 时：singbox/links 正常，clash 明确报错；--format all 跳过 clash.yaml 不写非法空组
        self.users["shared"]["protocols"] = ["naive"]
        for h in self.hosts.values():
            h["protocols"] = {"naive"}
        self.assertTrue(self.build("singbox", "shared")["outbounds"])
        with self.assertRaisesRegex(ValueError, "Clash"):
            self.build("clash", "shared")

        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(cc, "REPO", Path(tmp)), \
                patch.object(cc, "load_hosts", return_value=self.hosts), \
                patch.object(cc, "deployed", return_value=True), \
                patch.object(cc, "load_users", return_value=self.users), \
                patch.object(cc, "load_secrets", return_value=self.secrets):
            with patch.object(sys, "argv", ["client-config.py", "shared", "--format", "clash"]), \
                    contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit):
                    cc.main()
            self.assertFalse((Path(tmp) / "build").exists())

            err_buf = io.StringIO()
            with patch.object(sys, "argv", ["client-config.py", "shared", "--format", "all"]), \
                    contextlib.redirect_stdout(io.StringIO()), \
                    contextlib.redirect_stderr(err_buf):
                cc.main()
            outdir = Path(tmp) / "build/shared"
            self.assertTrue((outdir / "sing-box.json").exists())
            self.assertTrue((outdir / "links.txt").exists())
            self.assertTrue((outdir / "uris.txt").exists())
            self.assertFalse((outdir / "clash.yaml").exists())
            self.assertIn("跳过 clash.yaml", err_buf.getvalue())

    def test_sops_json_falls_back_to_default_age_key_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            key = home / ".config/sops/age/keys.txt"
            key.parent.mkdir(parents=True)
            key.write_text("# stub\n", encoding="utf-8")
            seen = {}

            def fake_run(cmd, *, env=None, **kwargs):
                seen["env"] = dict(env or {})
                return subprocess.CompletedProcess(cmd, 0, stdout='{"ok": true}', stderr="")

            clean_env = {k: v for k, v in os.environ.items() if k != "SOPS_AGE_KEY_FILE"}
            with patch.dict(os.environ, clean_env, clear=True), \
                    patch.object(Path, "home", return_value=home), \
                    patch.object(cc.subprocess, "run", side_effect=fake_run):
                self.assertEqual(cc.sops_json(Path("/fake/secrets.sops.yaml")), {"ok": True})
                self.assertEqual(seen["env"].get("SOPS_AGE_KEY_FILE"), str(key))

            # 若调用方显式指定了 SOPS_AGE_KEY_FILE，则不被覆盖
            explicit = str(home / "custom.txt")
            with patch.dict(os.environ, {**clean_env, "SOPS_AGE_KEY_FILE": explicit}, clear=True), \
                    patch.object(Path, "home", return_value=home), \
                    patch.object(cc.subprocess, "run", side_effect=fake_run):
                cc.sops_json(Path("/fake/secrets.sops.yaml"))
                self.assertEqual(seen["env"].get("SOPS_AGE_KEY_FILE"), explicit)

    def test_boolean_whitespace_comments_and_strings(self):
        users = self.parse('''    alice = {
      note = "# dedicatedInbound = false; enable = true; } /*";
      dedicatedInbound/* comment */=\ntrue;
      enable=false;
    };
    bob = {
      # dedicatedInbound = true; enable = false;
      /* dedicatedInbound = true; enable = false; */
      note = "dedicatedInbound = true; enable = false; protocols = [ ]";
    };''')
        self.assertTrue(users["alice"]["dedicated"])
        self.assertFalse(users["alice"]["enabled"])
        self.assertEqual(users["bob"], perm())

    def test_literal_multiline_and_escaped_interpolation_notes(self):
        for note in ['"line one\nline two"', r'"literal \${value}"',
                     r'"quote \" # enable=false; dedicatedInbound=true;"']:
            with self.subTest(note=note):
                self.assertEqual(self.parse("alice={note=" + note + ";};")["alice"], perm())
        with self.assertRaises(ValueError):
            self.parse(r'alice={note="\\${value}";};')

    def test_expires_null_is_allowed(self):
        users = self.parse('''    alice = { expires = null; };
    bob = { expires = "2026-12-31"; note = "x"; };''')
        self.assertEqual(users["alice"], perm())
        self.assertEqual(users["bob"], perm())
        with self.assertRaises(ValueError):
            self.parse("alice={note=null;};")

    def test_compact_users_and_protocols(self):
        users = self.parse('bob={dedicatedInbound=true;protocols=["tuic"];}; alice={};')
        self.assertEqual(users["bob"]["protocols"], ["tuic"])
        self.assertEqual(users["alice"], perm())

    def test_unsupported_expressions_rejected(self):
        for field in ("enable = lib.mkForce false;", "dedicatedInbound = (true);",
                      'protocols = lib.mkDefault [ "hysteria2" ];',
                      "enable = true && false;", "enable = true; enable = false;",
                      'note = "${builtins.toString true}";'):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.parse("    alice = {\n      " + field + "\n    };")

    def test_disabled_rejected_before_secrets_or_writes(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(cc, "REPO", Path(tmp)), \
                patch.object(cc, "load_hosts", return_value=self.hosts), \
                patch.object(cc, "deployed", return_value=True), \
                patch.object(cc, "load_users", return_value=self.users), \
                patch.object(cc, "load_secrets", side_effect=AssertionError("must not decrypt")), \
                patch.object(sys, "argv", ["client-config.py", "aaa-inactive"]), \
                contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                cc.main()
            self.assertFalse((Path(tmp) / "build").exists())

    def test_outer_expressions_rejected(self):
        table = "baxian.proxy.users = { alice = { dedicatedInbound=true; }; };"
        sources = [
            "{ lib, ... }: lib.mkIf false { " + table + " }",
            "{ lib, ... }: { " + table + " } // { baxian.proxy.users.alice.enable=false; }",
            "{ lib, ... }: let ignored = { " + table + " }; in {}",
            "{ lib, ... }: lib.mkMerge [ { " + table +
            " } { baxian.proxy.users.alice.enable = lib.mkForce false; } ]",
        ]
        for source in sources:
            with self.subTest(source=source), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "modules").mkdir()
                (root / "modules/users.nix").write_text(source)
                with patch.object(cc, "REPO", root), self.assertRaises(ValueError):
                    cc.load_users()

    @unittest.skipUnless(shutil.which("sing-box"), "sing-box not installed")
    def test_native_singbox_check_on_shared_and_dedicated(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for user in ("shared", "bob"):
                sb = self.build("singbox", user)
                # 只校验代理出站结构，避免离线环境下载远端 rule-set
                minimal = {"outbounds": [o for o in sb["outbounds"] if "server" in o]}
                p = root / f"{user}.json"
                p.write_text(json.dumps(minimal))
                res = subprocess.run(["sing-box", "check", "-c", str(p)], capture_output=True, text=True, timeout=20)
                if res.returncode != 0 and "cronet: library not found" in (res.stderr or ""):
                    # Linux 官方 sing-box 二进制未内置可选 libcronet.so 时，仍严格校验其余全部协议出站
                    minimal["outbounds"] = [o for o in minimal["outbounds"] if o.get("type") != "naive"]
                    self.assertTrue(minimal["outbounds"])
                    p.write_text(json.dumps(minimal))
                    res = subprocess.run(["sing-box", "check", "-c", str(p)], capture_output=True, text=True, timeout=20)
                self.assertEqual(res.returncode, 0, res.stderr)

    def test_ip_only_ipv4_and_ipv6_configs_and_uri_brackets(self):
        self.hosts = {
            "v4node": dict(
                domain="", ip="203.0.113.10", tag="SG IPv4", dedicated_base=31000,
                reality_port=443, hy2_port=30000, hop_start=30000, hop_end=30030,
                tuic_port=30443, naive_port=443,
                public_key="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                short_id="0123456789abcdef", handshake="example.invalid",
                # 即使误带 hysteria2/tuic/naive，无域名节点也不得产出依赖 TLS 证书的协议
                protocols=set(PROTOCOLS),
            ),
            "v6node": dict(
                domain="", ip="[2001:0db8::1]", tag="JP IPv6", dedicated_base=32000,
                reality_port=443, hy2_port=30000, hop_start=30000, hop_end=30030,
                tuic_port=30443, naive_port=443,
                public_key="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                short_id="0123456789abcdef", handshake="example.invalid",
                protocols={"reality"},
            ),
        }
        self.secrets["hosts"] = {"v4node": None}

        sb = self.build("singbox", "shared")
        outs = [o for o in sb["outbounds"] if "server" in o]
        self.assertEqual(len(outs), 2)
        self.assertTrue(all(o["type"] == "vless" for o in outs))
        self.assertEqual([o["server"] for o in outs], ["203.0.113.10", "2001:db8::1"])

        clash = self.clash("shared")
        self.assertEqual(len(clash["proxies"]), 2)
        self.assertTrue(all(p["type"] == "vless" for p in clash["proxies"]))
        self.assertEqual([p["server"] for p in clash["proxies"]], ["203.0.113.10", "2001:db8::1"])

        uris = [ln for ln in self.build("uris", "shared").splitlines() if ln.strip()]
        self.assertEqual(len(uris), 2)
        self.assertIn("@203.0.113.10:443?", uris[0])
        self.assertIn("@[2001:db8::1]:443?", uris[1])
        self.assertEqual(urlsplit(uris[1]).hostname, "2001:db8::1")
        self.assertEqual(urlsplit(uris[1]).port, 443)

        if shutil.which("sing-box"):
            with tempfile.TemporaryDirectory() as tmp:
                p = Path(tmp) / "ip-only.json"
                p.write_text(json.dumps({"outbounds": outs}))
                res = subprocess.run(["sing-box", "check", "-c", str(p)], capture_output=True, text=True, timeout=20)
                self.assertEqual(res.returncode, 0, res.stderr)

        # 全员纯 IP 节点时，专属入站用户（依赖 Hysteria2 域名证书）应明确拒绝
        with self.assertRaises(ValueError):
            self.build("singbox", "bob")

    def test_dedicated_inbound_skips_ip_only_hosts_in_mixed_fleet(self):
        self.hosts["ipnode"] = dict(
            domain="", ip="203.0.113.55", tag="IP Node", dedicated_base=33000,
            reality_port=443, hy2_port=30000, hop_start=30000, hop_end=30030,
            tuic_port=30443, naive_port=443,
            public_key="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            short_id="0123456789abcdef", handshake="example.invalid",
            protocols={"reality"},
        )
        sb = self.build("singbox", "bob")
        outs = [o for o in sb["outbounds"] if "server" in o]
        self.assertEqual([o["server"] for o in outs], ["one.invalid", "two.invalid"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
