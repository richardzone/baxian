#!/usr/bin/env bash
#
# 可选扩展：把 Resend API key 存成 fleet Worker 的加密变量 RESEND_API_KEY，并发一封测试邮件。
# 所有配置（Account ID / Worker 名 / 发件和收件地址）均从 fleet.yaml site.* 读取。
#
#   ./scripts/set-fleet-alert-key.sh
#
# key 在提示符下无回显粘贴，只发给 Resend 与 Cloudflare，不写进仓库、不落盘、不进 shell 历史。

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

site_val() { python3 scripts/fleet_yaml.py --site "$1" 2>/dev/null || true; }
ACCOUNT=$(site_val cloudflare_account_id)
SCRIPT=$(site_val fleet_worker_name); SCRIPT="${SCRIPT:-baxian-fleet}"
FROM=$(site_val alert_from)
TO=$(site_val alert_to)
DASH=$(site_val fleet_domain)

for pair in "cloudflare_account_id:${ACCOUNT}" "alert_from:${FROM}" "alert_to:${TO}"; do
  k="${pair%%:*}"; v="${pair#*:}"
  [ -n "$v" ] || { echo "请在 fleet.yaml 的 site.${k} 填好值后再运行" >&2; exit 1; }
done
[ -s secrets/admin.sops.yaml ] || { echo "缺少 secrets/admin.sops.yaml" >&2; exit 1; }
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"

umask 077
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

read -r -s -p "粘贴 Resend API key（以 re_ 开头，不会显示）：" KEY; echo
[[ "$KEY" == re_* ]] || { echo "看起来不是 Resend 的 key（应以 re_ 开头）" >&2; exit 1; }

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

jq -n --arg from "baxian fleet <${FROM}>" --arg to "$TO" --arg dash "${DASH:+https://${DASH}/}" \
  '{from: $from, to: [$to], subject: "[fleet] 测试邮件：Resend 已接通",
    text: ("这是 scripts/set-fleet-alert-key.sh 发的测试邮件。收到说明 Resend 的 key 和发件域名都没问题。\n" + (if $dash != "" then "\n" + $dash + "\n" else "" end))}' \
  > "$workdir/mail.json"
esc_key=$(curl_cfg_escape "$KEY") || exit 1
resp=$(printf 'header = "Authorization: Bearer %s"\n' "$esc_key" \
  | curl -sS -w '\n%{http_code}' -K - https://api.resend.com/emails \
    -H 'content-type: application/json' --data-binary "@${workdir}/mail.json")
unset esc_key
code=${resp##*$'\n'}
[ "$code" = 200 ] || { echo "Resend 拒绝了（HTTP ${code}）：${resp%$'\n'*}" >&2; exit 1; }
echo "测试邮件已发出，请去 ${TO} 查收（可能在垃圾箱）"

CF=$(sops -d --extract '["cloudflare_publish_token"]' secrets/admin.sops.yaml)
printf '%s' "$KEY" | jq -Rs '{name: "RESEND_API_KEY", text: ., type: "secret_text"}' > "$workdir/secret.json"
unset KEY
esc_cf=$(curl_cfg_escape "$CF") || exit 1
res=$(printf 'header = "Authorization: Bearer %s"\n' "$esc_cf" \
  | curl -sS -X PUT -K - "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT}/workers/scripts/${SCRIPT}/secrets" \
    -H 'content-type: application/json' --data-binary "@${workdir}/secret.json")
unset CF esc_cf
jq -e .success >/dev/null <<<"$res" || { echo "存 Worker 变量失败：$(jq -c .errors <<<"$res")" >&2; exit 1; }
echo "已存为 Worker ${SCRIPT} 的加密变量 RESEND_API_KEY。下一次 Cron（5 分钟内）会发一封「监控已启用」。"
