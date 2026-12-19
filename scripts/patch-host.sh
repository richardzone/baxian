#!/usr/bin/env bash
#
# 宿主机的安全补丁：报告现状，按固定流程打补丁。
#
#   ./scripts/patch-host.sh node1              只报告（默认，只读）
#   ./scripts/patch-host.sh node1 --apply      装更新：Ubuntu 只装安全更新，OL8 整体升小版本（会写机器）
#   ./scripts/patch-host.sh node1 --status     等上一次 --apply 结束（断线后重新接上用）
#   ./scripts/patch-host.sh node1 --reboot     安全检查后重启并等它回来（会短暂中断该节点代理）
#
# 补丁基线定义在 modules/security-sm.nix 的 minKernel，部署后写入 /etc/baxian/security.json。
# 升级在目标机上作为 transient systemd unit 独立运行，SSH 断开不影响事务完成。
# SSH 使用 ~/.ssh/config 里的同名别名（与 deploy.sh 一致）。

set -euo pipefail

usage="用法: patch-host.sh <host> [--apply|--status|--reboot]"
case "${1:-}" in
  -h|--help) echo "$usage"; exit 0 ;;
esac
host="${1:?$usage}"; shift
mode=report
case "${1:-}" in
  "") ;;
  --apply|--status|--reboot) mode="${1#--}"; shift ;;
  -h|--help) echo "$usage"; exit 0 ;;
  *) echo "未知参数: $1（${usage}）" >&2; exit 1 ;;
esac
[ $# -eq 0 ] || { echo "多余的参数: $*（${usage}）" >&2; exit 1; }

unit=baxian-patch
log_file=/root/baxian-patch.log
poll_secs="${PATCH_POLL_SECS:-30}"; [ "$poll_secs" -ge 5 ] 2>/dev/null || poll_secs=5
max_wait_secs=$((3 * 3600))

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15)
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
tsh() { ssh -n "${ssh_opts[@]}" "$host" "$@"; }

# shellcheck disable=SC2016
mem_check='
mem_mb=$(awk "/^MemTotal:/{print int(\$2/1024)}" /proc/meminfo)
swap_mb=$(awk "/^SwapTotal:/{print int(\$2/1024)}" /proc/meminfo)
if [ -z "$mem_mb" ] || [ -z "$swap_mb" ]; then
  echo "读不到 /proc/meminfo 里的内存信息"
elif [ "$mem_mb" -lt 2048 ] && [ "$swap_mb" -lt 1024 ]; then
  echo "内存 ${mem_mb} MB、swap ${swap_mb} MB，跑 dnf 会 OOM。先跑 deploy.sh <host> --prepare 补 swap"
else
  echo ok
fi'

report() {
  ssh "${ssh_opts[@]}" "$host" "sudo -n bash -s -- $(printf %q "$mem_check")" <<'REMOTE'
set -uo pipefail
export LC_ALL=C PATH=/run/system-manager/sw/bin:/usr/sbin:/usr/bin:/sbin:/bin
. /etc/os-release
kr=$(uname -r)
echo "系统        ${PRETTY_NAME:-${ID:-unknown}}"
echo "内核        ${kr}（已运行 $(awk '{printf "%d", $1/86400}' /proc/uptime) 天）"

mtime() { [ -e "$1" ] && date -d "@$(stat -c %Y "$1")" '+%F %R %z'; }
numver() { printf '%s\n' "$1" | grep -Eo '^[0-9]+([.-][0-9]+)*'; }
cf_fixed=0
sec=/etc/baxian/security.json
if [ ! -r "$sec" ] || ! command -v jq >/dev/null; then
  echo "基线        未知：$sec 不存在或没有 jq（这台还没部署 security-sm.nix？）"
else
  hit=0
  while IFS=$'\t' read -r match min reason; do
    printf '%s\n' "$kr" | grep -Eq -- "$match" || continue
    hit=1
    a=$(numver "$kr"); b=$(numver "$min")
    if [ -z "$a" ] || [ -z "$b" ]; then
      echo "基线        未知：版本号解析失败（$kr / ${min}）"
    elif [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -1)" = "$b" ]; then
      echo "基线        通过：$kr ≥ ${min}（${reason}）"
      case "$reason" in *CVE-2026-31431*) cf_fixed=1 ;; esac
    else
      echo "基线        未达到：要 ≥ ${min}（${reason}）"
    fi
  done < <(jq -r '.minKernel[] | "\(.match)\t\(.min)\t\(.reason)"' "$sec")
  [ "$hit" = 1 ] || echo "基线        未知：基线里没有匹配 $kr 的内核系列，去 modules/security-sm.nix 补一条"
