#!/usr/bin/env bash
#
# 节点冒烟测试：真实启动 sing-box 客户端连一遍目标节点，核对出口 IP 是否等于节点公网 IP。
#
#   ./scripts/smoke-test.sh node1                         单节点：本机直测 REALITY 和 Hysteria2
#   ./scripts/smoke-test.sh node1 --hy2-via node2         本机网络/公司 VPN 拦 UDP 时，借 node2 测 Hysteria2
#   ./scripts/smoke-test.sh node1 --no-hy2                只测 REALITY
#   ./scripts/smoke-test.sh node1 --reality-via node2     REALITY 也借远端节点测
#   ./scripts/smoke-test.sh node1 --user guest-alice      用指定用户的凭据测
#
# 特性：
#   - 包含 status: pending 的节点（上线前可验证），且客户端配置只生成在 mktemp 临时目录，不污染 build/<user>/
#   - 临时目录权限 0700，退出时自动清理（远端临时目录同理）
#   - 只有所有未跳过项均验证出口 IP 匹配才返回 0

set -euo pipefail

usage="用法: smoke-test.sh <host> [--hy2-via <host>] [--reality-via <host>] [--no-hy2] [--user <name>]"
case "${1:-}" in
  -h|--help) echo "$usage"; exit 0 ;;
esac
host="${1:?$usage}"; shift
via="" reality_via="" no_hy2=0 user=""
while [ $# -gt 0 ]; do
  case "$1" in
    --hy2-via) via="${2:?--hy2-via 需要主机名}"; shift 2 ;;
    --reality-via) reality_via="${2:?--reality-via 需要主机名}"; shift 2 ;;
    --no-hy2) no_hy2=1; shift ;;
    --user) user="${2:?--user 需要用户名}"; shift 2 ;;
    -h|--help) echo "$usage"; exit 0 ;;
    *) echo "未知参数: $1（$usage）" >&2; exit 1 ;;
  esac
done

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
[ -n "$user" ] || user=$(python3 scripts/fleet_yaml.py --site default_user 2>/dev/null || echo "owner")

umask 077
tmp=$(mktemp -d)
# shellcheck disable=SC2329
cleanup() { [ -n "${sb_pid:-}" ] && kill "$sb_pid" 2>/dev/null || true; rm -rf "$tmp"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
port="${SMOKE_PORT:-17893}"
fail=0

domain=$(python3 scripts/fleet_yaml.py --get "$host" domain 2>/dev/null || true)
host_ip=$(python3 scripts/fleet_yaml.py --get "$host" ip 2>/dev/null || true)
server="${domain:-$host_ip}"
[ -n "$server" ] || { echo "fleet.yaml 里 ${host} 既没有 domain 也没有 ip" >&2; exit 1; }

ip_meta=$(python3 - "$server" <<'PY'
import ipaddress, sys
raw = sys.argv[1].strip()
if raw.startswith("[") and raw.endswith("]"):
    raw = raw[1:-1]
try:
    addr = ipaddress.ip_address(raw)
    print(f"1\t{addr.version}\t{addr}")
except ValueError:
    print("0\t0\t")
PY
)
IFS=$'\t' read -r is_ip ip_ver want_ip <<<"$ip_meta"

resolve_dns() {
  local ip="" qtype="$2" pat="$3"
  ip=$(dig +short +time=3 +tries=1 "$1" "$qtype" @1.1.1.1 2>/dev/null | grep -E "$pat" | tail -1 || true)
  [ -n "$ip" ] || ip=$(dig +short +time=3 +tries=1 "$1" "$qtype" @8.8.8.8 2>/dev/null | grep -E "$pat" | tail -1 || true)
  [ -n "$ip" ] || ip=$(dig +short +time=3 +tries=1 "$1" "$qtype" 2>/dev/null | grep -E "$pat" | tail -1 || true)
  printf '%s' "$ip"
}

if [ "$is_ip" = 1 ]; then
  server="$want_ip"
  echo "节点 ${host}（纯 IP 直连 → ${want_ip}）"
else
  command -v dig >/dev/null 2>&1 || { echo "缺少 dig 命令，无法查询 ${host} 的 DNS 记录" >&2; exit 1; }
  want_ip=$(resolve_dns "$server" A '^[0-9]+(\.[0-9]+){3}$')
  if [ -n "$want_ip" ]; then
    ip_ver=4
  else
    want_ip=$(resolve_dns "$server" AAAA '^[0-9a-fA-F:]+$')
    [ -n "$want_ip" ] && ip_ver=6
  fi
  [ -n "$want_ip" ] || { echo "解析不到 ${server} 的 A / AAAA 记录：请先在 DNS 控制台配置灰云（DNS Only）记录" >&2; exit 1; }
  case "$want_ip" in
    198.18.*|198.19.*)
      echo "错误：${server} 解析到 Fake-IP（${want_ip}，198.18.0.0/15），疑似被本机代理软件劫持 DNS；请先关闭 Fake-IP / 代理或确保 1.1.1.1 可直连后重试" >&2
      exit 1 ;;
  esac
  echo "节点 ${host}（${server} → ${want_ip}）"
