#!/usr/bin/env bash
#
# 可选扩展：发布 fleet 仪表盘 Worker（所有域名和账号 ID 均从 fleet.yaml site.* 读取）。
#
#   ./scripts/publish-fleet-dashboard.sh              采集本地快照 + 打包 + 上传
#   ./scripts/publish-fleet-dashboard.sh --no-probe   跳过 SSH 采集，用现有 build/fleet-status.json
#
# 前提：已在 Cloudflare 控制台建好 Access 应用（保护 site.fleet_domain）与 D1 数据库，
# 并在 fleet.yaml 填好 site.cloudflare_account_id / cloudflare_zone_id / fleet_domain /
# fleet_ingest_domain / fleet_d1_id / access_team / access_aud。

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

case "${1:-}" in
  -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
esac

command -v node >/dev/null 2>&1 \
  || { echo "缺少 node 命令（发布前需运行 scripts/test-fleet-sshsig.mjs 验签自测）；macOS 可运行：brew install node" >&2; exit 1; }

site_val() { python3 scripts/fleet_yaml.py --site "$1" 2>/dev/null || true; }
ACCOUNT=$(site_val cloudflare_account_id)
ZONE=$(site_val cloudflare_zone_id)
HOSTNAME=$(site_val fleet_domain)
INGEST=$(site_val fleet_ingest_domain)
SCRIPT=$(site_val fleet_worker_name); SCRIPT="${SCRIPT:-baxian-fleet}"
D1_ID=$(site_val fleet_d1_id)
ACCESS_TEAM=$(site_val access_team)
while [[ "$ACCESS_TEAM" == */ ]]; do ACCESS_TEAM="${ACCESS_TEAM%/}"; done
ACCESS_AUD=$(site_val access_aud)
ALERT_FROM=$(site_val alert_from)
ALERT_TO=$(site_val alert_to)

for pair in \
  "cloudflare_account_id:${ACCOUNT}" \
  "cloudflare_zone_id:${ZONE}" \
  "fleet_domain:${HOSTNAME}" \
  "fleet_ingest_domain:${INGEST}" \
  "fleet_d1_id:${D1_ID}" \
  "access_team:${ACCESS_TEAM}" \
  "access_aud:${ACCESS_AUD}"; do
  k="${pair%%:*}"; v="${pair#*:}"
  [ -n "$v" ] || { echo "请在 fleet.yaml 的 site.${k} 填好值后再发布仪表盘（见 skills/baxian-setup/references/cloudflare-extensions.md）" >&2; exit 1; }
done

[ -s secrets/admin.sops.yaml ] || { echo "缺少 secrets/admin.sops.yaml" >&2; exit 1; }
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"

umask 077
API="https://api.cloudflare.com/client/v4/accounts/${ACCOUNT}"

# ── 采集 + 打包 ──────────────────────────────────────────
[ "${1:-}" = "--no-probe" ] || ./scripts/fleet-status.sh
site=build/fleet-site
python3 scripts/fleet_yaml.py --check-json || exit 1

# ── 每台的目标 outPath（可选，在 planner 上对默认分支只求值）──
targets=build/fleet-targets.json
mkdir -p build && rm -f "$targets"
pssh=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
planner="${PLANNER:-$(python3 scripts/fleet_yaml.py --auto-planner 2>/dev/null || true)}"
evaluated_at=$(date +%s)
default_ref=$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || echo "origin/main")
if ! git rev-parse -q --verify "$default_ref" >/dev/null 2>&1; then
  default_ref="HEAD"