fi

mem=$(bash -c "$1")

stale_n=0; stale_names=""
for d in /proc/[0-9]*; do
  if grep -qE ' /(usr/)?(s?bin|lib[^ ]*)/[^ ]+ \(deleted\)$' "$d/maps" 2>/dev/null; then
    stale_n=$((stale_n + 1)); stale_names="$stale_names $(cat "$d/comm" 2>/dev/null)"
  fi
done
stale_names=$(printf '%s\n' $stale_names | sort -u | head -6 | tr '\n' ' ')
no_reboot() {
  if [ "$stale_n" -gt 0 ]; then
    echo "重启        需要（${stale_n} 个进程还在用升级前的库或程序：${stale_names}）"
  else
    echo "重启        不需要"
  fi
}

if [ -f /var/run/reboot-required ]; then
  echo "重启        需要（$(sort -u /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ')）$( [ "$stale_n" -gt 0 ] && echo "；另有 ${stale_n} 个进程在用旧库" )"
elif command -v dnf >/dev/null; then
  if [ "$mem" != ok ]; then
    echo "重启        未查：$mem"
  else
    case "$kr" in *uek*) kpkg=kernel-uek ;; *) kpkg=kernel-core ;; esac
    newest=$(rpm -q --last "$kpkg" 2>/dev/null | head -1 | awk '{print $1}' | sed -E "s/^${kpkg}-//")
    why=""
    [ -n "$newest" ] && [ "$newest" != "$kr" ] && why="新内核 $newest "
    nr=$(dnf -C -q needs-restarting -r 2>&1); rc=$?
    failed=0
    if printf '%s\n' "$nr" | grep -q 'Reboot is required'; then
      why="$why$(printf '%s\n' "$nr" | grep '^ *\*' | tr -d ' *' | tr '\n' ' ')"
    elif ! printf '%s\n' "$nr" | grep -q 'Reboot should not be necessary'; then
      failed=1
    fi
    if [ -n "$why" ]; then
      echo "重启        需要（${why}）$( [ "$failed" = 1 ] && echo "；needs-restarting 失败 rc=${rc}，没查内核以外的包" )"
    elif [ "$failed" = 1 ]; then
      echo "重启        未查：needs-restarting 失败（rc=${rc}），内核是最新装的那个"
    else
      no_reboot
    fi
  fi
else
  no_reboot
fi