fi

ipify_url="https://api.ipify.org"
[ "$ip_ver" = 6 ] && ipify_url="https://api6.ipify.org"

BAXIAN_INCLUDE_PENDING=1 python3 scripts/client-config.py "$user" --format singbox --out-dir "$tmp/client" >/dev/null \
  || { echo "  ❌ 生成客户端配置失败（client-config.py）"; exit 1; }
cfg="$tmp/client/sing-box.json"

mkcfg() {
  jq --arg s "$server" --arg t "$1" --argjson p "$port" '
    { log: { level: "warn" },
      inbounds: [ { type: "mixed", listen: "127.0.0.1", listen_port: $p } ],
      outbounds: [ .outbounds[] | select(.server == $s and .type == $t) ] }
    | if (.outbounds | length) == 0 then error("没有 \($t) 出站") else . end' "$cfg"
}

run_local() {  # $1 本地配置文件  $2 日志文件 → stdout 出口 IP
  local ip=""
  sb_pid=""
  if ! command -v sing-box >/dev/null 2>&1; then
    echo "NO_LOCAL_SINGBOX"
    return 0
  fi
  trap '[ -n "${sb_pid:-}" ] && kill "$sb_pid" 2>/dev/null || true' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  sing-box run -c "$1" > "$2" 2>&1 & sb_pid=$!
  sleep 3
  ip=$(curl -s -m 15 -x "http://127.0.0.1:${port}" "$ipify_url" || true)
  kill "$sb_pid" 2>/dev/null || true; wait "$sb_pid" 2>/dev/null || true; sb_pid=""
  printf '%s' "$ip"
}

