#!/usr/bin/env python3
"""仓库脱敏与安全卫生扫描。

用途：
  1. 任何时候（默认模式）：阻断明文私钥、未加密的 secrets/*.yaml、本机绝对路径等泄露风险。
  2. 模板发布前（--template）：额外检查模板中不应残留真实公网 IP、真实 age1 公钥、
     真实 SSH host key、Cloudflare ID 或已移除模块的残留引用。
  3. 维护者发版前可用 --extra-deny-file <本地忽略清单> 追加个人关键词扫描（清单本身不入库）。

退出码：0 表示通过，1 表示发现问题。
"""

from __future__ import annotations

import argparse
import ipaddress
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_yaml  # noqa: E402

SKIP_DIRS = {".git", "build", "out", "reports", "__pycache__", "node_modules", ".direnv"}
BINARY_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".ico", ".pdf", ".zip", ".gz", ".tar", ".wasm"}

# 允许出现的非敏感 IPv4（RFC1918 / RFC5737 文档示例 / 回环 / 链路本地 / CGNAT 测试用例 / 公共 DNS）
ALLOWED_PUBLIC_IPS = {
    "1.1.1.1",
    "8.8.8.8",
    "9.9.9.9",
    "223.5.5.5",
    "119.29.29.29",
    "100.63.255.255",   # CGNAT 边界单测
    "100.128.0.0",      # CGNAT 边界单测
    "100.100.100.200",  # 云元数据单测
    "100.100.2.136",    # 云内网 DNS 单测
}

IPV4_RE = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
AGE_PUB_RE = re.compile(r"\bage1[0-9a-z]{58}\b")
AGE_SEC_RE = re.compile(r"AGE-SECRET-KEY-[A-Z0-9]{20,}")
PEM_KEY_RE = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")
SSH_HOSTKEY_RE = re.compile(r"ssh-ed25519\s+AAAAC3NzaC1lZDI1NTE5[A-Za-z0-9+/=]{20,}")
LOCAL_HOME_RE = re.compile(r"(?:/Users/[A-Za-z0-9._-]+/|/home/[A-Za-z0-9._-]+/)")
CF_HEX32_RE = re.compile(r'(?:ACCOUNT|ZONE|cloudflare_account_id|cloudflare_zone_id)[^\n]{0,20}["\']?[0-9a-f]{32}["\']?')
CF_AUD64_RE = re.compile(r'(?:ACCESS_AUD|access_aud)[^\n]{0,20}["\']?[0-9a-f]{64}["\']?')
LEGACY_REF_RE = re.compile(r"\bselfhosted/", re.IGNORECASE)


def is_safe_ip(ip_str: str) -> bool:
    if ip_str in ALLOWED_PUBLIC_IPS:
        return True
    try:
        ip = ipaddress.IPv4Address(ip_str)
    except ipaddress.AddressValueError:
        return True
    if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_unspecified or ip.is_reserved:
        return True
    # RFC 5737 TEST-NET-1/2/3 & RFC 6598 CGNAT & RFC 2544 benchmarking (198.18.0.0/15)
    for net in (
        "192.0.2.0/24",
        "198.51.100.0/24",
        "203.0.113.0/24",
        "100.64.0.0/10",
        "198.18.0.0/15",
    ):
        if ip in ipaddress.IPv4Network(net):
            return True
    return False


def iter_files(root: Path):
    for p in sorted(root.rglob("*")):
        if any(part in SKIP_DIRS for part in p.parts):
            continue
        if not p.is_file() or p.suffix.lower() in BINARY_EXTS:
            continue
        yield p


def load_extra_patterns(path: Path) -> list[re.Pattern]:
    pats = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        pats.append(re.compile(line, re.IGNORECASE))
    return pats