fi
if [ -n "$planner" ] \
   && ref=$(git rev-parse -q --verify "$default_ref") \
   && rdir=$(ssh -n "${pssh[@]}" "$planner" 'mktemp -d "$HOME/baxian-targets.XXXXXX"' 2>/dev/null) \
   && [ -n "$rdir" ]; then
  if git archive "$ref" | ssh "${pssh[@]}" "$planner" "tar -x -C '${rdir}'" \
     && want=$(ssh -n "${pssh[@]}" "$planner" ". /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh && cd '${rdir}' \
          && timeout 600 nix eval --json --apply 's: builtins.mapAttrs (n: v: v.outPath) s' .#systemConfigs") \
     && jq -e 'type == "object" and length > 0' >/dev/null <<<"$want"; then
    jq -n --arg ref "${ref:0:7}" --argjson t "$want" --argjson at "$evaluated_at" '{ref: $ref, evaluated_at: $at, targets: $t}' > "$targets"
    echo "  目标版本：${default_ref} ${ref:0:7}，$(jq length <<<"$want") 台（在 ${planner} 上求值）"
  else
    echo "⚠️  在 ${planner} 上求值失败：页面上部署状态显示「未知」" >&2
  fi
  ssh -n "${pssh[@]}" "$planner" "rm -rf '${rdir}'" || true
else
  echo "⚠️  跳过目标 outPath 求值（未配置 planner 或无法连接）：页面上部署状态显示「未知」" >&2
fi

python3 scripts/fleet-dashboard.py --out "$site"
node scripts/test-fleet-sshsig.mjs >/dev/null || { echo "验签自测没过，不发布" >&2; exit 1; }

CF=$(sops -d --extract '["cloudflare_publish_token"]' secrets/admin.sops.yaml)
curl_cfg_escape() {
  local v="$1"
  case "$v" in
    *$'\n'*|*$'\r'*)
      echo "错误：凭据或配置值包含换行控制字符，拒绝写入 curl 配置" >&2
      return 1 ;;
  esac
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  printf '%s' "$v"
}
api() {
  local esc
  esc=$(curl_cfg_escape "$CF") || return 1
  printf 'header = "Authorization: Bearer %s"\n' "$esc" | curl -sS -K - "$@"
}
ok() { jq -e .success >/dev/null <<<"$1"; }

# ── 先确认 Access 在挡着页面域名 ─────────────────────────
probe() {
  local ip=""
  ip=$(dig +short +time=3 +tries=1 "$1" A @1.1.1.1 2>/dev/null | grep -E '^[0-9.]+$' | head -1 || true)
  [ -n "$ip" ] || ip=$(dig +short +time=3 +tries=1 "$1" A @8.8.8.8 2>/dev/null | grep -E '^[0-9.]+$' | head -1 || true)
  [ -n "$ip" ] || ip=$(dig +short +time=3 +tries=1 "$1" A 2>/dev/null | grep -E '^[0-9.]+$' | head -1 || true)
  [ -n "$ip" ] || { echo "000 "; return; }
  curl -s -o /dev/null -m 20 --resolve "$1:443:${ip}" -w '%{http_code} %{redirect_url}' "https://$1${2:-/}" || true
}
loc=$(probe "$HOSTNAME")
case "$loc" in
  "000 "*|"") echo "  ${HOSTNAME} 还连不上（首次发布），绑定后再检查 Access" ;;
  "302 ${ACCESS_TEAM}/cdn-cgi/access/login"*) echo "  Access 已生效：未登录访问被重定向到登录页" ;;
  *) echo "Access 没有挡住 ${HOSTNAME}（返回 ${loc}），不发布" >&2; exit 1 ;;
esac

# ── 上传 Worker ─────────────────────────────────────────
meta=$(jq -n \
  --arg team "$ACCESS_TEAM" \
  --arg aud "$ACCESS_AUD" \
  --arg d1 "$D1_ID" \
  --arg ingest "$INGEST" \
  --arg dash "https://${HOSTNAME}/" \
  --arg afrom "$ALERT_FROM" \
  --arg ato "$ALERT_TO" \
  '{ main_module: "worker.js", compatibility_date: "2026-11-01",
     keep_bindings: ["secret_text"],
     bindings: (
       [ { type: "plain_text", name: "ACCESS_TEAM",   text: $team },
         { type: "plain_text", name: "ACCESS_AUD",    text: $aud },
         { type: "plain_text", name: "INGEST_HOST",   text: $ingest },
         { type: "plain_text", name: "DASHBOARD_URL", text: $dash },
         { type: "d1", name: "DB", id: $d1 } ]
       + (if $afrom != "" then [{ type: "plain_text", name: "ALERT_FROM", text: $afrom }] else [] end)
       + (if $ato   != "" then [{ type: "plain_text", name: "ALERT_TO",   text: $ato   }] else [] end)
     ) }')
