#!/usr/bin/env bash
#
# 一键离线总检脚本（不连远程机器、不调云 API）：
#   1. 安全与脱敏扫描（scripts/check-sanitized.py --auto-template）
#   2. fleet.yaml ↔ fleet.json 同步与子集解析检查
#   3. 全部 scripts/*.sh 经 /bin/bash -n 语法检查（兼容 macOS bash 3.2）
#   4. shellcheck 检查（若已安装）
#   5. 全部 Python 离线单元测试（含 sing-box CGNAT 路由测试）
#   6. 全部 Node 离线单元测试（SSHSIG 验签、订阅 Token 防护、仪表盘告警）
#   7. 本地仪表盘打包自检（fleet-dashboard.py --local）

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

BASH_BIN="/bin/bash"
[ -x "$BASH_BIN" ] || BASH_BIN="$(command -v bash)"

pass=0
fail=0

run_step() {
  local label="$1"; shift
  printf '==> %s\n' "$label"
  if "$@"; then
    pass=$((pass + 1))
  else
    printf '❌ 失败：%s\n' "$label" >&2
    fail=$((fail + 1))
  fi
}

# 1. 安全脱敏扫描
run_step "安全脱敏扫描 (check-sanitized.py)" python3 scripts/check-sanitized.py --auto-template

# 2. fleet.yaml ↔ fleet.json 同步检查
run_step "fleet.yaml ↔ fleet.json 同步校验" python3 scripts/fleet_yaml.py --check-json
run_step "fleet.yaml 内置子集解析校验" python3 scripts/fleet_yaml.py --subset >/dev/null

# 3. 全部 shell 脚本 macOS bash 3.2 语法检查
check_bash_syntax() {
  local f
  for f in scripts/*.sh; do
    "$BASH_BIN" -n "$f" || return 1
  done
  echo "  ok: 全部 scripts/*.sh 通过 ${BASH_BIN} -n"
}
run_step "Shell 语法检查 (${BASH_BIN} -n)" check_bash_syntax

# 4. shellcheck（如已安装）
if command -v shellcheck >/dev/null 2>&1; then
  run_step "shellcheck -s bash scripts/egress-guard.sh" shellcheck -s bash scripts/egress-guard.sh
  check_all_shellcheck() {
    local f
    for f in scripts/*.sh; do
      [ "$f" = "scripts/egress-guard.sh" ] && continue
      shellcheck -s bash -e SC2029,SC2086,SC2034,SC2012,SC2015 "$f" || return 1
    done
    echo "  ok: 全部 scripts/*.sh 通过 shellcheck"
  }
  run_step "shellcheck 全部脚本" check_all_shellcheck
else
  echo "==> [跳过] shellcheck 未安装"
fi

# 5. Python 离线单元测试
for t in scripts/test-*.py; do
  [ -f "$t" ] || continue
  if [ "$t" = "scripts/test-proxy-cgnat.py" ] && ! command -v sing-box >/dev/null 2>&1; then
    echo "==> [跳过] ${t}（本机未安装 sing-box）"
    continue
  fi
  run_step "Python 测试: ${t}" python3 "$t"
done

# 6. Node 离线单元测试
if command -v node >/dev/null 2>&1; then
  for t in scripts/test-*.mjs; do
    [ -f "$t" ] || continue
    run_step "Node 测试: ${t}" node "$t"
  done
else
  echo "==> [跳过] node 未安装，跳过 scripts/test-*.mjs"
fi

# 7. 本地仪表盘打包冒烟检查
check_dashboard_local() {
  local tmp rc=0
  tmp=$(mktemp -d)
  python3 scripts/fleet-dashboard.py --local --out "$tmp/dashboard.html" >/dev/null || rc=$?
  if [ "$rc" -eq 0 ]; then
    grep -q 'baxian fleet' "$tmp/dashboard.html" || rc=$?
  fi
  rm -rf "$tmp"
  [ "$rc" -eq 0 ] && echo "  ok: fleet-dashboard.py --local 打包正常"
  return "$rc"
}
run_step "本地仪表盘打包自检" check_dashboard_local

echo ""
echo "════════════════════════════════════════════════════════"
echo "总检汇总：通过 ${pass} 项，失败 ${fail} 项"
echo "════════════════════════════════════════════════════════"
[ "$fail" -eq 0 ]
