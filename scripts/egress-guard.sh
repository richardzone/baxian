# baxian-egress-guard：只拦 sing-box 发往内网 / 元数据 / 回环的新连接。
#
# sing-box 按会话路由：UDP 会话只在第一个包时匹配一次路由规则（含 resolve + 私网拒绝），
# 同一会话后面发往别的地址的包不再检查。所以在节点防火墙上再补一层，按 sing-box 这次的 UID 匹配。
#
# 由 sing-box.service 的 ExecStartPost=-+ 以 root 调用（MAINPID 由 systemd 提供），ExecStopPost 删表。
# 单独一张 table inet baxian-egress：加载失败只少这一层防护，不影响 sing-box、baxian 表和宿主防火墙。
#
# 测试可覆盖：BAXIAN_PROC（默认 /proc）、BAXIAN_WAIT（等 sing-box 切用户的秒数，默认 10）
set -euo pipefail

# 老 systemd（如 OL8 的 239）不保证给 ExecStartPost 传 MAINPID：没有就问宿主 systemctl
pid="${MAINPID:-}"
if [ -z "$pid" ]; then
  sc=$(command -v systemctl 2>/dev/null || PATH="/usr/bin:/bin" command -v systemctl 2>/dev/null || true)
  [ -z "$sc" ] || pid=$("$sc" show -p MainPID --value sing-box.service 2>/dev/null || true)
fi
case "$pid" in ''|0|*[!0-9]*) echo "baxian-egress-guard：拿不到 sing-box 的主进程 PID" >&2; exit 1 ;; esac
proc="${BAXIAN_PROC:-/proc}"

# Type=simple 下 systemd fork 完就跑 ExecStartPost，此时子进程可能还没 setresuid 到 DynamicUser。
# 最多等 BAXIAN_WAIT 秒，直到 UID 不是 0 且已 exec 成 sing-box。
uid="" tries=$(( ${BAXIAN_WAIT:-10} * 10 ))
while [ "$tries" -gt 0 ]; do
  u=$(awk '/^Uid:/ { print $2; exit }' "${proc}/${pid}/status" 2>/dev/null || true)
  exe=$(readlink "${proc}/${pid}/exe" 2>/dev/null || true)
  if [ -n "$u" ] && [ "$u" != 0 ] && [[ "$exe" == */bin/sing-box ]]; then uid="$u"; break; fi
  tries=$((tries - 1)); sleep 0.1
done
case "$uid" in
  ''|*[!0-9]*) echo "baxian-egress-guard：等了 ${BAXIAN_WAIT:-10} 秒还没看到 sing-box（pid ${pid}）切到非 root 用户，不加规则" >&2; exit 1 ;;
esac

# 代理流量 DNS 已在 modules/proxy-lib.nix 显式指向公网 DNS（public-dns）；
# nftables 层仍保留 53 端口放行、不读 resolv.conf，确保 Go/certmagic（ACME）在
# Ubuntu systemd-resolved（127.0.0.53）及动态 DHCP 宿主机上不会因 fail-closed 断解析。
rules=$(mktemp); trap 'rm -f "$rules"' EXIT
priv4="0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4"
priv6="::/127, ::ffff:0:0/96, fc00::/7, fe80::/10, ff00::/8"

# 发往这些地址的 UDP 不能直接在 output reject（sendto 返回 EPERM 会导致 sing-box 关掉整个 UDP 会话）：
# DNAT 到本机无人监听的 127.0.0.1:9 并在 input 静默丢弃；UDP 以外协议和 IPv6 直接 reject。
{
  echo "table inet baxian-egress"
  echo "delete table inet baxian-egress"
  echo "table inet baxian-egress {"
  echo "  chain nat_out {"
  echo "    type nat hook output priority -100; policy accept;"
  echo "    meta skuid ${uid} jump nat_guard"
  echo "  }"
  echo "  chain nat_guard {"
  echo "    udp dport 53 return"
  echo "    ip daddr { ${priv4} } meta l4proto udp dnat ip to 127.0.0.1:9"
  echo "  }"
  echo "  chain output {"
  echo "    type filter hook output priority 0; policy accept;"
  echo "    meta skuid ${uid} jump guard"
  echo "  }"
  echo "  chain guard {"
  echo "    ct state established,related accept"
  echo "    meta l4proto { tcp, udp } th dport 53 accept"
  echo "    ip daddr 127.0.0.1 udp dport 9 ct status dnat counter accept"
  echo "    ip daddr { ${priv4} } counter reject"
  echo "    ip6 daddr { ${priv6} } counter reject"
  echo "  }"
  echo "  chain input {"
  echo "    type filter hook input priority 0; policy accept;"
  echo "    ip daddr 127.0.0.1 udp dport 9 ct status dnat counter drop"
  echo "  }"
  echo "}"
} > "$rules"
nft -f "$rules"
echo "baxian-egress-guard：已对 sing-box（uid ${uid}）加载出站限制（内网 UDP 静默丢弃，其他协议 reject，53 端口放行）"