def scan(root: Path, template_mode: bool, extra_pats: list[re.Pattern]) -> list[str]:
    findings: list[str] = []

    # 1. 检查 secrets/ 目录是否有未加密文件
    sec_dir = root / "secrets"
    if sec_dir.is_dir():
        for f in sorted(sec_dir.rglob("*")):
            if not f.is_file():
                continue
            rel = f.relative_to(root).as_posix()
            if f.name.endswith(".example.yaml") or f.name.endswith(".example.yml"):
                continue
            if template_mode:
                findings.append(f"{rel}: 模板仓库不应包含真实 secrets 文件")
                continue
            text = f.read_text(encoding="utf-8", errors="replace")
            if "ENC[" not in text:
                findings.append(f"{rel}: secrets 文件缺少 ENC[，疑似明文未加密！")

    # 2. 模板模式下检查不应提交真实 .sops.yaml 或真实 hosts-sm/*.nix
    if template_mode:
        if (root / ".sops.yaml").exists():
            findings.append(".sops.yaml: 模板仓库应只保留 .sops.yaml.example，真实 .sops.yaml 由 init.sh 生成")
        hosts_dir = root / "hosts-sm"
        if hosts_dir.is_dir():
            for f in sorted(hosts_dir.glob("*.nix")):
                findings.append(f"{f.relative_to(root).as_posix()}: 模板仓库不应包含真实主机 .nix 文件")

    # 3. 逐文件扫描内容
    for f in iter_files(root):
        rel = f.relative_to(root).as_posix()
        try:
            text = f.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue

        for lineno, line in enumerate(text.splitlines(), 1):
            if AGE_SEC_RE.search(line) and "AGE-SECRET-KEY-FAKE" not in line:
                findings.append(f"{rel}:{lineno}: 检测到 age 私钥（AGE-SECRET-KEY-）")
            if PEM_KEY_RE.search(line):
                findings.append(f"{rel}:{lineno}: 检测到 PEM 私钥头")
            if LOCAL_HOME_RE.search(line):
                findings.append(f"{rel}:{lineno}: 检测到本机绝对路径（{LOCAL_HOME_RE.search(line).group(0)}）")

            if template_mode:
                if AGE_PUB_RE.search(line):
                    findings.append(f"{rel}:{lineno}: 模板中检测到真实 age1 公钥")
                if SSH_HOSTKEY_RE.search(line):
                    findings.append(f"{rel}:{lineno}: 模板中检测到真实 SSH ed25519 host key")
                if CF_HEX32_RE.search(line):
                    findings.append(f"{rel}:{lineno}: 模板中检测到疑似 Cloudflare 32 位 ID")
                if CF_AUD64_RE.search(line):
                    findings.append(f"{rel}:{lineno}: 模板中检测到疑似 Cloudflare Access AUD")
                if rel != "scripts/check-sanitized.py" and LEGACY_REF_RE.search(line):
                    findings.append(f"{rel}:{lineno}: 检测到已剔除模块残留引用（{LEGACY_REF_RE.search(line).group(0)}）")
                for ip_m in IPV4_RE.finditer(line):
                    ip_str = ip_m.group(0)
                    if not is_safe_ip(ip_str):
                        findings.append(f"{rel}:{lineno}: 模板中检测到非示例公网 IPv4（{ip_str}）")

            for pat in extra_pats:
                if pat.search(line):
                    findings.append(f"{rel}:{lineno}: 命中额外禁止规则 /{pat.pattern}/")

    return findings


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="仓库脱敏与安全卫生扫描")
    ap.add_argument("--root", type=Path, default=REPO, help="待扫描目录（默认仓库根目录）")
    ap.add_argument("--template", action="store_true",
                    help="模板严格模式（禁止任何真实 age 公钥、公网 IP、Cloudflare ID、.sops.yaml、hosts-sm/*.nix）")
    ap.add_argument("--auto-template", action="store_true",
                    help="若 fleet.yaml 的 base_domain 仍是 example.com，自动启用 --template")
    ap.add_argument("--extra-deny-file", type=Path,
                    help="可选：外部正则黑名单文件（每行一条正则，用于发版前追加个人关键词检查）")
    args = ap.parse_args(argv)

    template_mode = args.template
    if args.auto_template and not template_mode:
        fy = args.root / "fleet.yaml"
        if fy.exists():
            try:
                site = (fleet_yaml.load(fy) or {}).get("site") or {}
                if site.get("base_domain") == "example.com":
                    template_mode = True
            except Exception:
                pass

    extra = load_extra_patterns(args.extra_deny_file) if args.extra_deny_file else []
    findings = scan(args.root, template_mode=template_mode, extra_pats=extra)
    mode_label = "模板严格模式" if template_mode else "常规安全模式"
    if findings:
        print(f"❌ 安全脱敏扫描失败（{mode_label}，共 {len(findings)} 项）：", file=sys.stderr)
        for item in findings:
            print(f"  - {item}", file=sys.stderr)
        return 1
    print(f"✅ 安全脱敏扫描通过（{mode_label}）")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
