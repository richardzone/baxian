#!/usr/bin/env bash
#
# 部署一台主机：校验配置同步与 git 跟踪 → 同步到构建机 → 构建 →（如跨机）拷贝闭包 → 激活并做健康检查。
#
#   ./scripts/deploy.sh node1                    构建并激活（在 node1 本机构建）
#   ./scripts/deploy.sh node1 --build            只构建，不激活
#   ./scripts/deploy.sh node1 --status           等上一次构建结束（断线重连用）
#   ./scripts/deploy.sh node1 --follow           实时滚动远端构建日志（Ctrl-C 退出）
#   ./scripts/deploy.sh node1 --prepare          只准备构建机：装 Nix、按内存补 swap、限制并发
#   ./scripts/deploy.sh node2 --builder node1    在同架构的 node1 上构建，再拷到 node2 激活
#   ./scripts/deploy.sh node1 --activate <path>  直接激活已有闭包（也用于按 system-manager 代际回滚）
#
# 安全与稳定性机制：
#   - 部署前检查 fleet.json 与 fleet.yaml 同步、关键文件均已被 git 跟踪、secrets 均已 SOPS 加密且 host 密钥仅 2 个收件人
#   - 拒绝在 shape.ram_gb < 0.85 的微型实例上本机构建（拦 512 MB / 682 MB，不误伤标称 1 GB 实测 ~0.95 GB；可用 --builder 或 ALLOW_SMALL_BUILD=1）
#   - 构建通过 systemd-run 脱离 SSH 运行，断网不影响构建
#   - 激活前先登记 system-manager profile 与 GC root，避免每周 Nix GC 误删在跑闭包
#   - 仅当渲染后的 sing-box 配置确实变化时才重启 sing-box；配置渲染/校验失败不重启、不写 deployed
#
# ⚠️ 激活可能重启 sing-box。对已有客户端在用的节点，先确认可以短暂中断。

set -euo pipefail

usage="用法: deploy.sh <host> [--build|--status|--follow|--prepare|--prepare-nix-only|--activate <store path>] [--builder <host>] [--force]"
case "${1:-}" in
  -h|--help) echo "$usage"; exit 0 ;;
esac
host="${1:?$usage}"
shift
mode="switch"
builder=""
force=0
prebuilt=""
while [ $# -gt 0 ]; do
  case "$1" in
    --builder) builder="${2:?--builder 需要主机名}"; shift 2 ;;
    --build|--status|--follow|--prepare|--prepare-nix-only) mode="$1"; shift ;;
    --activate) mode="--activate"; prebuilt="${2:?--activate 需要 store 路径}"; shift 2 ;;
    --force) force=1; shift ;;
    -h|--help) echo "$usage"; exit 0 ;;
    *) echo "未知参数: $1（$usage）" >&2; exit 1 ;;
  esac
done
builder="${builder:-$host}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 小内存保护：shape.ram_gb < 0.85 的微型实例不在本机构建，防止 OOM 杀掉在跑的 sing-box
# （标称 1 GB VPS 实测 MemTotal 常为 0.93-0.96 GB，不会被误拦）。
case "$mode" in
  switch|--build)
    if [ "${ALLOW_SMALL_BUILD:-0}" != 1 ]; then
      ram=$(python3 "$REPO_ROOT/scripts/fleet_yaml.py" --get "$builder" shape.ram_gb 2>/dev/null || true)
      if [ -n "$ram" ] && awk -v r="$ram" 'BEGIN { exit !(r + 0 > 0 && r + 0 < 0.85) }'; then
        arch=$(python3 "$REPO_ROOT/scripts/fleet_yaml.py" --get "$builder" shape.arch 2>/dev/null || true)
        suggested=""
        if [ -n "$arch" ]; then
          suggested=$(python3 "$REPO_ROOT/scripts/fleet_yaml.py" --auto-builder "$arch" 2>/dev/null || true)
        fi
        hint="${suggested:+--builder ${suggested}}"
        hint="${hint:---builder <同架构大内存节点>}"
        echo "构建机 ${builder} 只有 ${ram} GB 内存，不在它上面构建：请用 ${hint}（首次初始化尚未上线服务时可用 ALLOW_SMALL_BUILD=1）" >&2
        exit 1
      fi
    fi ;;
esac

