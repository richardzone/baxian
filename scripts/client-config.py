#!/usr/bin/env python3
"""生成客户端配置。

    ./scripts/client-config.py                      # 默认主用户（fleet.yaml site.default_user）
    ./scripts/client-config.py guest-alice          # 指定访客，按其权限生成
    ./scripts/client-config.py --format links       # 只要分享链接

输出到 build/<用户名>/（--out-dir 可换目录；smoke-test.sh 用自己的临时目录）：
    links.txt           分享链接，可粘进任意客户端导入
    sing-box.json       sing-box / SFI / SFA 完整配置，带国内直连分流（tun + mixed）
    clash.yaml          Clash Meta（mihomo）配置
    uris.txt            纯分享链接（不带注释），订阅用

⚠️ 产物含明文凭据。build/ 已被 .gitignore 排除；
   发给别人时用端到端加密的渠道，不要走明文邮件或聊天。
"""

import argparse
import ipaddress
import json
import os
import re
import subprocess
import sys
import urllib.parse
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SECRETS = REPO / "secrets" / "secrets.sops.yaml"
HOST_SECRETS = REPO / "secrets" / "hosts"
sys.path.insert(0, str(REPO / "scripts"))
import fleet_yaml  # noqa: E402


_NIX_STRIP_RE = re.compile(r'"(?:\\.|[^"\\])*"|#[^\n]*|/\*.*?\*/', re.DOTALL)


def _unescape_nix_str(raw: str) -> str:
    escapes = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "$": "$"}
    out, i = [], 0
    while i < len(raw):
        if raw[i] == "\\" and i + 1 < len(raw) and raw[i + 1] in escapes:
            out.append(escapes[raw[i + 1]])
            i += 2
        else:
            out.append(raw[i])
            i += 1
    return "".join(out)


def nix_attrs(path):
    text = path.read_text(encoding="utf-8")
    text = _NIX_STRIP_RE.sub(lambda m: m.group(0) if m.group(0).startswith('"') else "", text)
    attrs = {}
    for m in re.finditer(r'(\w+)\s*=\s*"((?:\\.|[^"\\])*)"\s*;', text):
        attrs[m.group(1)] = _unescape_nix_str(m.group(2))
    # 先把字符串字面量替换为空串再匹配数字和布尔，避免字符串内容（如 tag = "SG #1; reality = false;"）误覆盖属性
    text_no_str = re.sub(r'"(?:\\.|[^"\\])*"', '""', text)
    for m in re.finditer(r"(\w+)\s*=\s*(\d+)\s*;", text_no_str):
        attrs.setdefault(m.group(1), int(m.group(2)))
    for m in re.finditer(r"(\w+)\s*=\s*(true|false)\s*;", text_no_str):
        attrs.setdefault(m.group(1), m.group(2) == "true")
    return attrs


def is_ip_literal(addr: str) -> bool:
    if not addr:
        return False
    raw = addr[1:-1] if addr.startswith("[") and addr.endswith("]") else addr
    try:
        ipaddress.ip_address(raw)
        return True
    except ValueError:
        return False


def host_server(h: dict) -> str:
    raw = (h.get("domain") or h.get("ip") or "").strip()
    if not raw:
        return ""
    unwrapped = raw[1:-1] if raw.startswith("[") and raw.endswith("]") else raw
    try:
        return str(ipaddress.ip_address(unwrapped))
    except ValueError:
        return raw


def has_real_domain(h: dict) -> bool:
    d = (h.get("domain") or "").strip()
    return bool(d) and not is_ip_literal(d)


def uri_host(addr: str) -> str:
    return f"[{addr}]" if ":" in addr and not (addr.startswith("[") and addr.endswith("]")) else addr


def deployed(h):
    """节点是否进订阅：REALITY 公钥已生成、具备域名或公网 IP，且 fleet.yaml 里 status 是 live。"""
    if not h["public_key"] or "REPLACE" in h["public_key"] or not host_server(h):
        return False
    return h["status"] == "live" or os.environ.get("BAXIAN_INCLUDE_PENDING") == "1"


