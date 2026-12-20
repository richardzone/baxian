#!/usr/bin/env bash
#
# 把一台 Linux VPS 接入 fleet。幂等：已经做过的步骤会跳过，可以反复跑。
#
#   ./scripts/add-host.sh node1 --ssh ubuntu@203.0.113.10 --key ~/.ssh/id_ed25519 \
#       --tag "SG Node 1"
#   ./scripts/add-host.sh node1 --ip-only --ssh ubuntu@203.0.113.10 --key ~/.ssh/id_ed25519 \
#       --tag "SG Node 1"                      # 无域名纯 IP 模式（仅 VLESS+REALITY，免 DNS 与证书）
#   ./scripts/add-host.sh node1 --enable-domain # 把已有纯 IP 节点升级为域名 + Hysteria2 双协议
#
# 做的事：
#   1. 如 ~/.ssh/config 没有该别名，追加 Host <host> 配置并验证 SSH + 免密 sudo
#   2. 目标机装 Nix（复用了 deploy.sh --prepare-nix-only）
#   3. 从目标机 SSH host key 推导 age 公钥（优先本机 ssh-to-age，未安装时用内置纯 Python 零依赖推导），
#      登记进 .sops.yaml（专属 secrets/hosts/<host> 规则 + 底部通用规则），跑 sops updatekeys
#   4. 生成本机 REALITY 私钥、Hysteria2 obfs 密码、向 auth.acme-dns.io 注册专属 acme-dns 账号，
#      加密写入 secrets/hosts/<host>.sops.yaml（仅 *admin 和 *<host> 可解），并核对 _acme-challenge CNAME
#   5. 生成 hosts-sm/<host>.nix（默认 stats.enable = false，秒级使用官方预编译 sing-box），
#      在 fleet.yaml 追加条目（status: pending）和 host_key，重新生成 fleet.json
#
# 机器重装后 host key 变化：加 --rekey 替换 .sops.yaml 公钥并更新 fleet.yaml 的 host_key。
# 私钥和密码全程只在内存/管道中处理，不落盘明文、不打印到终端。

set -euo pipefail

usage="用法: add-host.sh <host> [--ssh user@addr --key <私钥>] [--port <SSH端口>] [--system <x86_64-linux|aarch64-linux>] [--tag 名称] [--domain 域名 | --ip-only | --enable-domain] [--ip <公网IP>] [--handshake 域名] [--rekey]"
case "${1:-}" in
  -h|--help) echo "$usage"; exit 0 ;;
esac
host="${1:?$usage}"; shift
ssh_target="" key="" ssh_port="" system="" tag="" domain="" host_ip="" handshake="www.microsoft.com" rekey=0 ip_only=0 enable_domain=0 explicit_domain=0 explicit_ip=0
while [ $# -gt 0 ]; do
  case "$1" in
    --ssh) ssh_target="${2:?--ssh 需要 user@addr}"; shift 2 ;;
    --key) key="${2:?--key 需要私钥路径}"; shift 2 ;;
    --port) ssh_port="${2:?--port 需要端口号}"; shift 2 ;;
    --system) system="${2:?--system 需要架构}"; shift 2 ;;
    --tag) tag="${2:?--tag 需要展示名}"; shift 2 ;;
    --domain) domain="${2:?--domain 需要域名}"; explicit_domain=1; shift 2 ;;
    --ip) host_ip="${2:?--ip 需要公网 IP}"; explicit_ip=1; shift 2 ;;
    --ip-only|--no-domain) ip_only=1; shift ;;
    --enable-domain) enable_domain=1; shift ;;
    --handshake) handshake="${2:?--handshake 需要域名}"; shift 2 ;;
    --rekey) rekey=1; shift ;;
    -h|--help) echo "$usage"; exit 0 ;;
    *) echo "未知参数: $1（$usage）" >&2; exit 1 ;;
  esac
done

reject_newlines() {
  local label="$1" val="$2"
  case "$val" in
    *$'\n'*|*$'\r'*)
      echo "错误：参数 ${label} 不得包含换行控制字符" >&2
      exit 1 ;;
  esac
}
reject_newlines "host" "$host"
reject_newlines "--ssh" "$ssh_target"
reject_newlines "--key" "$key"
reject_newlines "--port" "$ssh_port"
reject_newlines "--domain" "$domain"
reject_newlines "--ip" "$host_ip"
reject_newlines "--handshake" "$handshake"

if [ "$ip_only" = 1 ] && { [ -n "$domain" ] || [ "$enable_domain" = 1 ]; }; then
  echo "错误：--ip-only / --no-domain 不能与 --domain 或 --enable-domain 同时使用" >&2
  exit 1
fi

# 校验公网 IP（支持 IPv4 / IPv6，接受可选方括号 [...]，显式排除私网/回环/CGNAT/Fake-IP，但保留 RFC5737/3849 文档测试段）
normalize_public_ip() {
  python3 - "$1" <<'PY'
import ipaddress, sys

raw = sys.argv[1].strip()
if raw.startswith("[") and raw.endswith("]"):
    raw = raw[1:-1]
if "%" in raw:
    sys.exit(1)
try:
    addr = ipaddress.ip_address(raw)
except ValueError:
    sys.exit(1)

if addr.is_loopback or addr.is_unspecified or addr.is_link_local or addr.is_multicast:
    sys.exit(1)
if isinstance(addr, ipaddress.IPv4Address):
    forbidden = (
        ipaddress.ip_network("0.0.0.0/8"),
        ipaddress.ip_network("10.0.0.0/8"),
        ipaddress.ip_network("172.16.0.0/12"),
        ipaddress.ip_network("192.168.0.0/16"),
        ipaddress.ip_network("100.64.0.0/10"),
        ipaddress.ip_network("198.18.0.0/15"),
        ipaddress.ip_network("240.0.0.0/4"),
    )
    if any(addr in net for net in forbidden):
        sys.exit(1)
else:
    if addr in ipaddress.ip_network("fc00::/7") or addr.ipv4_mapped is not None:
        sys.exit(1)
print(str(addr))
PY
}