if command -v apt-get >/dev/null; then
  if sim=$(apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null); then
    held=$(apt-mark showhold 2>/dev/null | tr '\n' ' ')
    pkgs=$(printf '%s\n' "$sim" | awk '/^Inst /{print $2}'; printf '%s\n' $held)
    n=0
    if [ -n "$pkgs" ]; then
      held_sec=""
      while read -r p inst secv; do
        if dpkg --compare-versions "$secv" gt "$inst"; then
          n=$((n + 1))
          case " $held " in *" $p "*) held_sec="$held_sec $p" ;; esac
        fi
      done < <(apt-cache policy $(printf '%s\n' $pkgs | sort -u) 2>/dev/null | awk '
        function out() { if (p != "" && best != "" && inst != "(none)") print p, inst, best }
        /^[^ ].*:$/ { out(); p = substr($0, 1, length($0) - 1); inst = ""; best = ""; cur = ""; next }
        /^  Installed:/ { inst = $2; next }
        /^ +(\*\*\* )?[^ ]+ -?[0-9]+$/ { cur = (NF == 3) ? $2 : $1; next }
        /security/ { if (cur != "" && best == "") best = cur; next }
        END { out() }')
    fi
    stamp=$(mtime /var/lib/apt/periodic/update-success-stamp)
    echo "安全更新    $n 个包有待装的安全更新（上次 apt update 成功：${stamp:-未知}）"
    [ -n "${held_sec:-}" ] && echo "            ⚠️ 其中被 hold 住、不会自动装的：${held_sec# }"
  else
    echo "安全更新    未查：apt-get -s 失败"
  fi
  meta=$(dpkg-query -W -f='${Package} ${db:Status-Abbrev}\n' 'linux-image-*' 2>/dev/null | grep -Ev '^linux-image-(unsigned-)?[0-9]' | grep -Ec ' [ih]i' || true)
  if [ "${meta:-0}" = 0 ]; then
    echo "内核元包    ⚠️ 没装（比如 linux-image-generic），apt 和 --apply 都不会装新内核，基线永远到不了。"
    echo "            经确认后装一次元包：sudo apt-get install linux-image-generic"
  fi
  procmd=$(command -v pro || command -v ua || true)
  if [ -n "$procmd" ] && "$procmd" status 2>/dev/null | grep -Eq '^esm-infra +yes +enabled'; then
    echo "Ubuntu Pro  已 attach，esm-infra 已启用"
  elif [ "${VERSION_ID:-}" = 20.04 ]; then
    echo "Ubuntu Pro  未启用 esm-infra"
    echo "            ⚠️ 20.04 已过标准支持期：不开 ESM 就收不到安全更新"
  fi
elif [ "$mem" != ok ]; then
  echo "安全更新    未查：$mem"
else
  cache=$(for r in $(dnf -C -q repolist --enabled 2>/dev/null | awk 'NR>1{print $1}' | grep -Ei '^(ol[0-9]+_(baseos|appstream|UEK)|baseos|appstream)'); do
            f=/var/cache/dnf/$r.solv; [ -f "$f" ] && echo "$(mtime "$f") $r"
          done | sort | head -1)
  if adv=$(dnf -C -q updateinfo list --security 2>/dev/null); then
    n=$(printf '%s\n' "$adv" | awk 'NF{print $1}' | sort -u | grep -c . || true)
    echo "安全更新    $n 个公告待装（按本机 dnf 缓存，最旧系统仓库缓存：${cache:-未知}）"
  else
    echo "安全更新    未查：dnf updateinfo 失败"
  fi
fi

aead=$(grep -h '^CONFIG_CRYPTO_USER_API_AEAD=' "/boot/config-$kr" 2>/dev/null | cut -d= -f2)
if [ -z "$aead" ]; then
  if grep -q '/algif_aead\.ko' "/lib/modules/$kr/modules.builtin" 2>/dev/null; then aead=y
  elif ls "/lib/modules/$kr/kernel/crypto/"algif_aead.ko* >/dev/null 2>&1; then aead=m
  fi
fi
rule=$(modprobe -c 2>/dev/null | grep -Ec '^install algif_aead (/usr)?/bin/(false|true)' || true)
[ "${rule:-0}" -gt 0 ] && rule=1 || rule=0
if [ "$aead" = y ] && [ "$cf_fixed" = 1 ]; then
  echo "Copy Fail   algif_aead 编进了内核，但内核已达到修复 Copy Fail 的基线"
elif [ "$aead" = y ] && grep -Eq '(^| )initcall_blacklist=([^ ]*,)?algif_aead_init(,| |$)' /proc/cmdline; then
  echo "Copy Fail   algif_aead 编进了内核，已用启动参数 initcall_blacklist=algif_aead_init 屏蔽"
elif [ "$aead" = y ]; then
  echo "Copy Fail   algif_aead 编进了内核，modprobe 规则无效：升内核或加 initcall_blacklist=algif_aead_init"
elif [ -z "$aead" ]; then
  echo "Copy Fail   未知：读不到内核配置"
elif grep -q '^algif_aead ' /proc/modules; then
  echo "Copy Fail   ⚠️ algif_aead 已加载$( [ "$rule" = 1 ] && echo '（规则在，但拦不住已加载的模块）' || echo '，也没有屏蔽规则' )：rmmod algif_aead 或重启"
elif [ "$rule" = 1 ]; then
  echo "Copy Fail   algif_aead 已屏蔽"
else
  echo "Copy Fail   algif_aead 没屏蔽"
fi

if [ -e /usr/bin/pkexec ]; then
  pk=$(rpm -q polkit 2>/dev/null || dpkg-query -W -f='${Version}' polkitd 2>/dev/null || dpkg-query -W -f='${Version}' policykit-1 2>/dev/null)
  if [ -u /usr/bin/pkexec ]; then
    echo "PwnKit      pkexec 有 setuid 位（polkit ${pk}；OL8 要 ≥ 0.115-13，Ubuntu 20.04 要 ≥ 0.105-26ubuntu1.2）"
  else
    echo "PwnKit      pkexec 没有 setuid 位"
  fi
else
  echo "PwnKit      没装 pkexec"
fi
REMOTE
}

# shellcheck disable=SC2016
apply_script='
set -uo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
. /etc/os-release
run() {
  if command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -q || return $?
    unattended-upgrade -v
  elif command -v dnf >/dev/null; then
    if [ "${ID:-}" = ol ] && [[ "${VERSION_ID:-}" == 8* ]]; then
      dnf -y --disablerepo="*" --enablerepo="ol8_baseos_latest,ol8_appstream,ol8_UEKR6,ol8_addons,ol8_oci_included" upgrade
    else
      echo "提示：检测到非 Oracle Linux 8 发行版（${PRETTY_NAME:-${ID:-unknown}}），执行默认安全升级（dnf -y --security upgrade）"
      dnf -y --security upgrade
    fi
  else
    echo "不认识的包管理器"; return 2
  fi
}
run; echo "EXIT=$?"'

