#!/usr/bin/env python3
"""用假命令跑 modules/proxy-sm.nix 里的 baxian-render-config --check（离线，不碰真凭据）。"""
import json
import os
import re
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

    def test_base_sm_preactivation_assertion_names_have_no_spaces(self):
        base_src = (ROOT / "modules/base-sm.nix").read_text(encoding="utf-8")
        names = re.findall(r'preActivationAssertions[\s\S]*?name\s*=\s*"([^"]+)"', base_src)
        self.assertTrue(names)
        for n in re.findall(r'^\s+name\s*=\s*"([^"]+)";', base_src, re.M):
            self.assertNotRegex(n, r"\s", f"system-manager preActivationAssertions.name 不可含空格: {n!r}")

    def test_host_firewall_open_ufw_behavior(self):
        nix_src = SRC.read_text(encoding="utf-8")
        # 单端口区间 r.from == r.to 必须折叠为单端口而非 port-port
        self.assertIn("if r.from == r.to then toString r.from", nix_src)
        start = nix_src.index('hostFirewallOpen = pkgs.writeShellScriptBin "baxian-host-firewall-open" \'\'\n')
        body = nix_src[nix_src.index("''\n", start) + 3:]
        body = body[:body.index("\n  '';")]
        script = (body
                  .replace('${lib.concatStringsSep " " hostPorts.tcp}', "443")
                  .replace('${lib.concatStringsSep " " hostPorts.udp}', "30000 30001-30030 31000")
                  .replace("${pkgs.systemd}/bin/systemctl", "/bin/false")
                  .replace("${pkgs.gnugrep}/bin/grep", "grep")
                  .replace("''${", "${")
                  .replace("/usr/bin/firewall-cmd", "/nonexistent/firewall-cmd")
                  .replace("/usr/sbin/iptables", "/nonexistent/iptables")
                  .replace("/usr/sbin/ip6tables", "/nonexistent/ip6tables"))
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            fake_ufw = t / "ufw"
            fake_ufw.write_text(
                f'''#!/bin/bash
echo "LC_ALL=${{LC_ALL:-}} :: $*" >> "{t}/ufw.calls"
if [ "$1" = status ]; then
  [ "${{LC_ALL:-}}" = C ] && echo "Status: active" || echo "状态：激活"
  exit 0
fi
if [ "${{UFW_FAIL:-0}}" = 1 ]; then
  echo "ERROR: bad rule" >&2
  exit 1
fi
exit 0
''',
                encoding="utf-8",
            )
            fake_ufw.chmod(0o755)
            patched = script.replace("/usr/sbin/ufw", str(fake_ufw))
            r_ok = subprocess.run(["/bin/bash", "-c", patched], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            calls = (t / "ufw.calls").read_text(encoding="utf-8").splitlines()
            self.assertIn("LC_ALL=C :: allow 443/tcp", calls)
            self.assertIn("LC_ALL=C :: allow 30000/udp", calls)
            self.assertIn("LC_ALL=C :: allow 30001:30030/udp", calls)
            self.assertIn("LC_ALL=C :: allow 31000/udp", calls)
            self.assertIn("ufw 已放行", r_ok.stdout)

            # ufw 返回失败时不得静默打印"ufw 已放行"，应告警
            r_fail = subprocess.run(
                ["/bin/bash", "-c", patched],
                env=dict(os.environ, UFW_FAIL="1"),
                capture_output=True, text=True,
            )
            self.assertNotIn("ufw 已放行", r_fail.stdout)
            self.assertIn("放行失败", r_fail.stderr)

    def test_builtin_skills_autodiscovery_and_links(self):
        expected = {"baxian-setup", "baxian-users", "baxian-ops", "baxian-cloudflare"}
        skills_dir = ROOT / "skills"
        found = {p.name for p in skills_dir.iterdir() if p.is_dir() and (p / "SKILL.md").is_file()}
        self.assertEqual(found, expected)
        for name in sorted(expected):
            skill_md = skills_dir / name / "SKILL.md"
            text = skill_md.read_text(encoding="utf-8")
            self.assertRegex(text, rf"^---\nname:\s*{re.escape(name)}\ndescription:\s*.+\n---")
            for auto_dir in (ROOT / ".agents/skills", ROOT / ".claude/skills"):
                link = auto_dir / name
                self.assertTrue(link.is_symlink(), f"缺少自动发现软链: {link}")
                self.assertEqual(os.readlink(link), f"../../skills/{name}")
                self.assertTrue((link / "SKILL.md").is_file(), f"软链指向无效: {link}")
        # 校验 README / AGENTS / skills 以及通过 .agents/skills、.claude/skills 软链访问时的词法相对链接都有效
        md_files = [ROOT / "README.md", ROOT / "AGENTS.md"] + sorted(skills_dir.rglob("*.md"))
        for name in sorted(expected):
            for auto_dir in (ROOT / ".agents/skills", ROOT / ".claude/skills"):
                md_files.append(auto_dir / name / "SKILL.md")
        for md in md_files:
            content = md.read_text(encoding="utf-8")
            for m in re.finditer(r"\[[^\]]+\]\(([^)]+)\)", content):
                target = m.group(1).split("#", 1)[0].strip()
                if not target or target.startswith(("http://", "https://", "mailto:")):
                    continue
                # 同时检查词法路径（不提前解引用软链）与真实路径
                lexical = Path(os.path.normpath(os.path.join(str(md.parent), target)))
                self.assertTrue(lexical.exists(), f"{md.relative_to(ROOT)} 存在词法断链: {target} -> {lexical}")
                self.assertTrue((md.parent / target).resolve().exists(), f"{md.relative_to(ROOT)} 存在断链: {target}")

    def test_scripts_security_and_audit_log_udp(self):
        # fleet-status.sh: 禁用 accept-new，转义 DOMAIN，支持 --help
        fs_src = (ROOT / "scripts/fleet-status.sh").read_text(encoding="utf-8")
        self.assertNotIn("accept-new", fs_src)
        self.assertIn("printf -v q_domain '%q'", fs_src)
        r_help = subprocess.run(["/bin/bash", str(ROOT / "scripts/fleet-status.sh"), "--help"], capture_output=True, text=True)
        self.assertEqual(r_help.returncode, 0)

        # patch-host.sh: set -u 下不得裸展开 $PRETTY_NAME 或 $VERSION_ID
        ph_src = (ROOT / "scripts/patch-host.sh").read_text(encoding="utf-8")
        self.assertNotRegex(ph_src, r"\$PRETTY_NAME\b")
        self.assertNotRegex(ph_src, r"\$VERSION_ID\b")

        # audit-log.py: 同时解析 TCP 与 UDP/Hysteria2 (packet) 连接日志
        import importlib.util
        spec = importlib.util.spec_from_file_location("audit_log", ROOT / "scripts/audit-log.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        sample = (
            "INFO[0001] [alice] inbound connection to example.com:443\n"
            "INFO[0002] [alice] inbound packet connection to 1.1.1.1:443\n"
            "INFO[0003] [bob] inbound packet connection to quic.example.invalid:443\n"
        )
        parsed = mod.parse(sample)
        self.assertEqual(parsed["alice"]["example.com"], 1)
        self.assertEqual(parsed["alice"]["1.1.1.1"], 1)
        self.assertEqual(parsed["bob"]["quic.example.invalid"], 1)

    def test_architecture_and_oss_hygiene(self):
        # 开源必需文件：LICENSE 与 GitHub Actions CI
        self.assertTrue((ROOT / "LICENSE").is_file())
        self.assertTrue((ROOT / ".github/workflows/ci.yml").is_file())
        # proxy-sm.nix：不开多余的 ip_forward / IPv6 forwarding（防破 SLAAC），且给 sing-box 配 OOM 保护
        sm_src = SRC.read_text(encoding="utf-8")
        self.assertNotIn("ip_forward", sm_src)
        self.assertNotIn("conf.all.forwarding", sm_src)
        self.assertIn("OOMScoreAdjust = -500;", sm_src)
        # proxy-lib.nix：显式公网 DNS 防 hijack-dns/resolve 探测宿主 VPC 内网 DNS
        lib_src = (ROOT / "modules/proxy-lib.nix").read_text(encoding="utf-8")
        self.assertIn('default_domain_resolver = "public-dns";', lib_src)
        # deploy.sh：构建进程低优先级 OOM、Nix 磁盘自动保护、关闭 Determinate 遥测
        dep_src = (ROOT / "scripts/deploy.sh").read_text(encoding="utf-8")
        self.assertIn("OOMScoreAdjust=500", dep_src)
        self.assertIn("auto-optimise-store = true", dep_src)
        self.assertIn("--diagnostic-endpoint", dep_src)
        # client-config.py：缺少凭据时提示 --write-sops 而非裸跑打印明文
        cc_src = (ROOT / "scripts/client-config.py").read_text(encoding="utf-8")
        self.assertIn("--write-sops", cc_src)
        # keygen.sh：拒绝多行用户名和把 --write-sops 误吃成用户名
        for bad_args in (["--user", "bob\nBAD!", "--write-sops"], ["--user", "--write-sops"]):
            with self.subTest(args=bad_args):
                r = subprocess.run(["/bin/bash", str(ROOT / "scripts/keygen.sh"), *bad_args], capture_output=True, text=True)
                self.assertNotEqual(r.returncode, 0)
        # README.md 不残留未替换占位地址、术语「首次求值」或多余的私有仓库提示
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        self.assertNotIn("<本仓库地址>", readme)
        self.assertNotIn("<repo-url>", readme)
        self.assertIn("首次搭建需等几分钟", readme)
        self.assertNotIn("首次求值", readme)
        self.assertNotIn("私有仓库", readme)
        self.assertNotIn("private GitHub repo", readme)
        self.assertNotIn("严禁在对话里打印", readme)
        self.assertNotIn("Never print private keys", readme)
        self.assertNotIn("AI 不会把任何密码或配置内容打印进聊天记录", readme)
        self.assertNotIn("never printed in AI chat logs", readme)
        self.assertGreaterEqual(readme.count("skills/baxian-setup/references/client-setup.md"), 4)
        client_guide = ROOT / "skills/baxian-setup/references/client-setup.md"
        self.assertTrue(client_guide.is_file())
        guide_text = client_guide.read_text(encoding="utf-8")
        self.assertNotIn("sing-box VT", guide_text)
        for token in ("links.txt", "clash.yaml", "sing-box.json", "/baxian-cloudflare"):
            self.assertIn(token, guide_text)
        # 内部给 AI 执行用的零明文红线必须保留在 AGENTS.md 与 Skills 中
        self.assertIn("零明文密钥输出", (ROOT / "AGENTS.md").read_text(encoding="utf-8"))
        setup_skill = (ROOT / "skills/baxian-setup/SKILL.md").read_text(encoding="utf-8")
        users_skill = (ROOT / "skills/baxian-users/SKILL.md").read_text(encoding="utf-8")
        ops_skill = (ROOT / "skills/baxian-ops/SKILL.md").read_text(encoding="utf-8")
        cf_skill = (ROOT / "skills/baxian-cloudflare/SKILL.md").read_text(encoding="utf-8")
        self.assertIn("零明文输出红线", setup_skill)
        self.assertIn("严禁打印任何凭据或客户端配置内容", users_skill)
        self.assertIn("严禁输出任何敏感明文", ops_skill)
        self.assertIn("零明文输出", cf_skill)
        self.assertIn("references/client-setup.md", setup_skill)
        for skill_text in (users_skill, ops_skill, cf_skill):
            self.assertIn("../baxian-setup/references/client-setup.md", skill_text)
        # proxy-lib.nix：无域名 IP 直连模式护栏（hasRealDomain / needsAcme / 非空 inbounds / dedicatedList 门控）
        self.assertIn("hasRealDomain", lib_src)
        self.assertIn("needsAcme", lib_src)
        self.assertIn("inbounds != [ ]", lib_src)
        self.assertIn("(hasRealDomain cfg.domain) && cfg.protocols.hysteria2", lib_src)
        # install-deps.sh 存在且可执行
        inst = ROOT / "scripts/install-deps.sh"
        self.assertTrue(inst.is_file() and os.access(inst, os.X_OK))


if __name__ == "__main__":
    unittest.main(verbosity=2)