is_ip_literal() {
  python3 - "$1" <<'PY'
import ipaddress, sys
raw = sys.argv[1].strip()
if raw.startswith("[") and raw.endswith("]"):
    raw = raw[1:-1]
try:
    ipaddress.ip_address(raw)
    sys.exit(0)
except ValueError:
    sys.exit(1)
PY
}

# 校验节点名（用于 Nix 属性名和 YAML anchor）
if ! printf '%s\n' "$host" | grep -Eq '^[A-Za-z][A-Za-z0-9_-]*$'; then
  echo "错误：主机名「${host}」不合法，只能包含字母、数字、连字符和下划线，且须以字母开头" >&2
  exit 1
fi
if [ "$host" = "admin" ]; then
  echo "错误：主机名不能为「admin」（会与 .sops.yaml 中的 &admin 锚点冲突）" >&2
  exit 1
fi
ssh_host_part=""
if [ -n "$ssh_target" ]; then
  if ! printf '%s\n' "$ssh_target" | grep -Eq '^[^[:space:]@]+@[^[:space:]@]+$'; then
    echo "错误：--ssh 参数「${ssh_target}」格式不合法，必须为 user@host（含 @ 且两侧非空、无空白）" >&2
    exit 1
  fi
  ssh_host_part="${ssh_target#*@}"
  # 支持 user@[2001:db8::1] 写法，写 ~/.ssh/config HostName 前去掉方括号
  if [[ "$ssh_host_part" == \[*\] ]]; then
    ssh_host_part="${ssh_host_part#[}"
    ssh_host_part="${ssh_host_part%]}"
  fi
  case "$ssh_host_part" in
    *:*)
      if ! is_ip_literal "$ssh_host_part"; then
        echo "错误：--ssh 中不要用 host:port 写法，请把非 22 端口通过 --port <端口> 传入" >&2
        exit 1
      fi ;;
  esac
fi
if [ -n "$ssh_port" ]; then
  if ! printf '%s\n' "$ssh_port" | grep -Eq '^[0-9]+$' || [ "$ssh_port" -lt 1 ] || [ "$ssh_port" -gt 65535 ]; then
    echo "错误：--port「${ssh_port}」不合法，必须为 1..65535 之间的整数" >&2
    exit 1
  fi
fi
if [ -n "$host_ip" ]; then
  host_ip=$(normalize_public_ip "$host_ip") || { echo "错误：--ip「${host_ip}」不是合法的公网 IPv4 / IPv6 地址" >&2; exit 1; }
fi
if [ -n "$domain" ]; then
  if is_ip_literal "$domain"; then
    echo "错误：--domain「${domain}」是 IP 地址；无域名请使用 --ip-only（可选 --ip ${domain}）" >&2
    exit 1
  fi
  if [ "$domain" = "example.com" ] || [ "$domain" = "example.invalid" ] \
     || ! printf '%s\n' "$domain" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'; then
    echo "错误：--domain「${domain}」格式不合法，请填真实节点域名（例如 sg1.myproxy.net）" >&2
    exit 1
  fi
fi

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
umask 077
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

[ -f .sops.yaml ] || { log "缺少 .sops.yaml：请先运行 ./scripts/init.sh 初始化仓库"; exit 1; }
[ -s secrets/secrets.sops.yaml ] || { log "缺少 secrets/secrets.sops.yaml：请先运行 ./scripts/init.sh 初始化仓库"; exit 1; }
grep -q 'ENC\[' secrets/secrets.sops.yaml || { log "secrets/secrets.sops.yaml 未加密，拒绝继续"; exit 1; }

for c in sops jq openssl python3 curl; do
  command -v "$c" >/dev/null 2>&1 || { log "缺少 $c（可运行 ./scripts/install-deps.sh 自动安装）"; exit 1; }
done
if ! command -v sing-box >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
  log "缺少 sing-box（或 docker），无法生成 REALITY 密钥对；可运行 ./scripts/install-deps.sh 自动安装"
  exit 1
fi

base_domain=$(python3 scripts/fleet_yaml.py --site base_domain 2>/dev/null || true)
acme_email=$(python3 scripts/fleet_yaml.py --site acme_email 2>/dev/null || true)
existing_info=$(python3 - "$host" <<'PY'
import sys
sys.path.insert(0, "scripts")
import fleet_yaml
try:
    h = fleet_yaml.host(fleet_yaml.load(), sys.argv[1])
except KeyError:
    print("new\t")
    sys.exit(0)
dom = (h.get("domain") or "").strip()
ip = (h.get("ip") or "").strip()
if not dom and ip:
    print("ip_only\t")
else:
    print(f"domain\t{dom}")
PY
)
IFS=$'\t' read -r existing_mode existing_domain <<<"$existing_info"

if [ -n "$domain" ] || [ "$enable_domain" = 1 ]; then
  ip_only=0
  if [ -z "$domain" ]; then
    if [ -n "$existing_domain" ]; then
      domain="$existing_domain"
    elif [ -z "$base_domain" ] || [ "$base_domain" = "example.com" ] || [ "$base_domain" = "example.invalid" ]; then
      log "升级域名模式前，请先运行 ./scripts/init.sh --domain <根域名> --email <邮箱>（或显式传 --domain <节点域名>）"
      exit 1
    else
      domain="${host}.${base_domain}"
    fi
  fi
  if [ -z "$acme_email" ] || [ "$acme_email" = "you@example.com" ]; then
    log "域名模式需要有效的 ACME 邮箱（fleet.yaml 的 site.acme_email 为空）；请先运行 ./scripts/init.sh --domain <根域名> --email <邮箱>"
    exit 1
  fi
