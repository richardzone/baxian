#!/usr/bin/env bash
#
# 可选扩展：生成订阅并发布到 Cloudflare Worker（所有域名和账号 ID 均从 fleet.yaml site.* 读取）。
#
#   ./scripts/publish-subscriptions.sh                  生成 + 上传 + 校验，打印订阅链接
#   ./scripts/publish-subscriptions.sh --no-print-links 生成 + 上传 + 校验，不打印含 token 的链接（供 AI 助手安全调用）
#   ./scripts/publish-subscriptions.sh --links          只打印订阅链接，不上传
#
# 凭据来源：secrets/admin.sops.yaml（仅 *admin 可解）
#   subscription_token          订阅路径随机 token（至少 32 位）
#   cloudflare_publish_token    Cloudflare API Token（Workers Scripts: Edit + Workers Routes/Custom Domains）
#
# ⚠️ 订阅链接等于全部节点凭据，切勿粘贴到公开场合或让 AI 打印在对话中。

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

links_only=0
no_print_links=0
while [ $# -gt 0 ]; do
  case "$1" in
    --links) links_only=1; shift ;;
    --no-print-links) no_print_links=1; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 1 ;;
  esac
done

site_val() { python3 scripts/fleet_yaml.py --site "$1" 2>/dev/null || true; }
ACCOUNT=$(site_val cloudflare_account_id)
ZONE=$(site_val cloudflare_zone_id)
HOSTNAME=$(site_val sub_domain)
SCRIPT=$(site_val sub_worker_name)
SCRIPT="${SCRIPT:-baxian-sub}"
USER_NAME="${SUB_USER:-$(site_val default_user)}"
USER_NAME="${USER_NAME:-owner}"

for pair in "cloudflare_account_id:${ACCOUNT}" "cloudflare_zone_id:${ZONE}" "sub_domain:${HOSTNAME}"; do
  k="${pair%%:*}"; v="${pair#*:}"
  [ -n "$v" ] || { echo "请在 fleet.yaml 的 site.${k} 填好值后再发布订阅（见 skills/baxian-setup/references/cloudflare-extensions.md）" >&2; exit 1; }
done

[ -s secrets/admin.sops.yaml ] || { echo "缺少 secrets/admin.sops.yaml（参照 secrets/admin.example.yaml 创建并用 sops 加密）" >&2; exit 1; }
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"

umask 077
admin_json=$(sops -d --output-type json secrets/admin.sops.yaml)
TOKEN=$(jq -er '.subscription_token | select(type == "string" and length >= 32)' <<<"$admin_json") \
  || { echo "secrets/admin.sops.yaml 的 subscription_token 缺失或短于 32 位，不发布" >&2; exit 1; }
CF=$(jq -er '.cloudflare_publish_token | select(type == "string" and length > 0)' <<<"$admin_json") \
  || { echo "secrets/admin.sops.yaml 缺少 cloudflare_publish_token" >&2; exit 1; }
unset admin_json

print_links() {
  cat <<EOF
订阅链接（${USER_NAME}）：
  sing-box / SFI / SFA / Karing:      https://${HOSTNAME}/${TOKEN}/singbox
  Clash Meta / Clash Verge / FlClash: https://${HOSTNAME}/${TOKEN}/clash
  分享链接 base64（Shadowrocket 等）: https://${HOSTNAME}/${TOKEN}/uris
EOF
}
[ "$links_only" = 1 ] && { print_links; exit 0; }

# ── 生成并校验 ──────────────────────────────────────────
python3 scripts/client-config.py "$USER_NAME" >/dev/null
out="build/${USER_NAME}"
if command -v sing-box >/dev/null 2>&1; then
  sing-box check -c "$out/sing-box.json" 2>/dev/null || { echo "sing-box 配置校验失败" >&2; exit 1; }
