#!/usr/bin/env bash
#
# 一次部署多台：在内存最大的求值机（planner）上统一求值，按架构在构建机上一次构建，
# 再金丝雀验证 + 并行拷贝、激活、冒烟测试。兼容 macOS 自带的 /bin/bash 3.2。
#
#   ./scripts/deploy-fleet.sh --all              fleet.yaml 里 status: live 的机器
#   ./scripts/deploy-fleet.sh node1 node2        指定几台
#   ./scripts/deploy-fleet.sh --all --no-smoke   不跑冒烟测试
#   ./scripts/deploy-fleet.sh --all --force      已是最新的机器也重新激活
#   ./scripts/deploy-fleet.sh --all --build-only 只构建、核对结果，不激活
#
# 环境变量可覆盖自动选择：
#   PLANNER=<host>       Nix 求值机（默认 fleet.yaml site.planner，留空则按内存自动选最大节点）
#   BUILDER_X86=<host>   x86_64 构建机（默认 site.builder_x86，留空则自动选内存最大的 x86_64 节点）
#   BUILDER_ARM=<host>   aarch64 构建机（默认 site.builder_arm，留空则自动选内存最大的 aarch64 节点）
#   CANARY=<host>        指定金丝雀节点（部署超过 1 台时先部署并冒烟验证这台）
#   MAX_MEM_STALL=50     构建机 PSI full avg60 连续 3 次达此值则停掉构建（防 OOM 卡死）
#   MIN_AVAIL_MB=100     无 PSI 时 MemAvailable 低于此值连续 3 次则停掉构建

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

smoke=1 force="" build_only=0 hosts=()
while [ $# -gt 0 ]; do
  case "$1" in
    --all) python3 scripts/fleet_yaml.py --check-json || exit 1
           while IFS= read -r h; do [ -n "$h" ] && hosts+=("$h"); done < <(python3 scripts/fleet_yaml.py --names live) ;;
    --no-smoke) smoke=0 ;;
    --force) force=--force ;;
    --build-only) build_only=1 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    -*) echo "未知参数: $1" >&2; exit 1 ;;
    *) hosts+=("$1") ;;
  esac
  shift
done
[ ${#hosts[@]} -gt 0 ] || { echo "用法: deploy-fleet.sh --all | <host>... [--no-smoke] [--force] [--build-only]" >&2; exit 1; }

# 始终校验 fleet.json 同步
python3 scripts/fleet_yaml.py --check-json || exit 1

logdir="build/deploy-logs"; mkdir -p "$logdir"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=15)
nixenv=". /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh"
start=$(date +%s)

# ── 自动/显式确定 planner 与各架构 builder ────────────────
planner="${PLANNER:-$(python3 scripts/fleet_yaml.py --auto-planner 2>/dev/null || true)}"
[ -n "$planner" ] || planner="${hosts[0]}"
builder_x86="${BUILDER_X86:-$(python3 scripts/fleet_yaml.py --auto-builder x86_64 2>/dev/null || true)}"
builder_arm="${BUILDER_ARM:-$(python3 scripts/fleet_yaml.py --auto-builder aarch64 2>/dev/null || true)}"

# ── 按架构分组（不用 declare -A，兼容 macOS bash 3.2）────────
state_dir=$(mktemp -d)
pairs_file=$(mktemp)
plan_file=$(mktemp)
have_dir=$(mktemp -d)
trap 'rm -rf "$state_dir" "$pairs_file" "$pairs_file".* "$plan_file" "$have_dir"' EXIT

set_builder() { printf '%s\n' "$2" > "$state_dir/builder.$1"; }
get_builder() { cat "$state_dir/builder.$1"; }
set_pid() { printf '%s\n' "$2" > "$state_dir/pid.$1"; }
get_pid() { cat "$state_dir/pid.$1"; }

x86=() arm=()
for h in "${hosts[@]}"; do
  sys=$(jq -r --arg h "$h" '.hosts[$h].system // empty' fleet.json)
  case "$sys" in
    x86_64-linux)
      [ -n "$builder_x86" ] || builder_x86="$h"
      set_builder "$h" "$builder_x86"
      x86+=("$h") ;;
    aarch64-linux)
      [ -n "$builder_arm" ] || builder_arm="$h"
      set_builder "$h" "$builder_arm"
      arm+=("$h") ;;
    *) log "fleet.yaml / fleet.json 里找不到 ${h}（或没有 system）"; exit 1 ;;
  esac