elif [ "$ip_only" = 1 ]; then
  domain=""
elif [ "$existing_mode" = "ip_only" ]; then
  # 已有纯 IP 节点重跑（如 --rekey）：默认保持纯 IP，不意外触发 acme-dns 注册；需升级请显式传 --enable-domain 或 --domain
  ip_only=1
  domain=""
elif [ "$existing_mode" = "domain" ] && [ -n "$existing_domain" ]; then
  # 已有域名节点重跑（如 --rekey）：保留自定义 domain，不按 site.base_domain 覆盖，也不因混合 fleet 空 base_domain 误切纯 IP
  ip_only=0
  domain="$existing_domain"
else
  if [ "$base_domain" = "example.com" ] || [ "$base_domain" = "example.invalid" ]; then
    log "fleet.yaml 的 site.base_domain 仍是示例值：请先跑 ./scripts/init.sh（有域名用 --domain，无域名用 --no-domain）"
    exit 1
  elif [ -z "$base_domain" ]; then
    ip_only=1
    domain=""
  else
    if [ -z "$acme_email" ] || [ "$acme_email" = "you@example.com" ]; then
      log "域名模式需要有效的 ACME 邮箱（fleet.yaml 的 site.acme_email 为空）；请先运行 ./scripts/init.sh --domain <根域名> --email <邮箱>"
      exit 1
    fi
    domain="${host}.${base_domain}"
  fi
fi
tag="${tag:-$host}"

# ── 1. SSH 别名与免密 sudo 检查 ──────────────────────────
if ! grep -qE "^Host ([^#]* )?${host}( |$)" "$HOME/.ssh/config" 2>/dev/null; then
  [ -n "$ssh_target" ] && [ -n "$key" ] || { log "$HOME/.ssh/config 里没有 ${host}，需要提供 --ssh user@addr 和 --key <私钥>"; exit 1; }
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  log "$HOME/.ssh/config 加别名 ${host} → ${ssh_target}${ssh_port:+ (port ${ssh_port})}"
  {
    printf '\nHost %s\n    HostName %s\n    User %s\n' "$host" "$ssh_host_part" "${ssh_target%@*}"
    [ -n "$ssh_port" ] && printf '    Port %s\n' "$ssh_port"
    if [[ "$key" == *[[:space:]]* ]]; then
      printf '    IdentityFile "%s"\n    IdentitiesOnly yes\n' "$key"
    else
      printf '    IdentityFile %s\n    IdentitiesOnly yes\n' "$key"
    fi
  } >> "$HOME/.ssh/config"
elif [ -n "$ssh_target" ] || [ -n "$key" ] || [ -n "$ssh_port" ]; then
  log "⚠️  $HOME/.ssh/config 已存在 Host ${host}，将直接复用已有 SSH 配置（忽略本次 --ssh/--key/--port；如需修改 IP 或端口请编辑 $HOME/.ssh/config）"
fi
ssh -n -o BatchMode=yes -o ConnectTimeout=20 "$host" 'sudo -n true' \
  || { log "连不上 ${host}，或没有免密 sudo（首次连接请先手工 ssh ${host} 确认指纹）"; exit 1; }

# 解析并校验节点公网 IP（纯 IP 模式必填；若从本地/fleet.yaml 未取到则等 --prepare-nix-only 补齐 curl 后远端探测）
if [ -z "$host_ip" ]; then
  cand_ip="$ssh_host_part"
  if [ -z "$cand_ip" ]; then
    cand_ip=$(python3 "$REPO/scripts/fleet_yaml.py" --get "$host" ip 2>/dev/null || true)
  fi
  if [ -z "$cand_ip" ]; then
    cand_ip=$(ssh -G "$host" 2>/dev/null | awk '$1 == "hostname" {print $2; exit}' || true)
  fi
  if [ -n "$cand_ip" ]; then
    host_ip=$(normalize_public_ip "$cand_ip" 2>/dev/null || true)
  fi
fi

# 架构：没给就从目标机自动读取
if [ -z "$system" ]; then
  case "$(ssh -n "$host" uname -m)" in
    x86_64) system=x86_64-linux ;;
    aarch64) system=aarch64-linux ;;
    *) log "认不出架构，请用 --system 指定 x86_64-linux 或 aarch64-linux"; exit 1 ;;
  esac
fi

# ── 2. 目标机装 Nix ─────────────────────────────────────
"$REPO/scripts/deploy.sh" "$host" --prepare-nix-only

if [ "$ip_only" = 1 ] && [ -z "$host_ip" ]; then
  probed_ip=$(ssh -n -o BatchMode=yes -o ConnectTimeout=20 "$host" \
    'curl -4 -fsS -m 10 https://api.ipify.org 2>/dev/null || curl -6 -fsS -m 10 https://api6.ipify.org 2>/dev/null' || true)
  if [ -n "$probed_ip" ]; then
    host_ip=$(normalize_public_ip "$probed_ip" 2>/dev/null || true)
  fi
  if [ -z "$host_ip" ]; then
    log "错误：纯 IP 模式下无法从 SSH 配置或目标机探测到公网 IP（请显式传 --ip <公网IP>）"
    exit 1
  fi
  log "已从目标机探测到公网 IP：${host_ip}"
fi