run_remote() {  # $1 测试机  $2 本地配置文件 → stdout 出口 IP（或 NO_SINGBOX）
  ssh -o BatchMode=yes -o ConnectTimeout=20 "$1" "umask 077; d=\$(mktemp -d) || exit 1
    trap 'kill \$pid 2>/dev/null; rm -rf \"\$d\"' EXIT
    cat > \"\$d/c.json\"
    sb=/run/system-manager/sw/bin/sing-box
    [ -x \"\$sb\" ] || sb=\$(ls -d /nix/store/*-sing-box-[0-9]*/bin/sing-box 2>/dev/null \\
      | sed -n 's#^\\(.*-sing-box-\\([0-9][0-9.]*\\)\\)/bin/sing-box\$#\\2 \\1/bin/sing-box#p' | sort -V | tail -1 | cut -d' ' -f2)
    [ -x \"\$sb\" ] || { echo NO_SINGBOX; exit 0; }
    timeout 25 \"\$sb\" run -c \"\$d/c.json\" > \"\$d/log\" 2>&1 & pid=\$!
    sleep 4
    curl -s -m 15 -x http://127.0.0.1:${port} ${ipify_url}" < "$2" || true
}

ip_matches() {
  [ -n "$1" ] || return 1
  if [ "$1" = "$want_ip" ]; then return 0; fi
  if [ "$ip_ver" = 6 ]; then
    python3 - "$1" "$want_ip" <<'PY' 2>/dev/null
import ipaddress, sys
sys.exit(0 if ipaddress.ip_address(sys.argv[1].strip()) == ipaddress.ip_address(sys.argv[2].strip()) else 1)
PY
    return $?
  fi
  return 1
}

report() {  # $1 协议名  $2 得到的 IP
  if ip_matches "$2"; then echo "  ✅ $1：出口 $2"; else echo "  ❌ $1：得到「$2」，应为 ${want_ip}"; fail=1; fi
}

# ── REALITY：默认本机直测；指定 --reality-via 时借远端测 ────
if mkcfg vless > "$tmp/reality.json" 2>"$tmp/err"; then
  ip=""
  if [ -z "$reality_via" ]; then
    ip=$(run_local "$tmp/reality.json" "$tmp/reality.log")
    if [ "$ip" = "NO_LOCAL_SINGBOX" ]; then
      echo "  ❌ REALITY：本机没有 sing-box（可运行 ./scripts/install-deps.sh 自动安装），或用 --reality-via <节点> 远端测试"; fail=1
    elif ip_matches "$ip"; then
      report "REALITY（本机）" "$ip"
    else
      echo "  ⚠️  REALITY 本机不通（得到「${ip}」），日志："
      sed 's/^/    /' "$tmp/reality.log" | tail -3
      if [ -n "$via" ]; then
        reality_via="$via"
      else
        report "REALITY（本机）" "$ip"
      fi
    fi
  fi
  if [ -n "$reality_via" ]; then
    ip=$(run_remote "$reality_via" "$tmp/reality.json")
    if [ "$ip" = NO_SINGBOX ]; then echo "  ❌ REALITY：${reality_via} 上没有 Nix 版 sing-box"; fail=1
    else report "REALITY（经 ${reality_via}）" "$ip"; fi
  fi
else
  echo "  ❌ REALITY：$(cat "$tmp/err")"; fail=1
fi

# ── Hysteria2：纯 IP 模式自动跳过；域名模式默认本机直测，传 --hy2-via 借远端测 ──
if [ "$no_hy2" = 1 ]; then
  echo "  ⏭  Hysteria2：跳过（--no-hy2）"
elif [ "$is_ip" = 1 ]; then
  echo "  ⏭  Hysteria2：跳过（纯 IP 模式仅启用 VLESS+REALITY）"
elif mkcfg hysteria2 > "$tmp/hy2.json" 2>"$tmp/err"; then
  if [ -n "$via" ]; then
    ip=$(run_remote "$via" "$tmp/hy2.json")
    if [ "$ip" = NO_SINGBOX ]; then echo "  ❌ Hysteria2：${via} 上没有 Nix 版 sing-box"; fail=1
    else report "Hysteria2（经 ${via}，含端口跳跃）" "$ip"; fi
  else
    ip=$(run_local "$tmp/hy2.json" "$tmp/hy2.log")
    if [ "$ip" = "NO_LOCAL_SINGBOX" ]; then
      echo "  ❌ Hysteria2：本机没有 sing-box（可运行 ./scripts/install-deps.sh 自动安装），或用 --hy2-via <节点> / --no-hy2"; fail=1
    elif ip_matches "$ip"; then
      report "Hysteria2（本机，含端口跳跃）" "$ip"
    else
      echo "  ⚠️  Hysteria2 本机不通（得到「${ip}」），日志："
      sed 's/^/    /' "$tmp/hy2.log" | tail -3
      echo "     提示：如本机处于公司网络 / WARP 等拦截 UDP 的环境，可用 --hy2-via <另一台节点> 借节点测试，或 --no-hy2 跳过。"
      report "Hysteria2（本机，含端口跳跃）" "$ip"
    fi
  fi
else
  echo "  ❌ Hysteria2：$(cat "$tmp/err")"; fail=1
fi

exit "$fail"