preflight() {
  ssh "${ssh_opts[@]}" "$host" "sudo -n bash -s -- $(printf %q "$mem_check")" <<'REMOTE'
set -uo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
. /etc/os-release
if systemctl is-active --quiet baxian-patch 2>/dev/null; then
  echo "上一次 --apply 还在跑，用 --status 接上" >&2; exit 2
fi
if command -v apt-get >/dev/null; then
  if ! command -v unattended-upgrade >/dev/null 2>&1; then
    echo "缺少 unattended-upgrade 命令，无法仅安装安全更新。" >&2
    echo "请先在目标机安装：sudo apt-get install -y unattended-upgrades" >&2
    exit 2
  fi
  procmd=$(command -v pro || command -v ua || true)
  if [ "${VERSION_ID:-}" = 20.04 ] && ! { [ -n "$procmd" ] && "$procmd" status 2>/dev/null | grep -Eq '^esm-infra +yes +enabled'; }; then
    echo "Ubuntu 20.04 已过标准支持期，没启用 esm-infra 就拿不到安全更新。" >&2
    echo "请先由用户自行 attach Ubuntu Pro，再重跑 --apply。" >&2
    exit 2
  fi
elif command -v dnf >/dev/null; then
  mem=$(bash -c "$1")
  [ "$mem" = ok ] || { echo "$mem" >&2; exit 2; }
fi
REMOTE
}

wait_patch() {
  local waited=0 st last
  while :; do
    st=$(tsh "systemctl is-active $unit 2>/dev/null; sudo -n tail -1 $log_file 2>/dev/null; true" || echo "ssh-failed")
    last=$(printf '%s\n' "$st" | tail -1)
    case "$st" in
      ssh-failed) last=ssh-failed ;;
    esac
    case "$last" in
      EXIT=0) log "${host}：更新装完了（日志时间 $(tsh "sudo -n stat -c %y $log_file" 2>/dev/null | cut -c1-16)）"; return 0 ;;
      EXIT=*) log "${host}：更新失败（${last#EXIT=}），最后的日志："; tsh "sudo -n tail -30 $log_file" >&2 || true; return 1 ;;
      ssh-failed) log "${host}：连不上，${poll_secs} 秒后重试（升级在目标机上照常跑）" ;;
      *) case "$st" in
           active*|activating*|deactivating*|reloading*)
                log "${host}：还在装…（$(printf '%s\n' "$st" | tail -1 | cut -c1-100)）" ;;
           *) log "${host}：$unit 没在跑，日志里也没有结果（${st}）"; return 1 ;;
         esac ;;
    esac
    sleep "$poll_secs"; waited=$((waited + poll_secs))
    if [ "$waited" -ge "$max_wait_secs" ]; then
      log "${host}：等了 $((max_wait_secs / 3600)) 小时还没完，之后用 --status 接上"; return 1
    fi
  done
}

apply() {
  preflight
  log "${host}：开始装更新（不重启；在目标机上作为 $unit 运行，断线后用 --status 接上）"
  ssh "${ssh_opts[@]}" "$host" "sudo -n tee /root/baxian-patch.sh >/dev/null && sudo -n chmod 700 /root/baxian-patch.sh" <<<"$apply_script"
  tsh "sudo -n rm -f $log_file && sudo -n systemd-run --unit=$unit --collect --quiet --setenv=NEEDRESTART_SUSPEND=1 /bin/bash -c '/bin/bash /root/baxian-patch.sh > $log_file 2>&1'"
  wait_patch
}