# ── 3. 从目标机 SSH host key 推导 age 公钥 ───────────────
# 若本机装了 ssh-to-age 可优先使用；否则使用内置纯 Python 标准库实现
# （RFC 8032 / Curve25519 Birational Map + Bech32），零外部依赖、不碰远端 nix run。
ssh_ed25519_to_age_py() {
  python3 -c '
# BAXIAN_SSH_ED25519_TO_AGE_START
import base64
import struct
import sys

P = (1 << 255) - 19
D = (-121665 * pow(121666, P - 2, P)) % P
LOW_ORDER_U = {
    0,
    1,
    325606250916557431795983626356110631294008115727848805560023387167927233504,
    39382357235489614581723060781553021112529911719440698176882885853963445705823,
    P - 1,
}
BECH32_CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"


def _polymod(values):
    gen = (0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3)
    chk = 1
    for v in values:
        b = chk >> 25
        chk = ((chk & 0x1FFFFFF) << 5) ^ v
        for i in range(5):
            if (b >> i) & 1:
                chk ^= gen[i]
    return chk


def _bech32_encode(hrp: str, data_bytes: bytes) -> str:
    acc, bits, data5 = 0, 0, []
    for byte in data_bytes:
        acc = (acc << 8) | byte
        bits += 8
        while bits >= 5:
            bits -= 5
            data5.append((acc >> bits) & 31)
    if bits:
        data5.append((acc << (5 - bits)) & 31)
    hrp_exp = [ord(c) >> 5 for c in hrp] + [0] + [ord(c) & 31 for c in hrp]
    pm = _polymod(hrp_exp + data5 + [0, 0, 0, 0, 0, 0]) ^ 1
    checksum = [(pm >> (5 * (5 - i))) & 31 for i in range(6)]
    return hrp + "1" + "".join(BECH32_CHARSET[d] for d in data5 + checksum)


def ssh_ed25519_to_age(line: str) -> str:
    parts = line.strip().split()
    if len(parts) < 2 or parts[0] != "ssh-ed25519":
        raise ValueError("仅支持 ssh-ed25519 公钥")
    blob = base64.b64decode(parts[1], validate=True)
    if len(blob) < 4:
        raise ValueError("SSH 公钥数据过短")
    (klen,) = struct.unpack(">I", blob[:4])
    off = 4
    if off + klen > len(blob) or blob[off : off + klen] != b"ssh-ed25519":
        raise ValueError("SSH wire format 算法名不是 ssh-ed25519")
    off += klen
    if off + 4 > len(blob):
        raise ValueError("SSH 公钥缺少密钥体长度")
    (plen,) = struct.unpack(">I", blob[off : off + 4])
    off += 4
    if plen != 32 or off + plen != len(blob):
        raise ValueError(f"Ed25519 公钥长度非法（期望 32，实际 {plen}）")
    ed_pub = blob[off : off + 32]
    y = int.from_bytes(ed_pub, "little") & ((1 << 255) - 1)
    if y >= P or y == 1:
        raise ValueError("Ed25519 公钥 y 坐标无效")
    y2 = (y * y) % P
    x2 = ((y2 - 1) * pow((D * y2 + 1) % P, P - 2, P)) % P
    if x2 == 0 and (ed_pub[31] & 0x80):
        raise ValueError("Ed25519 公钥非规范编码")
    if x2 != 0 and pow(x2, (P - 1) // 2, P) != 1:
        raise ValueError("Ed25519 公钥点不在曲线上")
    u = ((1 + y) * pow((1 - y) % P, P - 2, P)) % P
    if u in LOW_ORDER_U:
        raise ValueError("Ed25519 公钥对应 X25519 低阶点")
    return _bech32_encode("age", u.to_bytes(32, "little"))


if __name__ == "__main__":
    print(ssh_ed25519_to_age(sys.stdin.read()))
# BAXIAN_SSH_ED25519_TO_AGE_END
'
}

hk_line=$(ssh -n "$host" 'cat /etc/ssh/ssh_host_ed25519_key.pub')
if command -v ssh-to-age >/dev/null 2>&1; then
  agekey=$(printf '%s\n' "$hk_line" | ssh-to-age)
else
  agekey=$(printf '%s\n' "$hk_line" | ssh_ed25519_to_age_py)
fi

case "$agekey" in
  age1*) ;;
  *) log "推导 age 公钥失败（输出：${agekey}）"; exit 1 ;;
esac

python3 - "$host" "$agekey" "$rekey" <<'PY'
import re, sys
from pathlib import Path

h, k, rekey = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
p = Path(".sops.yaml")
s = p.read_text(encoding="utf-8")
orig = s

def ensure_own_rule(src: str) -> str:
    """这台机器专属的 secrets/hosts/<h>.sops.yaml 规则：仅 admin 和它自己，必须插在通用规则前面。"""
    own = f"  - path_regex: secrets/hosts/{h}\\.sops\\.ya?ml$"
    if own in src:
        return src
    g = src.find("  - path_regex: secrets/.*\\.sops\\.ya?ml$")
    if g < 0:
        raise SystemExit(".sops.yaml 缺少通用规则 secrets/.*\\.sops\\.ya?ml$，无法安全添加主机规则")
    print(f"  .sops.yaml 添加 {h} 专属规则（secrets/hosts/{h}.sops.yaml 仅 admin 和 {h} 可解）", file=sys.stderr)
    return src[:g] + own + "\n    key_groups:\n      - age:\n          - *admin\n          - *" + h + "\n" + src[g:]

m = re.search(rf"^  - &{re.escape(h)}\s+(age1\w+)$", s, re.M)
if m and m.group(1) == k:
    print(f"  .sops.yaml 已有 {h}（公钥一致）", file=sys.stderr)
elif m and not rekey:
    raise SystemExit(f"  .sops.yaml 里 {h} 的公钥和机器上的不一致（机器重装过？）；核对指纹后加 --rekey")
elif m:
    s = s[:m.start()] + f"  - &{h}  {k}" + s[m.end():]
    print(f"  .sops.yaml 替换 {h} 的公钥", file=sys.stderr)