fi
if command -v mihomo >/dev/null 2>&1; then
  t=$(mktemp -d); cp "$out/clash.yaml" "$t/config.yaml"
  mihomo -t -d "$t" >/dev/null 2>&1 || { rm -rf "$t"; echo "Clash 配置校验失败" >&2; exit 1; }
  rm -rf "$t"
fi
uris_b64=$(base64 < "$out/uris.txt" | tr -d '\n')

# ── 上传 Worker ─────────────────────────────────────────
chunks() {
  gzip -9nc < "$2" | base64 | tr -d '\n' | fold -w 4000 \
    | jq -R -s -c --arg n "$1" 'split("\n") | map(select(length > 0))
        | to_entries | map({ type: "secret_text", name: "\($n)_\(.key)", text: .value })'
}
printf '%s' "$uris_b64" > "$out/uris.b64"
bindings=$(jq -s -c --arg token "$TOKEN" \
  '[{ type: "secret_text", name: "TOKEN", text: $token }] + add' \
  <(chunks SUB_SINGBOX "$out/sing-box.json") <(chunks SUB_CLASH "$out/clash.yaml") <(chunks SUB_URIS "$out/uris.b64"))
rm -f "$out/uris.b64"
meta=$(jq -n --argjson b "$bindings" \
  '{ main_module: "worker.js", compatibility_date: "2026-11-01", bindings: $b }')
unset bindings
echo "订阅分段：$(jq -r '[.bindings[].name] | join(" ")' <<<"$meta")"
metafile=$(mktemp); t=""
trap 'rm -f "$metafile" ${t:+"$t"}' EXIT
printf '%s' "$meta" > "$metafile"; unset meta

api() { curl -sS -H "Authorization: Bearer ${CF}" "$@"; }

res=$(api -X PUT "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT}/workers/scripts/${SCRIPT}" \
  -F "metadata=@${metafile};type=application/json" \
  -F "worker.js=@cloudflare/sub-worker.js;filename=worker.js;type=application/javascript+module")
jq -e .success >/dev/null <<<"$res" || { echo "上传失败：$(jq -c .errors <<<"$res")" >&2; exit 1; }
echo "Worker ${SCRIPT} 已更新"

res=$(api -X PUT "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT}/workers/domains" \
  -H "Content-Type: application/json" \
  --data "{\"hostname\":\"${HOSTNAME}\",\"service\":\"${SCRIPT}\",\"zone_id\":\"${ZONE}\",\"environment\":\"production\"}")
jq -e .success >/dev/null <<<"$res" || { echo "绑定域名失败：$(jq -c .errors <<<"$res")" >&2; exit 1; }
echo "已绑定 https://${HOSTNAME}"

# ── 自检 ───────────────────────────────────────────────
sleep 5
for kind in singbox clash uris; do
  code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "https://${HOSTNAME}/${TOKEN}/${kind}" || true)
  echo "  ${kind}: HTTP ${code}"
done
code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "https://${HOSTNAME}/wrong-token/clash" || true)
echo "  错误 token: HTTP ${code}（应为 404）"

t=$(mktemp)
curl -sf -m 20 "https://${HOSTNAME}/${TOKEN}/singbox" -o "$t" || { echo "拉取线上 singbox 订阅失败" >&2; exit 1; }
if command -v sing-box >/dev/null 2>&1; then
  sing-box check -c "$t" 2>/dev/null || { echo "线上 singbox 订阅校验失败" >&2; exit 1; }
fi
n_live=$(jq '[.outbounds[] | select(.server)] | length' "$t")
n_local=$(jq '[.outbounds[] | select(.server)] | length' "$out/sing-box.json")
[ "$n_live" = "$n_local" ] || { echo "线上订阅 ${n_live} 个节点，本地 ${n_local} 个，不一致" >&2; exit 1; }
echo "  线上订阅校验通过：${n_live} 个节点"

if [ "$no_print_links" != 1 ]; then
  echo
  print_links
else
  echo "（已按 --no-print-links 隐藏含 token 的订阅链接；需要查看请在本机手动运行 ./scripts/publish-subscriptions.sh --links）"
fi