def load_hosts():
    if subprocess.run([sys.executable, str(REPO / "scripts" / "fleet_yaml.py"), "--check-json"]).returncode:
        sys.exit(1)
    fleet = fleet_yaml.nix_export(fleet_yaml.load())["hosts"]
    hosts = {}
    for p in sorted((REPO / "hosts-sm").glob("*.nix")):
        if p.stem.startswith("_") or p.stem not in fleet:
            continue
        a = nix_attrs(p)
        f = fleet[p.stem]
        hosts[p.stem] = {
            "status": f["status"],
            "domain": a.get("domain", f.get("domain") or ""),
            "ip": f.get("ip") or "",
            "tag": a.get("tag", p.stem),
            "reality_port": int(a.get("realityPublicPort", a.get("realityPort", 443))),
            "hy2_port": int(a.get("hysteria2Port", 30000)),
            "hop_start": int(a.get("hysteria2HopStart", 30000)),
            "hop_end": int(a.get("hysteria2HopEnd", 30030)),
            "tuic_port": int(a.get("tuicPort", 30443)),
            "handshake": a.get("realityHandshake", "www.microsoft.com"),
            "short_id": a.get("realityShortId", ""),
            "public_key": a.get("realityPublicKey", ""),
            "dedicated_base": int(a.get("dedicatedPortBase", 31000)),
            "naive_port": int(a.get("naivePort", a.get("realityPort", 443))),
            "protocols": {pr for pr in ("reality", "hysteria2", "tuic", "naive")
                          if a.get(pr, True) is not False},
        }
    return hosts


def load_users():
    """读取受限的 Nix 字面量用户表；不求值表达式，也不从注释或字符串猜权限。"""
    text = (REPO / "modules" / "users.nix").read_text(encoding="utf-8")
    token_re = re.compile(r'\s+|\#[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|[A-Za-z_][A-Za-z0-9_\'-]*|.', re.DOTALL)
    tokens = [m.group() for m in token_re.finditer(text)
              if not m.group().isspace() and not m.group().startswith(("#", "/*"))]
    header = ["baxian", ".", "proxy", ".", "users", "=", "{"]
    starts = [i + len(header) for i in range(len(tokens))
              if tokens[i:i + len(header)] == header]
    if len(starts) != 1:
        raise ValueError("users.nix: 需要唯一的 baxian.proxy.users 字面量属性集")
    pos = starts[0]
    prefix = " ".join(tokens[:pos - len(header)])
    if not re.fullmatch(r"\{(?: [A-Za-z_][A-Za-z0-9_'\-]* ,)* \. \. \. \} : \{", prefix):
        raise ValueError("users.nix: 仅支持直接赋值的模块属性集")

    def take():
        nonlocal pos
        if pos >= len(tokens):
            raise ValueError("users.nix: 用户表未结束")
        token = tokens[pos]
        pos += 1
        return token

    def expect(wanted):
        if take() != wanted:
            raise ValueError("users.nix: 不支持的用户表达式或字段格式")

    def string(token):
        if len(token) < 2 or not token.startswith('"') or not token.endswith('"'):
            raise ValueError("users.nix: 仅支持无插值的普通字符串")
        value, i = [], 1
        escapes = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "$": "$"}
        while i < len(token) - 1:
            if token.startswith("${", i):
                raise ValueError("users.nix: 仅支持无插值的普通字符串")
            char = token[i]
            if char == "\\":
                i += 1
                if i >= len(token) - 1 or token[i] not in escapes:
                    raise ValueError("users.nix: 不支持的字符串转义")
                char = escapes[token[i]]
            value.append(char)
            i += 1
        return "".join(value)

    users = {}
    while True:
        name = take()
        if name == "}":
            break
        if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_'\-]*", name) or name in users:
            raise ValueError("users.nix: 不支持的用户名或重复用户")
        expect("=")
        expect("{")
        fields = {}
        while True:
            field = take()
            if field == "}":
                break
            if field in fields:
                raise ValueError("users.nix: 重复的用户字段")
            expect("=")
            value = take()
            if field in ("enable", "dedicatedInbound"):
                if value not in ("true", "false"):
                    raise ValueError(f"users.nix: {field} 仅支持 true / false 字面量")
                fields[field] = value == "true"
            elif field == "protocols":
                if value != "[":
                    raise ValueError("users.nix: protocols 仅支持字符串列表")
                fields[field] = []
                while (value := take()) != "]":
                    fields[field].append(string(value))
            elif field == "expires" and value == "null":
                fields[field] = None
            elif field in ("note", "expires"):
                fields[field] = string(value)
            else:
                raise ValueError("users.nix: 不支持的用户字段")
            expect(";")
        expect(";")
        users[name] = {
            "protocols": fields.get("protocols", ["reality", "hysteria2", "tuic", "naive"]),
            "dedicated": fields.get("dedicatedInbound", False),
            "enabled": fields.get("enable", True),
        }
    expect(";")
    if tokens[pos:] != ["}"]:
        raise ValueError("users.nix: 不支持用户表以外的模块表达式")
    return users