done

# ── 每台构建机：构建一次（所有目标）──────────────────────────
min_avail_mb="${MIN_AVAIL_MB:-100}"
max_mem_stall="${MAX_MEM_STALL:-50}"
validate_drv_path() {
  local p="$1"
  if [[ ! "$p" =~ ^/nix/store/[A-Za-z0-9._+-]+\.drv$ ]] || [[ "$p" == *".."* ]]; then
    log "错误：planner 返回了非法的 .drv 路径「${p}」，拒绝转发到构建机"
    return 1
  fi
}
validate_store_path() {
  local p="$1"
  if [[ ! "$p" =~ ^/nix/store/[A-Za-z0-9._+-]+$ ]] || [[ "$p" == *".."* ]]; then
    log "错误：非法的 Nix store 路径「${p}」，拒绝继续"
    return 1
  fi
}
build_on() {  # $1 构建机，其余为目标机 → 输出 "host storepath" 行
  local b="$1"; shift
  local h job workdir
  "$REPO/scripts/deploy.sh" "$b" --prepare >/dev/null 2>&1 || true
  if [ "$b" = "$planner" ]; then
    local attrs=""
    for h in "$@"; do attrs+=" .#systemConfigs.${h}"; done
    job="nix build --no-link --json${attrs} > \$HOME/baxian-build-fleet.json"
    workdir="\$HOME/baxian"
  else
    # 求值放在 planner 上：只拿 .drv 路径并把 .drv 闭包转给构建机，构建机只 realise、不求值
    local drvs line drv_list="" drv_count=0
    drvs=$(ssh -n "${ssh_opts[@]}" "$planner" "cd ~/baxian && ${nixenv} && for h in $*; do nix eval --raw .#systemConfigs.\$h.drvPath; echo; done") \
      || { log "在 ${planner} 上求值 .drv 失败"; return 1; }
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      validate_drv_path "$line" || return 1
      drv_list="${drv_list:+${drv_list} }${line}"
      drv_count=$((drv_count + 1))
    done <<<"$drvs"
    [ "$drv_count" = "$#" ] || { log "在 ${planner} 上没拿到 $# 个合法 .drv（实际 ${drv_count} 个）"; return 1; }
    drvs="$drv_list"
    log "在 ${planner} 上求值完 $# 台，把 .drv 闭包转给 ${b}"
    ssh -n "${ssh_opts[@]}" "$planner" "${nixenv} && c=\$(nix-store -qR ${drvs}) && [ -n \"\$c\" ] && nix-store --export \$c" \
      | ssh "${ssh_opts[@]}" "$b" "${nixenv} && sudo env PATH=\"\$PATH\" nix-store --import > /dev/null" \
      || { log "把 .drv 闭包转给 ${b} 失败"; return 1; }
    job="nix-store --realise ${drvs} > /dev/null && for d in ${drvs}; do nix-store -q --outputs \$d | head -1; done > \$HOME/baxian-build-fleet.out"
    workdir="\$HOME"
  fi
  ssh -n "${ssh_opts[@]}" "$b" "rm -f ~/baxian-build-fleet.out ~/baxian-build-fleet.json ~/baxian-build-fleet.log ~/baxian-build-fleet.rc
    sudo systemctl reset-failed baxian-build-fleet 2>/dev/null || true
    sudo systemd-run --unit=baxian-build-fleet --collect --quiet \
      --property=OOMScoreAdjust=500 \
      --uid=\$(id -u) --gid=\$(id -g) --setenv=HOME=\$HOME --working-directory=${workdir} \
      /bin/bash -c '${nixenv}
        set -o pipefail; { ${job}; } 2> \$HOME/baxian-build-fleet.log
        echo \$? > \$HOME/baxian-build-fleet.rc'"
  local rc="" st t0 low=0 n=0 sshfail=0 stall avail
  t0=$(date +%s)
  for _ in $(seq 1 720); do
    st=$(ssh -n "${ssh_opts[@]}" "$b" 'if [ -s ~/baxian-build-fleet.rc ]; then cat ~/baxian-build-fleet.rc; else
        p=$(awk "/^full/{sub(\"avg60=\",\"\",\$3); print int(\$3)}" /proc/pressure/memory 2>/dev/null); echo "run ${p:--} $(awk "/^MemAvailable:/{print int(\$2/1024)}" /proc/meminfo)"; fi' 2>/dev/null || echo "ssh-fail")
    case "$st" in
      run\ *) sshfail=0; n=$((n + 1)); read -r _ stall avail <<<"$st"
              [ $((n % 4)) = 0 ] && log "${b} 构建中 $(( ($(date +%s) - t0) / 60 ))m（内存压力 ${stall}%，可用内存 ${avail} MB）"
              if { [ "$stall" != - ] && [ "$stall" -ge "$max_mem_stall" ]; } || { [ "$stall" = - ] && [ "$avail" -lt "$min_avail_mb" ]; }; then
                low=$((low + 1))
              else low=0; fi
              if [ "$low" -ge 3 ]; then
                log "${b} 内存吃紧连续 3 次（压力 ${stall}%，可用 ${avail} MB），停掉构建（避免卡死影响代理）"
                ssh -n "${ssh_opts[@]}" "$b" 'sudo systemctl stop baxian-build-fleet' >&2 || true
                return 1
              fi ;;
      ssh-fail) sshfail=$((sshfail + 1))
                if [ "$sshfail" -ge 6 ]; then
                  log "⚠️  连续 ${sshfail} 次连不上 ${b}（约 $((sshfail / 2)) 分钟）：它可能被构建拖到卡死，请去控制台检查"
                else log "连不上 ${b}，30s 后重试（构建在构建机上继续跑）"; fi ;;
      "") ;;
      *) rc="$st"; break ;;
    esac
    sleep 30
  done
  if [ "$rc" != 0 ]; then
    log "${b} 上构建失败（rc=${rc:-超时}），日志末尾："
    ssh -n "${ssh_opts[@]}" "$b" 'tail -20 ~/baxian-build-fleet.log' >&2 || true
    ssh -n "${ssh_opts[@]}" "$b" 'sudo systemctl stop baxian-build-fleet 2>/dev/null' >&2 || true
    return 1
  fi
  local outs out_line outs_clean="" out_count=0
  if [ "$b" = "$planner" ]; then
    outs=$(ssh -n "${ssh_opts[@]}" "$b" 'cat ~/baxian-build-fleet.json' | jq -r '.[].outputs.out')
  else
    outs=$(ssh -n "${ssh_opts[@]}" "$b" 'cat ~/baxian-build-fleet.out')
  fi
  while IFS= read -r out_line; do
    [ -n "$out_line" ] || continue
    validate_store_path "$out_line" || return 1
    outs_clean="${outs_clean:+${outs_clean}$'\n'}${out_line}"
    out_count=$((out_count + 1))
  done <<<"$outs"
  [ "$out_count" = "$#" ] || { log "${b} 返回的 store 路径数量（${out_count}）与目标数（$#）不一致"; return 1; }
  paste -d' ' <(printf '%s\n' "$@") <(printf '%s\n' "$outs_clean")
}