# 写成单引号变量再用 <<< 喂进去，兼容 macOS bash 3.2
# shellcheck disable=SC2016
busy_check='
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
systemctl is-active --quiet "$1" && echo "unit $1 正在运行"
for fd in /proc/[0-9]*/fd/*; do
  t=$(readlink "$fd" 2>/dev/null) || continue
  case "$t" in
    (/var/lib/dpkg/lock|/var/lib/dpkg/lock-frontend|/var/lib/apt/lists/lock|/var/cache/apt/archives/lock|/var/lib/rpm/.rpm.lock)
      p=${fd#/proc/}; p=${p%%/*}; echo "进程 ${p}（$(cat "/proc/$p/comm" 2>/dev/null)）打开着 ${t}" ;;
  esac
done | sort -u
for p in $(pgrep -x "dnf|dnf-3|yum|dnf-automatic"); do echo "进程 ${p}（$(cat "/proc/$p/comm" 2>/dev/null)）在跑"; done
if command -v dpkg >/dev/null; then
  if ! a=$(dpkg --audit 2>&1); then echo "dpkg --audit 执行失败，查不了有没有没装完的包：${a}"
  elif [ -n "$a" ]; then echo "dpkg --audit 报告有没装完的包（先跑 dpkg --configure -a）"
  fi
fi
if command -v rpm >/dev/null; then
  if ! q=$(rpm -qa --qf "%{NAME}.%{ARCH}\n" 2>&1); then
    echo "rpm -qa 执行失败，rpm 数据库可能坏了：$(printf "%s" "$q" | head -c 200)"
  else
    d=$(printf "%s\n" "$q" | grep -Ev "^(kernel|gpg-pubkey)" | sort | uniq -d | tr "\n" " ")
    [ -n "$d" ] && echo "rpm 里有重复的包，上一次事务可能没做完：${d}（先跑 dnf check / dnf history）"
  fi
fi
if command -v grubby >/dev/null; then
  k=$(grubby --default-kernel 2>/dev/null)
  if [ -z "$k" ]; then echo "grubby 查不到默认内核"
  else
    v=${k#/boot/vmlinuz-}; img=/boot/initramfs-$v.img
    [ -s "$img" ] || echo "默认内核 $v 没有 initramfs（$img 不存在或为空）：先跑 dracut -f $img $v"
  fi
fi
if [ -f "$2" ]; then
  grep -Eqi "scriptlet failure|error in .*scriptlet|dracut.*(error|failed)" "$2" \
    && echo "上一次 --apply 的日志 $2 里有安装脚本（scriptlet）失败，先查清楚"
  l=$(tail -1 "$2")
  case "$l" in
    (EXIT=0) ;;
    (*) echo "上一次 --apply 的日志 $2 没以 EXIT=0 结尾（${l}）：确认没问题后删掉它再重试" ;;
  esac
fi
exit 0'

reboot_host() {
  local before after
  local poll_opts=(-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=15)
  before=$(tsh 'cat /proc/sys/kernel/random/boot_id')
  tsh 'sudo -n true' || { log "${host}：没有免密 sudo，不能重启"; return 1; }
  local busy
  if ! busy=$(ssh "${ssh_opts[@]}" "$host" "sudo -n bash -s -- $unit $log_file" <<<"$busy_check"); then
    log "${host}：查不了包管理器的状态（SSH 或 sudo 失败），不重启"; return 1
  fi
  if [ -n "$busy" ]; then
    log "${host}：包管理器还在忙，或者上一次装到一半，不能重启："
    printf '  %s\n' "$busy" >&2
    return 1
  fi
  log "${host}：重启（这台的代理会短暂中断直到恢复）"
  local sent=0 i now
  for i in 1 2 3; do
    if tsh 'sudo -n systemd-run --quiet --unit=baxian-reboot --property=CollectMode=inactive-or-failed --on-active=5 --timer-property=AccuracySec=1s /bin/systemctl reboot'; then
      sent=1; break
    fi
    [ "$i" = 3 ] && break
    log "${host}：重启命令可能没送到（第 ${i} 次），10 秒后检查 boot_id"
    sleep 10
    now=$(ssh -n "${poll_opts[@]}" "$host" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
    if [ -z "$now" ] || [ "$now" != "$before" ]; then
      log "${host}：连不上或已换 boot_id，重启可能已开始，不再重试"; sent=maybe; break
    fi
  done
  if [ "$sent" = 0 ]; then
    log "${host}：3 次都没确认重启命令送到，继续观察 boot_id"
  fi
  local n
  for n in $(seq 1 60); do
    sleep 10
    after=$(ssh -n "${poll_opts[@]}" "$host" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
    if [ -n "$after" ] && [ "$after" = "$before" ] && [ "$n" -ge 12 ]; then
      log "${host}：2 分钟后 boot_id 没变，重启未发生，请稍后重试"
      return 1
    fi
    if [ -n "$after" ] && [ "$after" != "$before" ]; then
      log "${host}：已重启回来"
      tsh 'uname -r; systemctl is-active sing-box' >&2 || true
      log "接下来跑：./scripts/smoke-test.sh $host"
      return 0
    fi
  done
  log "${host}：约 10 分钟内未恢复，请去云控制台查看串口输出"
  return 1
}

case "$mode" in
  report) report ;;
  apply)  apply; report ;;
  status) wait_patch; report ;;
  reboot) reboot_host; report ;;
esac