def dedicated_index(user, uperm, users=None):
    """与 proxy-lib.nix 一致：只对启用的 dedicated 用户按名字排序。"""
    if not uperm["dedicated"]:
        return None
    if not uperm["enabled"]:
        raise ValueError("停用的 dedicated 用户没有服务端端口，不能生成配置")
    if users is None:
        users = load_users()
    names = sorted(name for name, perm in users.items()
                   if perm["enabled"] and perm["dedicated"])
    if user not in names:
        raise ValueError("dedicated 用户不在启用的独立端口表中")
    return names.index(user)


def sops_json(path: Path) -> dict:
    env = os.environ.copy()
    if not env.get("SOPS_AGE_KEY_FILE"):
        default_key = Path.home() / ".config" / "sops" / "age" / "keys.txt"
        if default_key.is_file():
            env["SOPS_AGE_KEY_FILE"] = str(default_key)
    try:
        out = subprocess.run(["sops", "-d", "--output-type", "json", str(path)],
                             env=env, capture_output=True, text=True, check=True)
    except FileNotFoundError:
        sys.exit("找不到 sops 命令，可运行 ./scripts/install-deps.sh 自动安装（macOS 也可 brew install sops）")
    except subprocess.CalledProcessError as e:
        sys.exit(f"sops 解密 {path.name} 失败：{(e.stderr or '').strip()}")
    return json.loads(out.stdout)


def load_secrets():
    if not SECRETS.exists():
        sys.exit(f"找不到 {SECRETS}\n先运行 ./scripts/init.sh 生成并加密凭据。")
    secrets = sops_json(SECRETS)
    hosts = dict(secrets.get("hosts") or {})
    for f in sorted(HOST_SECRETS.glob("*.sops.yaml")) if HOST_SECRETS.is_dir() else []:
        hosts[f.name[: -len(".sops.yaml")]] = sops_json(f)
    secrets["hosts"] = hosts
    return secrets


def allowed(uperm, h, proto):
    if proto in ("hysteria2", "tuic", "naive") and not has_real_domain(h):
        return False
    return proto in uperm["protocols"] and proto in h["protocols"]


def enc(s):
    return urllib.parse.quote(str(s), safe="")


def get_user_creds(user, secrets):
    creds = (secrets.get("users") or {}).get(user)
    if not isinstance(creds, dict) or not creds:
        raise ValueError(f"secrets 里没有用户 {user} 的凭据。先跑 ./scripts/keygen.sh --user {user} --write-sops")
    return creds