# ── 计划：先做本地安全前置校验并准备 planner（防 1 GB 机无 swap 求值 OOM），再统一求值 ────
preflight_fleet() {
  [ -f secrets/secrets.sops.yaml ] || { log "缺少 secrets/secrets.sops.yaml（先运行 ./scripts/init.sh）"; exit 1; }
  grep -q 'ENC\[' secrets/secrets.sops.yaml || { log "secrets/secrets.sops.yaml 未加密，拒绝部署"; exit 1; }
  local req h n
  for req in fleet.yaml fleet.json .sops.yaml secrets/secrets.sops.yaml; do
    git ls-files --error-unmatch "$req" >/dev/null 2>&1 \
      || { log "${req} 还没有被 git 跟踪（deploy-fleet.sh 只同步已 git add 的文件）：请先 git add 并提交"; exit 1; }
  done
  for h in "${hosts[@]}"; do
    [ -f "hosts-sm/${h}.nix" ] || { log "没有 hosts-sm/${h}.nix（先运行 ./scripts/add-host.sh ${h} ...）"; exit 1; }
    [ -f "secrets/hosts/${h}.sops.yaml" ] || { log "缺少 secrets/hosts/${h}.sops.yaml（先运行 ./scripts/add-host.sh ${h} ...）"; exit 1; }
    grep -q 'ENC\[' "secrets/hosts/${h}.sops.yaml" || { log "secrets/hosts/${h}.sops.yaml 未加密，拒绝部署"; exit 1; }
    n=$(grep -c 'recipient: age1' "secrets/hosts/${h}.sops.yaml" || true)
    [ "$n" = 2 ] || { log "secrets/hosts/${h}.sops.yaml 有 ${n} 个收件人（应该只有 admin 和这台）"; exit 1; }
    for req in "hosts-sm/${h}.nix" "secrets/hosts/${h}.sops.yaml"; do
      git ls-files --error-unmatch "$req" >/dev/null 2>&1 \
        || { log "${req} 还没有被 git 跟踪：请先 git add 并提交"; exit 1; }
    done
  done
}
preflight_fleet
"$REPO/scripts/deploy.sh" "$planner" --prepare