remote_dir="baxian"
if [ "$builder" = "$host" ]; then suffix=""; else suffix="-${host}"; fi
unit="baxian-build${suffix}"
state="${remote_dir}-build${suffix}"
poll_secs="${DEPLOY_POLL_SECS:-60}"
heartbeat_secs="${DEPLOY_HEARTBEAT_SECS:-300}"
max_wait_secs=$((6 * 3600))
min_mem_swap_mb=2800
low_mem_mb=2048
nixenv=". /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15)
rsh() { ssh -n "${ssh_opts[@]}" "$builder" "$@"; }
tsh() { ssh -n "${ssh_opts[@]}" "$host" "$@"; }

remote_status() { rsh "cat ~/${state}.out 2>/dev/null; systemctl is-active ${unit} 2>/dev/null || true"; }

validate_store_path() {
  local p="$1"
  if [[ ! "$p" =~ ^/nix/store/[A-Za-z0-9._+-]+$ ]] || [[ "$p" == *".."* ]]; then
    log "错误：非法的 Nix store 路径「${p}」，拒绝执行远端命令"
    exit 1
  fi
}

validate_store_paths() {
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    validate_store_path "$line"
  done <<<"$1"
}

prepare_host() {
  local h="$1" what="${2:-full}"
  ssh "${ssh_opts[@]}" "$h" "WHAT=${what} MIN=${min_mem_swap_mb} LOW=${low_mem_mb} bash -s" <<'REMOTE' 2>&1 | sed "s/^/  [${h}] /" >&2
set -euo pipefail
install_pkg() {
  local pkg="$1"
  if command -v apt-get >/dev/null 2>&1; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg"
  elif command -v dnf >/dev/null 2>&1; then
    sudo dnf -y -q install "$pkg"
  elif command -v yum >/dev/null 2>&1; then
    sudo yum -y -q install "$pkg"
  else
    echo "错误：缺少基础工具 ${pkg}，且未识别包管理器（apt-get/dnf/yum），请手工安装后重试" >&2
    return 1
  fi
}

# 1 GB 级低内存 VPS 先补齐 swap 再跑 dnf/Nix，避免包管理器或构建期 OOM；
# 用 dd 写满零块（而非 fallocate），兼容 XFS（Oracle Linux/RHEL/Rocky 默认根分区）和 Btrfs。
mem=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
swap=$(awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo)
if [ "$WHAT" != nix-only ] && [ $((mem + swap)) -lt "$MIN" ]; then
  if [ -e /swapfile ]; then
    echo "内存 ${mem}M + swap ${swap}M 不到 ${MIN}M，但 /swapfile 已存在，不动它，请人工检查"
  else
    gb=$(( (MIN - mem - swap + 1023) / 1024 ))
    echo "内存 ${mem}M + swap ${swap}M 不到 ${MIN}M，新建 ${gb}G /swapfile"
    if ! {
      sudo truncate -s 0 /swapfile \
        && { ! command -v chattr >/dev/null 2>&1 || sudo chattr +C /swapfile 2>/dev/null || true; } \
        && sudo dd if=/dev/zero of=/swapfile bs=1M count=$((gb * 1024)) status=none \
        && sudo chmod 600 /swapfile \
        && { ! command -v chcon >/dev/null 2>&1 || sudo chcon -t swapfile_t /swapfile 2>/dev/null || true; } \
        && sudo mkswap /swapfile >/dev/null \
        && sudo swapon /swapfile
    }; then
      sudo rm -f /swapfile 2>/dev/null || true
      echo "错误：创建或启用 /swapfile 失败，已清理残余文件" >&2
      exit 1
    fi
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
    echo 'vm.swappiness = 10' | sudo tee /etc/sysctl.d/99-baxian-swap.conf >/dev/null
    sudo sysctl -q -p /etc/sysctl.d/99-baxian-swap.conf
  fi
fi

for tool in curl rsync; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "缺少 ${tool}，自动安装中…"
    install_pkg "$tool"
  fi
done
if [ ! -x /nix/var/nix/profiles/default/bin/nix ]; then
  echo "没装 Nix，安装中（Determinate 安装器）…"
  nix_tmp=$(mktemp -d)
  trap 'rm -rf "$nix_tmp"' EXIT
  curl -fsSL https://install.determinate.systems/nix -o "$nix_tmp/nix-install.sh"
  sh "$nix_tmp/nix-install.sh" install --no-confirm --diagnostic-endpoint "" > "$nix_tmp/nix-install.log" 2>&1 \
    || { tail -20 "$nix_tmp/nix-install.log"; exit 1; }
  echo "Nix 装好了"
fi
if command -v getenforce >/dev/null && [ "$(getenforce)" = Enforcing ]; then
  if ! command -v semanage >/dev/null 2>&1; then
    echo "SELinux Enforcing 下缺少 semanage，安装 policycoreutils-python-utils…"
    install_pkg policycoreutils-python-utils
  fi
  rule='/nix/store/[^/]+-unit-[^/]+\.(service|socket|target|timer|mount|automount|path|slice|swap)(/.*)?'
  old_rule='/nix/store/[^/]+-unit-[^/]+(/.*)?'
  local_rules=$(sudo semanage fcontext -l -C 2>/dev/null || true)
  if grep -qF -- "$old_rule " <<<"$local_rules"; then
    echo "SELinux：删除过宽的旧 fcontext 规则"
    sudo semanage fcontext -d "$old_rule"
    sudo restorecon -R /nix/store
  fi
  if ! grep -qF -- "$rule" <<<"$local_rules"; then
    echo "SELinux：给 system-manager 的 unit 目录补 fcontext（systemd_unit_file_t）"
    sudo semanage fcontext -a -t systemd_unit_file_t "$rule"
  fi
  if command -v sesearch >/dev/null \
     && ! sesearch -A -s init_t -t var_lib_t -c lnk_file -p read 2>/dev/null | grep -q read; then
    echo "SELinux 策略太旧（RHBZ#2118784），升级 selinux-policy-targeted…"
    selinux_log=$(mktemp)
    sudo dnf -y -q --disablerepo='*' --enablerepo='ol8_baseos_latest,ol8_appstream' \
      update selinux-policy-targeted > "$selinux_log" 2>&1 \
      || { tail -20 "$selinux_log"; rm -f "$selinux_log"; exit 1; }
    rm -f "$selinux_log"
    sesearch -A -s init_t -t var_lib_t -c lnk_file -p read | grep -q read \
      || { echo "升级后仍然没有这条规则，请人工检查"; exit 1; }
    echo "SELinux 策略已升级"
  fi
fi
[ "$WHAT" = nix-only ] && exit 0

conf=/etc/nix/nix.custom.conf
nix_conf_changed=0
if [ "$mem" -lt "$LOW" ] && ! sudo grep -qs '^max-jobs' "$conf"; then
  echo "内存 ${mem}M 不到 ${LOW}M，Nix 限成单任务单核（${conf}）"
  printf 'max-jobs = 1\ncores = 1\n' | sudo tee -a "$conf" >/dev/null
  nix_conf_changed=1
fi
if ! sudo grep -qs '^auto-optimise-store' "$conf"; then
  printf 'auto-optimise-store = true\nmin-free = 536870912\nmax-free = 2147483648\n' | sudo tee -a "$conf" >/dev/null
  nix_conf_changed=1
fi
if [ "$nix_conf_changed" = 1 ]; then
  sudo systemctl restart nix-daemon 2>/dev/null || true
fi
REMOTE
  [ "${PIPESTATUS[0]}" = 0 ] || { log "准备 ${h} 失败"; exit 1; }
}