else:
    anchors = list(re.finditer(r"^  - &[A-Za-z0-9_-]+\s+age1\w+$", s, re.M))
    if not anchors:
        raise SystemExit(".sops.yaml 里找不到任何 age 公钥锚点（请先运行 ./scripts/init.sh）")
    s = s[:anchors[-1].end()] + f"\n  - &{h}  {k}" + s[anchors[-1].end():]
    refs = list(re.finditer(r"^          - \*[A-Za-z0-9_-]+$", s, re.M))
    if not refs:
        raise SystemExit(".sops.yaml 里找不到通用规则的收件人引用")
    s = s[:refs[-1].end()] + f"\n          - *{h}" + s[refs[-1].end():]
    print(f"  .sops.yaml 登记 {h}", file=sys.stderr)

s = ensure_own_rule(s)
if s != orig:
    p.write_text(s, encoding="utf-8")
PY

if ! sops_err=$(sops updatekeys -y secrets/secrets.sops.yaml 2>&1); then
  log "secrets/secrets.sops.yaml 更新收件人失败：${sops_err}"
  exit 1
fi
log "secrets/secrets.sops.yaml 已按 .sops.yaml 更新收件人"
if [ -f "secrets/hosts/${host}.sops.yaml" ]; then
  if ! sops_err=$(sops updatekeys -y "secrets/hosts/${host}.sops.yaml" 2>&1); then
    log "secrets/hosts/${host}.sops.yaml 更新收件人失败；修好后重跑 --rekey：${sops_err}"
    exit 1
  fi
  log "secrets/hosts/${host}.sops.yaml 已按 .sops.yaml 更新收件人（admin、${host}）"
fi

# ── 4. 主机专属密钥（REALITY + Hysteria2 obfs + acme-dns）──
pubkey="" sid=""
hf="secrets/hosts/${host}.sops.yaml"

