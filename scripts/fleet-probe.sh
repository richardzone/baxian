#!/usr/bin/env bash
#
# fleet 只读探针：每行输出一个 "@key value"，解析在 cloudflare/fleet-core.js（parseProbe）。
# 两种运行方式（脚本内容完全相同）：
#   - 本机通过 scripts/fleet-status.sh SSH 喂给远端 bash（普通用户 + sudo -n）
#   - 节点上 modules/fleet-report.nix 的 systemd timer 以 root 运行并签名上报
#
# 只用只读命令，不改任何系统状态。环境变量 DOMAIN 为本机域名（查找 sing-box ACME 证书）。

export LC_ALL=C PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/run/system-manager/sw/bin"
if [ "$(id -u)" = 0 ]; then S() { "$@" 2>/dev/null; }; else S() { sudo -n "$@" 2>/dev/null; }; fi

echo "@now $(date +%s)"
echo "@hostname $(hostname)"
# shellcheck disable=SC1091
. /etc/os-release 2>/dev/null && echo "@os ${PRETTY_NAME:-?}"
echo "@kernel $(uname -r)"
echo "@arch $(uname -m)"
echo "@nproc $(nproc)"
echo "@loadavg $(cut -d' ' -f1-3 /proc/loadavg)"
echo "@uptime $(cut -d' ' -f1 /proc/uptime)"
awk '/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/{sub(":","",$1); print "@mem " $1 " " $2}' /proc/meminfo
df -P -k / | awk 'NR==2{print "@disk " $2 " " $3 " " $4}'

iface=$(ip route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
[ -n "$iface" ] || iface=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
echo "@iface ${iface}"
if [ -f /etc/vnstat-baxian.conf ] && command -v vnstat >/dev/null; then
  echo "@vnstat_src baxian"
  echo "@vnstat_json $(S "$(command -v vnstat)" --config /etc/vnstat-baxian.conf --json m -i "$iface" | tr -d '\n')"
elif command -v vnstat >/dev/null; then
  echo "@vnstat_src system"
  echo "@vnstat_json $(vnstat --json m -i "$iface" 2>/dev/null | tr -d '\n')"
fi

units="sing-box baxian-firewall baxian-vnstat baxian-fleet-report.timer"
for u in $units; do
  echo "@unit $u $(systemctl is-active "$u" 2>/dev/null || true)"
done

# 出站限制表：检查 inet baxian-egress 是否存在且匹配 sing-box 当前 UID
if [ "$(systemctl show --property=LoadState --value sing-box 2>/dev/null)" = loaded ]; then
  if [[ "$(systemctl show --property=ExecStartPost --value sing-box 2>/dev/null)" != *baxian-egress-guard* ]]; then
    echo "@egress off"
  else
    nft=$(systemctl show --property=ExecStopPost --value sing-box 2>/dev/null | grep -o '/nix/store/[^ ;]*/bin/nft' | head -n 1 || true)
    [ -n "$nft" ] && [ -x "$nft" ] || nft=$(command -v nft || true)
    pid=$(systemctl show --property=MainPID --value sing-box 2>/dev/null)
    uid=""
    case "$pid" in ''|0|*[!0-9]*) ;; *) uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$pid/status" 2>/dev/null) ;; esac
    if [ "$(systemctl show --property=ActiveState --value sing-box 2>/dev/null)" != active ] || [ -z "$uid" ] || [ "$uid" = 0 ]; then
      echo "@egress inactive"
    elif [ -z "$nft" ] || ! tables=$(S "$nft" list tables); then
      echo "@egress unknown"
    elif ! grep -qx 'table inet baxian-egress' <<< "$tables"; then
      echo "@egress missing"
    else
      if ! t=$(S "$nft" -n list table inet baxian-egress); then
        echo "@egress unknown"
      else
        sk=$(grep -o 'meta skuid [0-9]*' <<< "$t" | awk '{print $3}' | sort -u | tr '\n' ' ')
        if [ "$sk" = "$uid " ]; then echo "@egress ok"; else echo "@egress uid-mismatch"; fi
      fi
    fi
  fi
fi

# 监听端口（只报协议与端口，不报进程信息）
ss -H -lntu 2>/dev/null | awk '{n=split($5,a,":"); print "@listen " $1 " " a[n]}' | sort -u

# sing-box ACME 证书到期时间
certs() {
  S find "$1" -name "$2.crt" 2>/dev/null | while read -r f; do
    end=$(S openssl x509 -enddate -noout -in "$f" | cut -d= -f2)
    t=0
    if [ -n "$end" ]; then t=$(date -d "$end" +%s 2>/dev/null) || t=0; fi
    echo "@cert ${t:-0} $f"
  done
}
if [ -n "${DOMAIN:-}" ] && S test -d /var/lib/private/sing-box/acme; then certs /var/lib/private/sing-box/acme "${DOMAIN}"; fi

if [ -r /var/lib/baxian/deployed ]; then
  sed -n 's/^\(out\|commit\|dirty\|time\)=\(.*\)$/@deployed_\1 \2/p' /var/lib/baxian/deployed
fi
if [ -f /var/lib/system-manager/state/system-manager-state.json ]; then
  echo "@sm_profile $(S grep -m1 -o '/nix/store/[a-z0-9]*-system-manager' /root/baxian-activate.log)"
  echo "@sm_activated $(stat -c %Y /var/lib/system-manager/state/system-manager-state.json)"
fi
echo "@end"