wait_build() {
  local start last_progress="" last_print=0 progress elapsed now
  start=$(date +%s)
  while :; do
    local st
    if st=$(remote_status 2>/dev/null); then
      progress=$(rsh "grep -E \"^(building|copying path) '\" ~/${state}.log 2>/dev/null | tail -1" 2>/dev/null \
        | sed -E "s#'/nix/store/[a-z0-9]{32}-#'#; s#\.drv'#'#; s# from 'https://cache.nixos.org'##" || true)
      progress="${progress:-求值中（还没开始下载或编译）}"
      now=$(date +%s)
      if [ "$progress" != "$last_progress" ] || [ $((now - last_print)) -ge "$heartbeat_secs" ]; then
        elapsed=$((now - start))
        local load
        load=$(rsh "printf 'load %s, 可用内存 %sM' \"\$(cut -d' ' -f1 /proc/loadavg)\" \"\$(awk '/MemAvailable/{print int(\$2/1024)}' /proc/meminfo)\"" 2>/dev/null || true)
        log "[$((elapsed / 60))m$((elapsed % 60))s] ${progress}${load:+  (${load})}"
        last_progress="$progress"; last_print=$now
      fi
      if grep -q '^EXIT=' <<<"$st"; then
        local code; code=$(grep '^EXIT=' <<<"$st" | tail -1 | cut -d= -f2)
        if [ "$code" = 0 ]; then
          head -1 <<<"$st"
          return 0
        fi
        log "构建失败（EXIT=${code}），日志末尾："
        rsh "tail -30 ~/${state}.log" >&2 || true
        return 1
      fi
    else
      log "连不上 ${builder}，${poll_secs}s 后重试（构建在服务器上继续跑）"
    fi
    if [ $(( $(date +%s) - start )) -gt "$max_wait_secs" ]; then
      log "等了 $((max_wait_secs / 3600)) 小时还没结束；之后可以用 --status 重新接上"
      return 2
    fi
    sleep "$poll_secs"
  done
}