register_acmedns() {
  local reg
  reg=$(curl -sS -m 20 -X POST https://auth.acme-dns.io/register) \
    && printf '%s' "$reg" | jq -e 'has("username") and has("password") and has("subdomain") and has("fulldomain")' >/dev/null \
    || { log "向 auth.acme-dns.io 注册 acme-dns 账号失败，未写入任何密钥；稍后重跑即可"; exit 1; }
  printf '%s' "$reg"
}

gen_reality_keypair() {
  if command -v sing-box >/dev/null 2>&1; then
    sing-box generate reality-keypair
  else
    docker run --rm ghcr.io/sagernet/sing-box:v1.13.14 generate reality-keypair
  fi
}

if [ "$ip_only" = 1 ]; then
  if [ ! -s "$hf" ]; then
    kp=$(gen_reality_keypair)
    mkdir -p secrets/hosts
    pair=$(printf '%s\n' "$kp" | python3 -c '
import json, os, secrets, subprocess, sys
from pathlib import Path

hf = Path(sys.argv[1])
priv = pub = ""
for line in sys.stdin.read().splitlines():
    parts = line.strip().split()
    if len(parts) >= 2 and "PrivateKey" in parts[0]:
        priv = parts[1]
    elif len(parts) >= 2 and "PublicKey" in parts[0]:
        pub = parts[1]
if not priv or not pub:
    raise SystemExit("解析 sing-box generate reality-keypair 输出失败")

sid = secrets.token_hex(8)
payload = {"reality_private_key": priv}
tmp = hf.parent / f"{hf.name}.tmp.{os.getpid()}"
try:
    res = subprocess.run(
        [
            "sops", "-e",
            "--filename-override", str(hf),
            "--input-type", "json",
            "--output-type", "yaml",
            "/dev/stdin",
        ],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        check=True,
    )
    if "ENC[" not in res.stdout:
        raise SystemExit(f"加密 {hf} 校验失败：未检测到 ENC[")
    tmp.write_text(res.stdout, encoding="utf-8")
    os.replace(tmp, hf)
except subprocess.CalledProcessError as e:
    err = (e.stderr or "").strip()
    raise SystemExit(f"加密 {hf} 失败（请检查 .sops.yaml 中这台的规则或公钥）：{err}")
finally:
    if tmp.exists():
        tmp.unlink()

print(f"{pub}\t{sid}")
' "$hf")
    unset kp
    IFS=$'\t' read -r pubkey sid <<<"$pair"
    unset pair
    log "已生成 ${host} 的 REALITY 私钥（纯 IP 模式，跳过 acme-dns 与 Hysteria2 obfs：${hf}）"
  else
    log "${hf} 已存在，不重新生成密钥"
  fi
elif [ ! -s "$hf" ]; then
  reg=$(register_acmedns)
  kp=$(gen_reality_keypair)
  mkdir -p secrets/hosts
  pair=$(printf '%s\n---BAXIAN-SEP---\n%s\n' "$reg" "$kp" | python3 -c '
import json
import os
import secrets
import string
import subprocess
import sys
from pathlib import Path

hf = Path(sys.argv[1])
raw = sys.stdin.read()
reg_str, kp_str = raw.split("\n---BAXIAN-SEP---\n", 1)
reg = json.loads(reg_str)
priv = pub = ""
for line in kp_str.splitlines():
    parts = line.strip().split()
    if len(parts) >= 2 and "PrivateKey" in parts[0]:
        priv = parts[1]
    elif len(parts) >= 2 and "PublicKey" in parts[0]:
        pub = parts[1]
if not priv or not pub:
    raise SystemExit("解析 sing-box generate reality-keypair 输出失败")

alphabet = string.ascii_letters + string.digits
obfs = "".join(secrets.choice(alphabet) for _ in range(32))
sid = secrets.token_hex(8)
payload = {
    "reality_private_key": priv,
    "hysteria2_obfs": obfs,
    "acmedns_username": reg["username"],
    "acmedns_password": reg["password"],
    "acmedns_subdomain": reg["subdomain"],
}
tmp = hf.parent / f"{hf.name}.tmp.{os.getpid()}"
try:
    res = subprocess.run(
        [
            "sops", "-e",
            "--filename-override", str(hf),
            "--input-type", "json",
            "--output-type", "yaml",
            "/dev/stdin",
        ],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        check=True,
    )
    if "ENC[" not in res.stdout:
        raise SystemExit(f"加密 {hf} 校验失败：未检测到 ENC[")
    tmp.write_text(res.stdout, encoding="utf-8")
    os.replace(tmp, hf)
except subprocess.CalledProcessError as e:
    err = (e.stderr or "").strip()
    raise SystemExit(f"加密 {hf} 失败（请检查 .sops.yaml 中这台的规则或公钥）：{err}")
finally:
    if tmp.exists():
        tmp.unlink()

print(f"{pub}\t{sid}")
' "$hf")
  unset kp reg
  IFS=$'\t' read -r pubkey sid <<<"$pair"
  unset pair
  log "已生成 ${host} 的 REALITY 私钥、Hysteria2 obfs 和 acme-dns 账号（${hf}）"
else
  hf_check=$(python3 - "$hf" <<'PY'
import json, subprocess, sys
try:
    dec = subprocess.run(["sops", "-d", "--output-type", "json", sys.argv[1]], text=True, capture_output=True, check=True)
except subprocess.CalledProcessError as e:
    raise SystemExit(f"解密 {sys.argv[1]} 失败（请检查 SOPS_AGE_KEY_FILE）：{(e.stderr or '').strip()}")
d = json.loads(dec.stdout)
need_acme = not all(d.get(k) for k in ("acmedns_username", "acmedns_password", "acmedns_subdomain"))
need_obfs = not bool(d.get("hysteria2_obfs"))
print(f"{1 if need_acme else 0} {1 if need_obfs else 0}")
PY
)
  IFS=' ' read -r need_acme need_obfs <<<"$hf_check"
  if [ "$need_acme" = 1 ] || [ "$need_obfs" = 1 ]; then
    reg=""
    [ "$need_acme" = 1 ] && reg=$(register_acmedns)
    printf '%s' "$reg" | python3 -c '
import json
import os
import secrets
import string
import subprocess
import sys
from pathlib import Path

hf = Path(sys.argv[1])
reg_raw = sys.stdin.read().strip()
reg = json.loads(reg_raw) if reg_raw else None
try:
    dec = subprocess.run(
        ["sops", "-d", "--output-type", "json", str(hf)],
        text=True,
        capture_output=True,
        check=True,
    )
except subprocess.CalledProcessError as e:
    err = (e.stderr or "").strip()
    raise SystemExit(f"解密 {hf} 失败：{err}")
data = json.loads(dec.stdout)
if reg:
    data["acmedns_username"] = reg["username"]
    data["acmedns_password"] = reg["password"]
    data["acmedns_subdomain"] = reg["subdomain"]
if not data.get("hysteria2_obfs"):
    alphabet = string.ascii_letters + string.digits
    data["hysteria2_obfs"] = "".join(secrets.choice(alphabet) for _ in range(32))
tmp = hf.parent / f"{hf.name}.tmp.{os.getpid()}"
try:
    res = subprocess.run(
        [
            "sops", "-e",
            "--filename-override", str(hf),
            "--input-type", "json",
            "--output-type", "yaml",
            "/dev/stdin",
        ],
        input=json.dumps(data),
        text=True,
        capture_output=True,
        check=True,
    )
    if "ENC[" not in res.stdout:
        raise SystemExit(f"加密 {hf} 校验失败：未检测到 ENC[")
    tmp.write_text(res.stdout, encoding="utf-8")
    os.replace(tmp, hf)
except subprocess.CalledProcessError as e:
    err = (e.stderr or "").strip()
    raise SystemExit(f"加密 {hf} 失败：{err}")
finally:
    if tmp.exists():
        tmp.unlink()
' "$hf"
    unset reg
    log "已为 ${host} 补齐 Hysteria2 obfs 与 acme-dns 账号（${hf}）"
  else
    log "${hf} 已存在，不重新生成密钥"
  fi
fi

# 域名模式下每次核对 _acme-challenge 的 CNAME（Hysteria2 证书依赖它）
if [ "$ip_only" = 0 ]; then
  sub=$(sops -d --extract '["acmedns_subdomain"]' "$hf")
  want="${sub}.auth.acme-dns.io"; unset sub
  if ! command -v dig >/dev/null 2>&1; then
    log "⚠️  本机没有 dig，请自行确认 DNS 记录（DNS Only / 灰云）：_acme-challenge.${domain}  CNAME  ${want}"
  elif ! have=$(dig +short +time=3 +tries=1 CNAME "_acme-challenge.${domain}" @1.1.1.1 2>/dev/null); then
    log "⚠️  无法查询 _acme-challenge.${domain} 的 CNAME；它应指向 ${want}"
  elif [ "${have%.}" = "$want" ]; then
    log "_acme-challenge.${domain} CNAME 已指向 ${want}"
  else
    have="${have%.}"
    log "⚠️  请在你的 DNS 控制台新增/修改一条 CNAME（务必关闭代理 / 灰云 DNS Only）："
    log "    类型: CNAME   名称: _acme-challenge.${domain}   目标: ${want}"
    log "    当前查到：${have:-（无）}。配置完成后可重跑本脚本核对。"
  fi
fi

# ── 5. hosts-sm/<host>.nix 和 fleet.yaml ─────────────────
f="hosts-sm/${host}.nix"
if [ -f "$f" ]; then
  if [ "$ip_only" = 0 ] && { [ "$existing_mode" = "ip_only" ] || [ "$enable_domain" = 1 ]; }; then
    python3 - "$f" <<'PY'
import re, sys
from pathlib import Path

p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
ns = re.sub(r"^[ \t]*hysteria2\s*=\s*false;[ \t]*(?:#.*)?\n", "", s, flags=re.M)
if ns != s:
    p.write_text(ns, encoding="utf-8")
    print(f"已更新 {p}：启用 Hysteria2（保留已有 REALITY 公钥与 shortId）", file=sys.stderr)
PY
  else
    log "${f} 已存在，不覆盖"
  fi
  [ -z "$pubkey" ] || log "⚠️  新生成了密钥，请把 ${f} 的 realityPublicKey 改成 ${pubkey}、realityShortId 改成 ${sid}"
else
  [ -n "$pubkey" ] || { log "${hf} 已有密钥但没有 ${f}，公钥无从得知；确认未部署过可删掉 ${hf} 重跑"; exit 1; }
  os=$(ssh -n "$host" '. /etc/os-release; echo "$ID $PRETTY_NAME"')
  python3 - "$f" "$tag" "$system" "$os" "$handshake" "$sid" "$pubkey" "$ip_only" <<'PY'
import datetime
import sys
from pathlib import Path

out_path, tag, system, os_line, handshake, sid, pubkey, ip_only_str = sys.argv[1:9]
ip_only = ip_only_str == "1"
os_id, _, os_pretty = os_line.partition(" ")
if not os_pretty:
    os_pretty = os_id

def nix_escape(s: str) -> str:
    return (
        s.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("${", "\\${")
        .replace("\r", " ")
        .replace("\n", " ")
    )

def comment_safe(s: str) -> str:
    return s.replace("\r", " ").replace("\n", " ")

any_distro = ""
if os_id not in ("nixos", "ubuntu", "debian"):
    any_distro = (
        f"  # system-manager 默认只允许 NixOS / Ubuntu / Debian；{comment_safe(os_pretty)} 需显式放开\n"
        "  system-manager.allowAnyDistro = true;\n"
    )

hy2_line = "      hysteria2 = false;\n" if ip_only else ""
mode_note = "纯 IP 直连模式（仅 VLESS+REALITY）" if ip_only else "双协议模式（VLESS+REALITY + Hysteria2）"
content = f"""{{ ... }}:

# {comment_safe(tag)} · {comment_safe(system)} · {comment_safe(os_pretty)}
# 由 scripts/add-host.sh 生成于 {datetime.date.today().isoformat()}（{mode_note}）。域名/IP 与上线状态在 fleet.yaml 维护。
{{
{any_distro}  baxian.proxy = {{
    enable = true;
    tag = "{nix_escape(tag)}";

    protocols = {{
{hy2_line}      tuic = false;
      naive = false;
    }};

    realityHandshake = "{nix_escape(handshake)}";
    realityShortId = "{nix_escape(sid)}";
    realityPublicKey = "{nix_escape(pubkey)}";

    # 默认关闭按用户流量统计以直接命中官方预编译 sing-box 缓存（开启后会从源码编译）
    stats.enable = false;
  }};
}}
"""
Path(out_path).write_text(content, encoding="utf-8")
PY
  log "已生成 ${f}"
fi

os_pretty="" ram_gb="" cpu_n="" disk_gb=""
if [ "$existing_mode" = "new" ]; then
  os_pretty=$(ssh -n "$host" '. /etc/os-release; echo "$PRETTY_NAME"')
  ram_gb=$(ssh -n "$host" "awk '/^MemTotal:/{printf \"%.2f\", \$2/1048576}' /proc/meminfo" 2>/dev/null || echo "")
  cpu_n=$(ssh -n "$host" "nproc" 2>/dev/null || echo "")
  disk_gb=$(ssh -n "$host" "df -P -BG / | awk 'NR==2{sub(\"G\",\"\",\$2); print \$2}'" 2>/dev/null || echo "")
fi

added=$(python3 - "$host" "$system" "$domain" "$host_ip" "$ip_only" "$existing_mode" "$explicit_domain" "$explicit_ip" "$enable_domain" "$os_pretty" "$ram_gb" "$cpu_n" "$disk_gb" <<'PY'
import datetime, json, re, sys
from pathlib import Path

(
    h, sysname, domain, host_ip, ip_only_str, existing_mode,
    explicit_domain_str, explicit_ip_str, enable_domain_str,
    os_pretty, ram_gb, cpu_n, disk_gb,
) = sys.argv[1:14]
ip_only = ip_only_str == "1"
explicit_domain = explicit_domain_str == "1"
explicit_ip = explicit_ip_str == "1"
enable_domain = enable_domain_str == "1"
p = Path("fleet.yaml")
s = p.read_text(encoding="utf-8")

def yaml_ip(val: str) -> str:
    if not val:
        return "null"
    return json.dumps(val) if ":" in val else val

m_existing = re.search(rf"^  - name: {re.escape(h)}\n(?:(?!^  - ).*\n?)*", s, re.M)
if m_existing:
    block = m_existing.group(0)
    nb = block
    upgrading = (existing_mode == "ip_only" and not ip_only) or enable_domain
    if not ip_only and domain and (upgrading or explicit_domain):
        nb, n_dom = re.subn(r"^(    domain:\s*).*$", lambda m: f"{m.group(1)}{domain}", nb, count=1, flags=re.M)
        if n_dom == 0:
            nb = re.sub(rf"^(  - name: {re.escape(h)}\n)", rf"\g<1>    domain: {domain}\n", nb, count=1)
        if upgrading:
            nb = re.sub(r"^(    protocols:\s*)\[REALITY\]\s*$", r"\1[REALITY, Hysteria2]", nb, count=1, flags=re.M)
    if host_ip and (explicit_ip or upgrading):
        nb, n_ip = re.subn(r"^(    ip:\s*).*$", lambda m: f"{m.group(1)}{yaml_ip(host_ip)}", nb, count=1, flags=re.M)
        if n_ip == 0:
            if re.search(r"^    domain:.*\n", nb, re.M):
                nb = re.sub(r"^(    domain:.*\n)", lambda m: f"{m.group(1)}    ip: {yaml_ip(host_ip)}\n", nb, count=1, flags=re.M)
            else:
                nb = re.sub(rf"^(  - name: {re.escape(h)}\n)", lambda m: f"{m.group(1)}    ip: {yaml_ip(host_ip)}\n", nb, count=1)
    if nb != block:
        p.write_text(s[:m_existing.start()] + nb + s[m_existing.end():], encoding="utf-8")
        print("upgraded" if upgrading else "updated")
        sys.exit(0)
    print("exists")
    sys.exit(0)

arch = sysname.split("-")[0]
shape_lines = [f"      arch: {arch}"]
if cpu_n.isdigit():
    shape_lines.append(f"      cpu: {cpu_n}")
if re.fullmatch(r"\d+(\.\d+)?", ram_gb):
    shape_lines.append(f"      ram_gb: {ram_gb}")
if disk_gb.isdigit():
    shape_lines.append(f"      disk_gb: {disk_gb}")

domain_yaml = '""' if ip_only else domain
protos_yaml = "[REALITY]" if ip_only else "[REALITY, Hysteria2]"
entry = (
    f"  - name: {h}\n"
    f"    domain: {domain_yaml}\n"
    f"    ip: {yaml_ip(host_ip)}\n"
    f"    provider: null\n"
    f"    account: null\n"
    f"    region: null\n"
    f"    shape:\n"
    + "\n".join(shape_lines) + "\n"
    f"    os: {json.dumps(os_pretty, ensure_ascii=False)}\n"
    f"    stack: system-manager\n"
    f"    status: pending\n"
    f"    ssh: {h}\n"
    f"    host_key: \"\"\n"
    f"    protocols: {protos_yaml}\n"
    f"    services: []\n"
    f"    stats: false\n"
    f"    note: 由 scripts/add-host.sh 生成于 {datetime.date.today().isoformat()}\n\n"
)

# 兼容初始模板里的 `hosts: []`
if re.search(r"^hosts:\s*\[\]\s*$", s, re.M):
    s = re.sub(r"^hosts:\s*\[\]\s*$", "hosts:\n" + entry.rstrip("\n"), s, count=1, flags=re.M)
else:
    m = re.search(r"^  # ── 待重建", s, re.M) or re.search(r"^  # ── 已下线", s, re.M)
    s = s[:m.start()] + entry + s[m.start():] if m else s.rstrip("\n") + "\n\n" + entry

p.write_text(s, encoding="utf-8")
print("added")
PY
)
case "$added" in
  added) log "fleet.yaml 已追加 ${host}（status: pending）" ;;
  upgraded) log "fleet.yaml 已将 ${host} 升级为域名 + Hysteria2 模式（domain: ${domain}）" ;;
  updated) log "fleet.yaml 已更新 ${host} 的域名/IP 配置" ;;