def build_links(user, uperm, hosts, secrets, users=None):
    creds = get_user_creds(user, secrets)

    lines = [
        "# " + "═" * 56,
        f"#  {user} 的节点",
        "#  ⚠️ 含明文凭据 —— 用端到端加密渠道传输，勿提交",
        "# " + "═" * 56,
    ]
    dedicated_idx = dedicated_index(user, uperm, users)
    link_count = 0

    for hname, h in hosts.items():
        host_sec = ((secrets.get("hosts") or {}).get(hname) or {})
        obfs = host_sec.get("hysteria2_obfs", "")
        server = host_server(h)
        host_lines = []

        if uperm["dedicated"]:
            if not has_real_domain(h) or "hysteria2" not in h["protocols"]:
                continue
            port = h["dedicated_base"] + dedicated_idx
            pw = creds.get("hysteria2_password", "")
            host_lines.append(
                f"hysteria2://{enc(pw)}@{h['domain']}:{port}"
                f"?sni={h['domain']}&obfs=salamander&obfs-password={enc(obfs)}"
                f"#{enc('[HY2] ' + h['tag'])}"
            )
        else:
            if allowed(uperm, h, "reality") and h["public_key"] and server:
                host_lines.append(
                    f"vless://{creds['vless_uuid']}@{uri_host(server)}:{h['reality_port']}"
                    f"?encryption=none&flow=xtls-rprx-vision&security=reality"
                    f"&sni={h['handshake']}&fp=chrome&pbk={h['public_key']}"
                    f"&sid={h['short_id']}&type=tcp"
                    f"#{enc('[REALITY] ' + h['tag'])}"
                )
            if allowed(uperm, h, "hysteria2"):
                host_lines.append(
                    f"hysteria2://{enc(creds['hysteria2_password'])}@{h['domain']}:{h['hy2_port']}"
                    f"?sni={h['domain']}&obfs=salamander&obfs-password={enc(obfs)}"
                    f"&mport={h['hop_start']}-{h['hop_end']}"
                    f"#{enc('[HY2] ' + h['tag'])}"
                )
            if allowed(uperm, h, "tuic"):
                host_lines.append(
                    f"tuic://{creds['tuic_uuid']}:{enc(creds['tuic_password'])}"
                    f"@{h['domain']}:{h['tuic_port']}"
                    f"?congestion_control=bbr&alpn=h3&sni={h['domain']}&udp_relay_mode=native"
                    f"#{enc('[TUIC] ' + h['tag'])}"
                )
            if allowed(uperm, h, "naive") and creds.get("naive_password"):
                host_lines.append(
                    f"naive+quic://{user}:{enc(creds['naive_password'])}"
                    f"@{h['domain']}:{h['naive_port']}"
                    f"#{enc('[Naive] ' + h['tag'])}"
                )
        if host_lines:
            lines.append(f"\n# ── {h['tag']} ──")
            lines.extend(host_lines)
            link_count += len(host_lines)
    if link_count == 0:
        raise ValueError(f"用户 {user} 与当前节点没有可用的公共协议出站（请检查 modules/users.nix 与 hosts-sm/*.nix 的协议配置）")
    return "\n".join(lines) + "\n"