preflight_local() {
  cd "$REPO_ROOT"
  # 1. fleet.json 必须与 fleet.yaml 同步
  python3 scripts/fleet_yaml.py --check-json || exit 1

  # 2. 必备文件存在且已加密
  [ -f "hosts-sm/${host}.nix" ] || { log "没有 hosts-sm/${host}.nix（先运行 ./scripts/add-host.sh ${host} ...）"; exit 1; }
  [ -f secrets/secrets.sops.yaml ] || { log "缺少 secrets/secrets.sops.yaml（先运行 ./scripts/init.sh）"; exit 1; }
  grep -q 'ENC\[' secrets/secrets.sops.yaml || { log "secrets/secrets.sops.yaml 未加密，拒绝部署"; exit 1; }
  [ -f "secrets/hosts/${host}.sops.yaml" ] || { log "缺少 secrets/hosts/${host}.sops.yaml（先运行 ./scripts/add-host.sh ${host} ...）"; exit 1; }

  for f in secrets/hosts/*.sops.yaml; do
    [ -e "$f" ] || continue
    grep -q 'ENC\[' "$f" || { log "${f} 未加密，拒绝部署"; exit 1; }
    n=$(grep -c 'recipient: age1' "$f" || true)
    [ "$n" = 2 ] || { log "${f} 有 ${n} 个收件人（应该只有 admin 和这台）；检查 .sops.yaml 里这台的规则再 sops rotate"; exit 1; }
  done

  # 3. 同步依赖 git ls-files --cached：关键文件未 git add 会导致远端 Nix 报错找不到文件
  local req
  for req in fleet.yaml fleet.json .sops.yaml "hosts-sm/${host}.nix" secrets/secrets.sops.yaml "secrets/hosts/${host}.sops.yaml"; do
    git ls-files --error-unmatch "$req" >/dev/null 2>&1 \
      || { log "${req} 还没有被 git 跟踪（deploy.sh 只同步已 git add 的文件）：请先 git add 并提交"; exit 1; }
  done
}

start_build() {
  preflight_local

  if rsh "systemctl is-active --quiet ${unit}"; then
    log "${builder} 上已有构建在跑，直接接上等待"
    return 0
  fi

  prepare_host "$builder"

  log "同步 git 跟踪的文件到 ${builder}:${remote_dir}/"
  local staging="${remote_dir}.staging.$$"
  rsh "rm -rf ~/${staging} && mkdir -p ~/${staging}"
  if ! git ls-files -z --cached | rsync -a --from0 --files-from=- --link-dest="../${remote_dir}" ./ "${builder}:${staging}/"; then
    rsh "rm -rf ~/${staging}" || true
    log "同步文件到 ${builder} 失败"
    exit 1
  fi
  rsh "rm -rf ~/${remote_dir}.old && { [ ! -e ~/${remote_dir} ] && [ ! -L ~/${remote_dir} ] || mv ~/${remote_dir} ~/${remote_dir}.old; } && mv ~/${staging} ~/${remote_dir} && rm -rf ~/${remote_dir}.old"

  log "在 ${builder} 上启动构建 ${host}（systemd unit ${unit}）"
  rsh "rm -f ~/${state}.out ~/${state}.log
    sudo systemd-run --unit=${unit} --collect --quiet \
      --property=OOMScoreAdjust=500 \
      --uid=\$(id -u) --gid=\$(id -g) --setenv=HOME=\$HOME \
      --working-directory=\$HOME/${remote_dir} \
      /bin/bash -c '${nixenv}
        nix build --no-link --print-out-paths .#systemConfigs.${host} \
          > \$HOME/${state}.out 2> \$HOME/${state}.log
        echo EXIT=\$? >> \$HOME/${state}.out'"
}

copy_closure() {
  local out="$1" paths missing n attempt
  validate_store_path "$out"
  prepare_host "$host" nix-only
  paths=$(rsh "${nixenv}; nix-store -qR '${out}'")
  validate_store_paths "$paths"
  [ -n "$paths" ] || { log "${builder} 返回空的闭包列表"; return 1; }
  for attempt in 1 2 3 4 5 6; do
    if ! missing=$(printf '%s\n' "$paths" | tr '\n' '\0' | ssh "${ssh_opts[@]}" "$host" \
          "${nixenv}; xargs -0 -r nix-store --check-validity --print-invalid 2>/dev/null || true"); then
      log "连不上 ${host}，30s 后重试"; sleep 30; continue
    fi
    validate_store_paths "$missing"
    n=$(grep -c . <<<"$missing" || true)
    if [ "$n" = 0 ]; then log "${host} 上闭包已完整"; return 0; fi
    log "拷贝 ${n} 个路径：${builder} → 本机 → ${host}（第 ${attempt} 轮）"
    if printf '%s\n' "$missing" | tr '\n' '\0' | ssh "${ssh_opts[@]}" "$builder" "${nixenv}; xargs -0 -r nix-store --export" \
         | ssh "${ssh_opts[@]}" "$host" "${nixenv}; sudo \$(command -v nix-store) --import >/dev/null"; then
      continue
    fi
    log "拷贝中断，30s 后续传"; sleep 30
  done
  log "拷了 6 轮还没完成；网络稳定后重跑同一条命令即可续传"
  return 1
}

register_profile() {
  local out="$1"
  validate_store_path "$out"
  tsh "${nixenv}; gc=/nix/var/nix/gcroots/system-manager-current
       if [ -L \"\$gc\" ] && [ ! -e \"\$gc\" ]; then sudo rm -f \"\$gc\"; fi
       old=\$(sed -n 's/^out=//p' /var/lib/baxian/deployed 2>/dev/null)
       if [ ! -e \"\$gc\" ] && [ -n \"\$old\" ] && [ \"\$old\" != '${out}' ] && [ -x \"\$old/bin/register-profile\" ]; then
         sudo env PATH=\"\$PATH\" \"\$old/bin/register-profile\" >/dev/null || exit 1
       fi
       sudo env PATH=\"\$PATH\" '${out}/bin/register-profile' >/dev/null \
         && [ \"\$(readlink -f \"\$gc\")\" = '${out}' ]"
}

# 远端 shell 用：三个核心服务逐一检查都 active 才返回 0
# shellcheck disable=SC2016
all_active='allup() { for u in sing-box baxian-firewall baxian-sysctl; do systemctl is-active --quiet "$u" || return 1; done; };'

activate() {
  local out="$1"
  validate_store_path "$out"
  tsh "if command -v getenforce >/dev/null && [ \"\$(getenforce)\" = Enforcing ]; then
         ${nixenv}; nix-store -qR '${out}' | sudo xargs restorecon -R
       fi"
  if ! register_profile "$out"; then
    log "登记 GC root 失败（${out}），没有激活；不影响在跑的服务"
    exit 1
  fi
  if [ "$force" != 1 ] && tsh "${all_active} grep -qx 'out=${out}' /var/lib/baxian/deployed 2>/dev/null \
       && { [ ! -e /var/lib/baxian/activated ] || grep -qx 'out=${out}' /var/lib/baxian/activated; } && allup"; then
    tsh "sudo systemctl daemon-reload"
    log "${host} 已经是这个版本，服务正常，跳过激活（--force 可强制）"
    return 0
  fi

  tsh "sudo mkdir -p /var/lib/baxian && printf 'pending=%s\n' '${out}' | sudo tee /var/lib/baxian/activated >/dev/null" \
    || log "⚠️  没能把 /var/lib/baxian/activated 标成 pending，继续"
  log "激活 ${out}（${host}）"
  if ! tsh "sudo systemd-run --unit=baxian-activate --collect --wait --quiet \
         /bin/bash -c '${out}/bin/activate > /root/baxian-activate.log 2>&1' \
       || { sudo tail -30 /root/baxian-activate.log; exit 1; }"; then
    exit 1
  fi

  tsh "sudo ln -sfn '${out}' /nix/var/nix/gcroots/baxian-activated \
       && printf 'out=%s\n' '${out}' | sudo tee /var/lib/baxian/activated >/dev/null" \
    || log "⚠️  没能记下 activated / 建 GC root baxian-activated，继续；下次部署会重新激活这台"

  local rc=0
  tsh "r=\$(systemctl cat sing-box | sed -n 's/^ExecStartPre=+//p' | grep baxian-render-config | head -1)
       [ -x \"\$r\" ] || { echo '找不到 baxian-render-config'; exit 2; }
       sudo \"\$r\" --check" >&2 || rc=$?
  if [ "$rc" = 3 ]; then
    log "sing-box 配置有变化，重启 sing-box"
    tsh "sudo systemctl restart sing-box"
  elif [ "$rc" != 0 ]; then
    log "配置检查失败（rc=${rc}），没有重启 sing-box。当前状态："
    tsh "for s in sing-box baxian-firewall baxian-sysctl; do printf '  %-16s %s\n' \$s \"\$(systemctl is-active \$s)\"; done" || true
    if tsh "systemctl is-active --quiet sing-box"; then
      log "sing-box 还在跑旧配置，但下次重启会起不来。先修好再重新部署"
    else
      log "sing-box 已经不在运行（激活时 unit 变了、重启后起不来）：节点现在是断的，先修好再重新部署"
    fi
    exit 1
  fi

  local healthy=1
  tsh "${all_active} for i in \$(seq 1 10); do allup && break; sleep 2; done
       p1=\$(systemctl show -p MainPID --value sing-box); sleep 6
       p2=\$(systemctl show -p MainPID --value sing-box)
       [ \"\$p1\" != 0 ] && [ \"\$p1\" = \"\$p2\" ] && allup" || healthy=0
  log "服务状态："
  tsh "for s in sing-box baxian-firewall baxian-sysctl; do printf '  %-16s %s\n' \$s \"\$(systemctl is-active \$s)\"; done
       sudo journalctl -u sing-box -n 8 --no-pager -o cat | grep -v 'REALITY: processed invalid connection' || true"
  if [ "$healthy" != 1 ]; then
    log "sing-box / baxian-firewall / baxian-sysctl 没有全部正常运行（或 sing-box 在重启循环里）"
    tsh "sudo grep ERROR /root/baxian-activate.log | tail -5" >&2 || true
    exit 1
  fi

  local commit dirty
  commit=$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
  dirty=$(git -C "$REPO_ROOT" status --porcelain --untracked-files=no 2>/dev/null | grep -q . && echo 1 || echo 0)
  tsh "sudo mkdir -p /var/lib/baxian && printf 'out=%s\ncommit=%s\ndirty=%s\ntime=%s\n' '${out}' '${commit}' '${dirty}' \"\$(date -u +%FT%TZ)\" | sudo tee /var/lib/baxian/deployed >/dev/null"
  log "sing-box 正常运行（${commit}$([ "$dirty" = 1 ] && echo '，工作区有未提交改动')）。下一步：./scripts/smoke-test.sh ${host}"
}

follow_log() {
  while :; do
    ssh "${ssh_opts[@]}" "$builder" \
      "tail -n 20 -F ~/${state}.log & t=\$!
       while systemctl is-active --quiet ${unit}; do sleep 5; done
       sleep 2; kill \$t 2>/dev/null; echo; tail -1 ~/${state}.out" && break
    log "连接断了，10s 后重连"
    sleep 10
  done
}

case "$mode" in
  --prepare)
    prepare_host "$builder"
    ;;
  --prepare-nix-only)
    prepare_host "$host" nix-only
    ;;
  --follow)
    follow_log
    ;;
  --status)
    wait_build
    ;;
  --build)
    start_build
    out=$(wait_build)
    [ "$builder" = "$host" ] || copy_closure "$out"
    echo "$out"
    ;;
  --activate)
    validate_store_path "$prebuilt"
    [ "$builder" = "$host" ] || copy_closure "$prebuilt"
    activate "$prebuilt"
    ;;
  switch)
    start_build
    out=$(wait_build)
    [ "$builder" = "$host" ] || copy_closure "$out"
    activate "$out"
    ;;
esac