esac

# ── 6. 写入 host_key（供可选仪表盘验签）──────────────────
hk=$(printf '%s\n' "$hk_line" | cut -d" " -f1,2)
fleet_changed=$(python3 - "$host" "$hk" <<'PY'
import re, sys
from pathlib import Path

h, hk = sys.argv[1], sys.argv[2]
p = Path("fleet.yaml")
s = p.read_text(encoding="utf-8")
m = re.search(rf"^  - name: {re.escape(h)}\n(?:(?!^  - ).*\n?)*", s, re.M)
if not m:
    print("nohost"); sys.exit(0)
block = m.group(0)
k = re.search(r'^(    host_key: )"([^"]*)"', block, re.M)
if not k:
    print("nokey"); sys.exit(0)
if k.group(2) == hk:
    print("same"); sys.exit(0)
nb = block[:k.start(2)] + hk + block[k.end(2):]
p.write_text(s[:m.start()] + nb + s[m.end():], encoding="utf-8")
print("updated")
PY
)
case "$fleet_changed" in
  updated) log "fleet.yaml 里 ${host} 的 host_key 已更新" ;;
  same) ;;
  *) log "⚠️  fleet.yaml 里没有 ${host} 的 host_key 字段（${fleet_changed}），可手工补上：${hk}" ;;
esac

python3 scripts/fleet_yaml.py --write-json
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git add .sops.yaml secrets/secrets.sops.yaml "secrets/hosts/${host}.sops.yaml" "$f" fleet.yaml fleet.json
fi
if [ -n "$ram_gb" ] && awk -v r="$ram_gb" 'BEGIN { exit !(r + 0 > 0 && r + 0 < 0.85) }'; then
  log "提示：${host} 内存约 ${ram_gb} GB（< 0.85 GB 微型实例），部署构建时请使用 --builder <同架构大内存节点>（首次未上线服务时可用 ALLOW_SMALL_BUILD=1）"
fi
if [ "$ip_only" = 1 ]; then
  log "完成（纯 IP 直连模式：${host_ip}，仅启用 VLESS+REALITY）。"
  log "无需配置 DNS。请在云厂商安全组放行 TCP 443 并提交 git，然后运行："
else
  log "完成。请先配置 DNS（A/AAAA 记录 + _acme-challenge CNAME）并在云安全组放行 TCP 443 与 UDP 30000-30030，提交 git 后运行："
fi
log "  ./scripts/deploy.sh ${host} --build"
log "  ./scripts/deploy.sh ${host}"