staging_dir="baxian.staging.$$"
ssh -n "${ssh_opts[@]}" "$planner" "rm -rf ~/${staging_dir} && mkdir -p ~/${staging_dir}"
if ! git ls-files -z --cached | rsync -a --from0 --files-from=- --link-dest="../baxian" ./ "${planner}:${staging_dir}/"; then
  ssh -n "${ssh_opts[@]}" "$planner" "rm -rf ~/${staging_dir}" || true
  log "同步文件到 ${planner} 失败"
  exit 1
fi
ssh -n "${ssh_opts[@]}" "$planner" "rm -rf ~/baxian.old && { [ ! -e ~/baxian ] && [ ! -L ~/baxian ] || mv ~/baxian ~/baxian.old; } && mv ~/${staging_dir} ~/baxian && rm -rf ~/baxian.old"
want=$(ssh -n "${ssh_opts[@]}" "$planner" "cd ~/baxian && ${nixenv} && nix eval --json \
  --apply 's: builtins.mapAttrs (n: v: v.outPath) s' .#systemConfigs")
todo_x86=() todo_arm=()
for h in "${hosts[@]}"; do
  ssh -n "${ssh_opts[@]}" "$h" "printf 'have=%s\\n' \"\$(sed -n 's/^out=//p' /var/lib/baxian/deployed 2>/dev/null)\"; \
    printf 'rooted=%s\\n' \"\$(readlink -f /nix/var/nix/gcroots/system-manager-current 2>/dev/null)\"; \
    if [ -e /var/lib/baxian/activated ]; then printf 'activated=%s\\n' \"\$(sed -n 's/^out=//p' /var/lib/baxian/activated)\"; else echo activated=none; fi" \
    > "$have_dir/$h" 2>/dev/null &
done
wait
for h in "${hosts[@]}"; do
  target=$(jq -r --arg h "$h" '.[$h]' <<<"$want")
  have=$(sed -n 's/^have=//p' "$have_dir/$h" 2>/dev/null || true)
  rooted=$(sed -n 's/^rooted=//p' "$have_dir/$h" 2>/dev/null || true)
  activated=$(sed -n 's/^activated=//p' "$have_dir/$h" 2>/dev/null || true)
  if [ -z "$force" ] && [ "$have" = "$target" ] && [ "$rooted" = "$target" ] \
       && { [ "$activated" = none ] || [ "$activated" = "$target" ]; }; then
    echo "$h $target current" >> "$plan_file"
  else
    echo "$h $target todo" >> "$plan_file"
    if [ "$(get_builder "$h")" = "$builder_x86" ] && [ -n "$builder_x86" ]; then
      todo_x86+=("$h")
    else
      todo_arm+=("$h")
    fi
  fi
done
n_cur=$(grep -c ' current$' "$plan_file" || true)
log "计划（$(( $(date +%s) - start ))s，planner=${planner}）：${n_cur} 台已是目标版本，要部署 $(( ${#todo_x86[@]} + ${#todo_arm[@]} )) 台：${todo_x86[*]+"${todo_x86[*]}"} ${todo_arm[*]+"${todo_arm[*]}"}"