metafile=$(mktemp); trap 'rm -f "$metafile"' EXIT
printf '%s' "$meta" > "$metafile"

js="type=application/javascript+module"
txt="type=text/plain"
res=$(api -X PUT "${API}/workers/scripts/${SCRIPT}" \
  -F "metadata=@${metafile};type=application/json" \
  -F "worker.js=@cloudflare/fleet-worker.js;filename=worker.js;${js}" \
  -F "fleet-core.js=@cloudflare/fleet-core.js;filename=fleet-core.js;${js}" \
  -F "fleet-sshsig.js=@cloudflare/fleet-sshsig.js;filename=fleet-sshsig.js;${js}" \
  -F "fleet-core.js.txt=@cloudflare/fleet-core.js;filename=fleet-core.js.txt;${txt}" \
  -F "fleet-ui.js.txt=@cloudflare/fleet-ui.js;filename=fleet-ui.js.txt;${txt}" \
  -F "fleet.css=@cloudflare/fleet.css;filename=fleet.css;${txt}" \
  -F "index.html=@${site}/index.html;filename=index.html;${txt}" \
  -F "inventory.json.txt=@${site}/inventory.json;filename=inventory.json.txt;${txt}" \
  -F "mac-reports.json.txt=@${site}/mac-reports.json;filename=mac-reports.json.txt;${txt}")
ok "$res" || { echo "上传失败：$(jq -c .errors <<<"$res")" >&2; exit 1; }
echo "Worker ${SCRIPT} 已更新"

res=$(api -X POST "${API}/workers/scripts/${SCRIPT}/subdomain" -H "Content-Type: application/json" --data '{"enabled":false}')
ok "$res" || echo "  （关闭 workers.dev 失败：$(jq -c .errors <<<"$res")）" >&2

res=$(api -X PUT "${API}/workers/scripts/${SCRIPT}/schedules" -H "Content-Type: application/json" --data '[{"cron":"*/5 * * * *"}]')
ok "$res" || { echo "设置 Cron 失败：$(jq -c .errors <<<"$res")" >&2; exit 1; }

for h in "$HOSTNAME" "$INGEST"; do
  domain_payload=$(jq -n --arg h "$h" --arg s "$SCRIPT" --arg z "$ZONE" \
    '{hostname:$h, service:$s, zone_id:$z, environment:"production"}')
  res=$(api -X PUT "${API}/workers/domains" -H "Content-Type: application/json" \
    --data "$domain_payload")
  ok "$res" || { echo "绑定 ${h} 失败：$(jq -c .errors <<<"$res")" >&2; exit 1; }
done
unset CF
echo "已绑定 https://${HOSTNAME} 和 https://${INGEST}"

sleep 5
loc=""
for _ in 1 2 3 4 5 6; do
  loc=$(probe "$HOSTNAME")
  [ -n "$loc" ] && [ "${loc%% *}" != "000" ] && break
  sleep 10
done
echo "  页面未登录访问：${loc%%\?*}"
case "$loc" in "302 ${ACCESS_TEAM}/cdn-cgi/access/login"*) ;; *) echo "⚠️  Access 没有挡住 ${HOSTNAME}（返回 ${loc:-空}），立即检查！" >&2; exit 1 ;; esac
code=""
for _ in 1 2 3 4 5 6; do
  code=$(probe "$INGEST" /)
  [ -n "$code" ] && [ "${code%% *}" != "000" ] && break
  sleep 10
done
ingest_code="${code%% *}"
echo "  上报域名 GET /：${ingest_code:-空}（应为 404，页面不在这个域名上）"
case "$ingest_code" in
  404) ;;
  *) echo "⚠️  ${INGEST} 上 GET / 返回 ${ingest_code:-空}（必须为 404），检查 Worker 路由或 DNS！" >&2; exit 1 ;;
esac