def build_singbox(user, uperm, hosts, secrets, users=None):
    creds = get_user_creds(user, secrets)
    outbounds, tags = [], []
    dedicated_idx = dedicated_index(user, uperm, users)

    for hname, h in hosts.items():
        host_sec = ((secrets.get("hosts") or {}).get(hname) or {})
        obfs = host_sec.get("hysteria2_obfs", "")
        server = host_server(h)

        def hy2(port, tag):
            o = {
                "type": "hysteria2", "tag": tag,
                "server": h["domain"], "server_port": port,
                "password": creds.get("hysteria2_password", ""),
                "obfs": {"type": "salamander", "password": obfs},
                "tls": {"enabled": True, "server_name": h["domain"], "alpn": ["h3"]},
            }
            if not uperm["dedicated"]:
                o["server_ports"] = [f"{h['hop_start']}:{h['hop_end']}"]
                o["hop_interval"] = "30s"
            return o

        if uperm["dedicated"]:
            if not has_real_domain(h) or "hysteria2" not in h["protocols"]:
                continue
            t = f"[HY2] {h['tag']}"
            outbounds.append(hy2(h["dedicated_base"] + dedicated_idx, t))
            tags.append(t)
            continue

        if allowed(uperm, h, "reality") and h["public_key"] and server:
            t = f"[REALITY] {h['tag']}"
            outbounds.append({
                "type": "vless", "tag": t,
                "server": server, "server_port": h["reality_port"],
                "uuid": creds.get("vless_uuid", ""),
                "flow": "xtls-rprx-vision",
                "tls": {
                    "enabled": True, "server_name": h["handshake"],
                    "utls": {"enabled": True, "fingerprint": "chrome"},
                    "reality": {"enabled": True, "public_key": h["public_key"],
                                "short_id": h["short_id"]},
                },
            })
            tags.append(t)
        if allowed(uperm, h, "hysteria2"):
            t = f"[HY2] {h['tag']}"
            outbounds.append(hy2(h["hy2_port"], t))
            tags.append(t)
        if allowed(uperm, h, "naive") and creds.get("naive_password"):
            t = f"[Naive] {h['tag']}"
            outbounds.append({
                "type": "naive", "tag": t,
                "server": h["domain"], "server_port": h["naive_port"],
                "username": user,
                "password": creds.get("naive_password", ""),
                "quic": True,
                "tls": {"enabled": True, "server_name": h["domain"]},
            })
            tags.append(t)
        if allowed(uperm, h, "tuic"):
            t = f"[TUIC] {h['tag']}"
            outbounds.append({
                "type": "tuic", "tag": t,
                "server": h["domain"], "server_port": h["tuic_port"],
                "uuid": creds.get("tuic_uuid", ""),
                "password": creds.get("tuic_password", ""),
                "congestion_control": "bbr", "udp_relay_mode": "native",
                "zero_rtt_handshake": False,
                "tls": {"enabled": True, "server_name": h["domain"], "alpn": ["h3"]},
            })
            tags.append(t)

    if not outbounds:
        raise ValueError(f"用户 {user} 与当前节点没有可用的 sing-box 出站（请检查协议交集与凭据）")

    sel = "🚀 节点选择"
    auto = "♻️ 自动选择"
    return {
        "log": {"level": "warn", "timestamp": True},
        "dns": {
            "servers": [
                {"tag": "proxy-dns", "type": "https", "server": "1.1.1.1", "detour": sel},
                {"tag": "local-dns", "type": "https", "server": "223.5.5.5"},
            ],
            "rules": [{"rule_set": "geosite-geolocation-cn", "server": "local-dns"}],
            "final": "proxy-dns",
            "strategy": "prefer_ipv4",
        },
        "inbounds": [
            {"type": "tun", "tag": "tun-in",
             "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
             "auto_route": True, "strict_route": True},
            {"type": "mixed", "tag": "mixed-in",
             "listen": "127.0.0.1", "listen_port": 7890},
        ],
        "outbounds": [
            {"type": "selector", "tag": sel,
             "outbounds": [auto] + tags + ["direct"], "default": auto},
            {"type": "urltest", "tag": auto, "outbounds": tags,
             "url": "https://www.gstatic.com/generate_204",
             "interval": "5m", "tolerance": 50},
            *outbounds,
            {"type": "direct", "tag": "direct"},
        ],
        "route": {
            "rules": [
                {"action": "sniff"},
                {"protocol": "dns", "action": "hijack-dns"},
                {"ip_is_private": True, "outbound": "direct"},
                {"rule_set": "geosite-geolocation-cn", "outbound": "direct"},
                {"rule_set": "geoip-cn", "outbound": "direct"},
            ],
            "rule_set": [
                {"type": "remote", "tag": "geosite-geolocation-cn", "format": "binary",
                 "url": "https://raw.githubusercontent.com/SagerNet/sing-geosite/"
                        "rule-set/geosite-geolocation-cn.srs",
                 "download_detour": sel},
                {"type": "remote", "tag": "geoip-cn", "format": "binary",
                 "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/"
                        "rule-set/geoip-cn.srs",
                 "download_detour": sel},
            ],
            "default_domain_resolver": "local-dns",
            "final": sel,
            "auto_detect_interface": True,
        },
        "experimental": {"cache_file": {"enabled": True}},
    }


def build_uris(user, uperm, hosts, secrets, users=None):
    return "\n".join(l for l in build_links(user, uperm, hosts, secrets, users).splitlines()
                     if l and not l.startswith("#")) + "\n"