pids=()
stop_builds() {
  log "$2，停掉构建（本机后台进程和构建机上的 unit）"
  local p b
  for p in "${pids[@]+"${pids[@]}"}"; do pkill -P "$p" 2>/dev/null || true; kill "$p" 2>/dev/null || true; done
  for b in $([ ${#todo_x86[@]} -gt 0 ] && echo "$builder_x86") $([ ${#todo_arm[@]} -gt 0 ] && echo "$builder_arm"); do
    ssh -n "${ssh_opts[@]}" "$b" 'sudo systemctl stop baxian-build-fleet 2>/dev/null' >&2 || true
  done
  exit "$1"
}
trap 'stop_builds 130 被打断' INT TERM
if [ ${#todo_x86[@]} -gt 0 ]; then build_on "$builder_x86" "${todo_x86[@]}" > "$pairs_file.x86" & pids+=($!); fi
if [ ${#todo_arm[@]} -gt 0 ]; then build_on "$builder_arm" "${todo_arm[@]}" > "$pairs_file.arm" & pids+=($!); fi
for p in "${pids[@]+"${pids[@]}"}"; do wait "$p" || stop_builds 1 "构建失败"; done
trap - INT TERM
cat "$pairs_file".x86 "$pairs_file".arm 2>/dev/null > "$pairs_file" || true

while read -r h out; do
  [ -n "$h" ] || continue
  [ "$out" = "$(awk -v h="$h" '$1==h{print $2}' "$plan_file")" ] \
    || { log "${h} 构建结果 ${out} 和计划 $(awk -v h="$h" '$1==h{print $2}' "$plan_file") 不一致，停止"; exit 1; }
done < "$pairs_file"
[ -s "$pairs_file" ] && log "构建完成（$(( $(date +%s) - start ))s），结果和计划一致"
if [ "$build_only" = 1 ]; then
  log "--build-only：只构建，不激活"
  sed 's/^/  /' "$pairs_file"
  exit 0
fi
[ -s "$pairs_file" ] && log "开始拷贝 + 激活"

# 挑一台别的「已部署（status: live 或已是最新 current）」节点做 Hysteria2 冒烟测试中转；
# 避免同时部署多台全新 pending 节点时金丝雀误选尚未装 sing-box 的另一台机器导致失败。
live_hosts=()
while IFS= read -r lh; do [ -n "$lh" ] && live_hosts+=("$lh"); done < <(python3 scripts/fleet_yaml.py --names live 2>/dev/null || true)

pick_hy2_via() {
  local target="$1" other
  for other in "${live_hosts[@]+"${live_hosts[@]}"}"; do
    if [ "$other" != "$target" ]; then
      echo "$other"
      return 0
    fi
  done
  while read -r other _ st; do
    if [ "$other" != "$target" ] && [ "$st" = "current" ]; then
      echo "$other"
      return 0
    fi
  done < "$plan_file"
}

deploy_one() {  # $1 host $2 out $3 index
  local h="$1" out="$2" i="$3" b via
  b=$(get_builder "$1")
  {
    "$REPO/scripts/deploy.sh" "$h" --activate "$out" --builder "$b" ${force:+"$force"} || return 1
    if [ "$smoke" = 1 ]; then
      via=$(pick_hy2_via "$h" || true)
      if [ -n "$via" ]; then
        SMOKE_PORT=$((17900 + i)) "$REPO/scripts/smoke-test.sh" "$h" --hy2-via "$via" || return 2
      else
        SMOKE_PORT=$((17900 + i)) "$REPO/scripts/smoke-test.sh" "$h" || return 2
      fi
    fi
  } > "$logdir/$h.log" 2>&1
}

# ── 金丝雀 + 并行激活 ───────────────────────────────────────
# (test-deploy-fleet-canary.py 从下面这一行标记开始截取回归测试)
# BAXIAN_CANARY_START
i=0
canary=""
if [ "$(grep -c . "$pairs_file")" -gt 1 ]; then
  if [ -n "${CANARY:-}" ] && awk -v h="$CANARY" '$1==h{f=1} END{exit !f}' "$pairs_file"; then
    canary="$CANARY"
  else
    [ -z "${CANARY:-}" ] || log "⚠️  CANARY=${CANARY} 不在这次要部署的机器里（已是最新或拼错了），改用默认的金丝雀"
    canary=$(awk -v a="$builder_x86" -v b="$builder_arm" '$1!=a && $1!=b {print $1; exit}' "$pairs_file")
    [ -n "$canary" ] || canary=$(awk 'NR==1{print $1}' "$pairs_file")
  fi
  log "先部署金丝雀 ${canary}，通过后再部署其余 $(( $(grep -c . "$pairs_file") - 1 )) 台"
  crc=0
  deploy_one "$canary" "$(awk -v h="$canary" '$1==h{print $2}' "$pairs_file")" "$i" || crc=$?
  i=$((i + 1))
  if [ "$crc" != 0 ]; then
    printf '  ❌ %-10s 金丝雀%s（详见 %s）\n' "$canary" "$([ $crc = 2 ] && echo 冒烟测试失败 || echo 部署失败)" "$logdir/$canary.log"
    grep -E "❌|失败|ERROR|回滚" "$logdir/$canary.log" | tail -3 | sed 's/^/       /' || true
    log "金丝雀失败，其余机器都没有部署：$(awk -v h="$canary" '$1!=h{printf "%s ", $1}' "$pairs_file")"
    exit 1
  fi
  ( exit 0 ) & set_pid "$canary" "$!"
fi
while read -r h out; do
  [ -n "$h" ] || continue
  [ "$h" = "$canary" ] && continue
  deploy_one "$h" "$out" "$i" & set_pid "$h" "$!"
  i=$((i + 1))
done < "$pairs_file"

while read -r h out st; do
  [ "$st" = current ] || continue
  if [ "$smoke" = 1 ]; then
    via=$(pick_hy2_via "$h" || true)
    ( echo "[$(date +%H:%M:%S)] ${h} 已是目标版本，未部署"
      if [ -n "$via" ]; then
        SMOKE_PORT=$((17900 + i)) "$REPO/scripts/smoke-test.sh" "$h" --hy2-via "$via" || exit 2
      else
        SMOKE_PORT=$((17900 + i)) "$REPO/scripts/smoke-test.sh" "$h" || exit 2
      fi
    ) > "$logdir/$h.log" 2>&1 & set_pid "$h" "$!"
  else
    echo "[$(date +%H:%M:%S)] ${h} 已是目标版本，未部署" > "$logdir/$h.log"; ( exit 0 ) & set_pid "$h" "$!"
  fi
  i=$((i + 1))
done < "$plan_file"

fail=0
report() {
  local h="$1" rc="$2" status smoke_res exp_smoke h_dom
  if [ "$rc" = 0 ]; then
    status=$(grep -E "跳过激活|正常运行|已是目标版本" "$logdir/$h.log" | tail -1 | sed -E 's/^\[[0-9:]+\] //; s/。下一步.*//; s/，工作区有未提交改动/*/' || true)
    smoke_res=$(grep -cE "✅" "$logdir/$h.log" || true)
    h_dom=$(jq -r --arg h "$h" '.hosts[$h].domain // ""' fleet.json 2>/dev/null || true)
    exp_smoke=2
    if [ -z "$h_dom" ] || [[ "$h_dom" == *:* ]] || [[ "$h_dom" =~ ^[0-9.]+$ ]]; then
      exp_smoke=1
    fi
    printf '  ✅ %-10s %s%s\n' "$h" "$status" "$([ "$smoke" = 1 ] && echo "  冒烟 ${smoke_res}/${exp_smoke}")"
  else
    fail=1
    printf '  ❌ %-10s %s（详见 %s）\n' "$h" "$([ "$rc" = 2 ] && echo 冒烟测试失败 || echo 部署失败)" "$logdir/$h.log"
    grep -E "❌|失败|ERROR|回滚" "$logdir/$h.log" | tail -3 | sed 's/^/       /' || true
  fi
}

pending=("${hosts[@]}")
while [ ${#pending[@]} -gt 0 ]; do
  left=()
  for h in "${pending[@]}"; do
    p=$(get_pid "$h")
    if kill -0 "$p" 2>/dev/null; then left+=("$h"); continue; fi
    rc=0; wait "$p" || rc=$?
    report "$h" "$rc"
  done
  pending=("${left[@]+"${left[@]}"}")
  [ ${#pending[@]} -eq 0 ] || sleep 2
done
log "全部完成，用时 $(( $(date +%s) - start ))s"
exit "$fail"