def _yaml(v, indent=0):
    pad = "  " * indent
    if isinstance(v, dict):
        out = []
        for k, x in v.items():
            if isinstance(x, (dict, list)) and x:
                out.append(f"{pad}{k}:\n{_yaml(x, indent + 1)}")
            else:
                out.append(f"{pad}{k}: {_scalar(x)}")
        return "\n".join(out)
    if isinstance(v, list):
        out = []
        for x in v:
            if isinstance(x, dict):
                body = _yaml(x, indent + 1).lstrip()
                out.append(f"{pad}- {body}")
            else:
                out.append(f"{pad}- {_scalar(x)}")
        return "\n".join(out)
    return pad + _scalar(v)


def _scalar(x):
    if isinstance(x, bool):
        return "true" if x else "false"
    if isinstance(x, int):
        return str(x)
    if isinstance(x, (dict, list)):
        return "{}" if isinstance(x, dict) else "[]"
    return json.dumps(str(x), ensure_ascii=False)


def build_clash(user, uperm, hosts, secrets, users=None):
    creds = get_user_creds(user, secrets)
    dedicated_idx = dedicated_index(user, uperm, users)
    proxies = []
    for hname, h in hosts.items():
        obfs = ((secrets.get("hosts") or {}).get(hname) or {}).get("hysteria2_obfs", "")
        server = host_server(h)
        if uperm["dedicated"]:
            if not has_real_domain(h) or "hysteria2" not in h["protocols"]:
                continue
            proxies.append({
                "name": f"[HY2] {h['tag']}", "type": "hysteria2",
                "server": h["domain"], "port": h["dedicated_base"] + dedicated_idx,
                "password": creds.get("hysteria2_password", ""),
                "obfs": "salamander", "obfs-password": obfs,
                "sni": h["domain"], "alpn": ["h3"],
            })
            continue
        if allowed(uperm, h, "reality") and h["public_key"] and server:
            proxies.append({
                "name": f"[REALITY] {h['tag']}", "type": "vless",
                "server": server, "port": h["reality_port"],
                "uuid": creds.get("vless_uuid", ""), "network": "tcp",
                "flow": "xtls-rprx-vision", "udp": True, "tls": True,
                "servername": h["handshake"], "client-fingerprint": "chrome",
                "reality-opts": {"public-key": h["public_key"], "short-id": h["short_id"]},
            })
        if allowed(uperm, h, "hysteria2"):
            proxies.append({
                "name": f"[HY2] {h['tag']}", "type": "hysteria2",
                "server": h["domain"], "port": h["hy2_port"],
                "ports": f"{h['hop_start']}-{h['hop_end']}", "hop-interval": 30,
                "password": creds.get("hysteria2_password", ""),
                "obfs": "salamander", "obfs-password": obfs,
                "sni": h["domain"], "alpn": ["h3"],
            })
        if allowed(uperm, h, "tuic"):
            proxies.append({
                "name": f"[TUIC] {h['tag']}", "type": "tuic",
                "server": h["domain"], "port": h["tuic_port"],
                "uuid": creds.get("tuic_uuid", ""), "password": creds.get("tuic_password", ""),
                "congestion-controller": "bbr", "udp-relay-mode": "native",
                "sni": h["domain"], "alpn": ["h3"],
            })
    if not proxies:
        raise ValueError(f"用户 {user} 与当前节点没有可用的 Clash 代理出站（Clash 配置不含 naive 协议，不生成空 url-test 组）")
    names = [p["name"] for p in proxies]
    sel, auto = "🚀 节点选择", "♻️ 自动选择"
    cfg = {
        "mixed-port": 7890, "allow-lan": False, "mode": "rule", "log-level": "warning",
        "ipv6": True, "unified-delay": True, "tcp-concurrent": True,
        "dns": {
            "enable": True, "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16",
            "default-nameserver": ["223.5.5.5", "119.29.29.29"],
            "nameserver": ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"],
            "nameserver-policy": {"geosite:cn,private": ["https://223.5.5.5/dns-query"]},
            "proxy-server-nameserver": ["https://223.5.5.5/dns-query"],
        },
        "proxies": proxies,
        "proxy-groups": [
            {"name": sel, "type": "select", "proxies": [auto] + names + ["DIRECT"]},
            {"name": auto, "type": "url-test", "proxies": names,
             "url": "https://www.gstatic.com/generate_204", "interval": 300, "tolerance": 50},
        ],
        "rules": [
            "GEOSITE,private,DIRECT",
            "GEOIP,private,DIRECT,no-resolve",
            "GEOSITE,cn,DIRECT",
            "GEOIP,CN,DIRECT",
            f"MATCH,{sel}",
        ],
    }
    return _yaml(cfg) + "\n"


def main():
    os.umask(0o077)
    ap = argparse.ArgumentParser(description="生成客户端配置")
    ap.add_argument("user", nargs="?", help="用户名（留空则取 fleet.yaml 的 site.default_user）")
    ap.add_argument("--user", dest="user_opt", help="用户名（与位置参数等价）")
    ap.add_argument("--format", choices=["all", "links", "singbox", "clash", "uris"], default="all")
    ap.add_argument("--out-dir", help="输出目录（默认 build/<user>/）")
    args = ap.parse_args()

    if args.user and args.user_opt and args.user != args.user_opt:
        sys.exit(f"位置参数「{args.user}」与 --user「{args.user_opt}」不一致")
    user = args.user_opt or args.user
    if not user:
        user = (fleet_yaml.load().get("site") or {}).get("default_user") or "owner"

    hosts = {k: v for k, v in load_hosts().items() if deployed(v)}
    if not hosts:
        sys.exit("hosts-sm/ 下没有已上线（status: live）且已生成 REALITY 公钥的节点")
    print(f"已上线节点：{', '.join(hosts)}", file=sys.stderr)

    try:
        users = load_users()
    except ValueError as e:
        sys.exit(str(e))
    if user not in users:
        sys.exit(f"modules/users.nix 里没有用户 {user}。\n已知用户：{', '.join(users) or '（无）'}")
    uperm = users[user]
    try:
        dedicated_index(user, uperm, users)
    except ValueError as e:
        sys.exit(str(e))
    if not uperm["enabled"]:
        print(f"⚠️  {user} 当前 enable = false，配置仍会生成但服务端不会放行", file=sys.stderr)

    secrets = load_secrets()
    try:
        get_user_creds(user, secrets)
    except ValueError as e:
        sys.exit(str(e))

    rendered = []
    try:
        if args.format in ("all", "links"):
            rendered.append(("links.txt", build_links(user, uperm, hosts, secrets, users)))
        if args.format in ("all", "singbox"):
            rendered.append((
                "sing-box.json",
                json.dumps(build_singbox(user, uperm, hosts, secrets, users), indent=2, ensure_ascii=False),
            ))
        if args.format in ("all", "clash"):
            try:
                rendered.append(("clash.yaml", build_clash(user, uperm, hosts, secrets, users)))
            except ValueError as e:
                if args.format == "clash":
                    raise
                print(f"⚠️  跳过 clash.yaml：{e}", file=sys.stderr)
        if args.format in ("all", "uris"):
            rendered.append(("uris.txt", build_uris(user, uperm, hosts, secrets, users)))
    except ValueError as e:
        sys.exit(str(e))

    outdir = Path(args.out_dir) if args.out_dir else REPO / "build" / user
    created = not outdir.exists()
    outdir.mkdir(parents=True, exist_ok=True)
    if created or not args.out_dir:
        outdir.chmod(0o700)

    written = []
    for filename, content in rendered:
        p = outdir / filename
        p.write_text(content, encoding="utf-8")
        p.chmod(0o600)
        written.append(p)

    print(f"已生成 {user} 的配置（协议：{', '.join(uperm['protocols'])}"
          f"{'，独立 inbound' if uperm['dedicated'] else ''}）：")
    for p in written:
        print(f"  {p.relative_to(REPO) if p.is_relative_to(REPO) else p}")
    print("\n⚠️ 含明文凭据 —— 用端到端加密渠道发送，不要走明文邮件或聊天。")


if __name__ == "__main__":
    main()
