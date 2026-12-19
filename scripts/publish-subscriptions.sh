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
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT

admin_json=$(sops -d --output-type json secrets/admin.sops.yaml)
TOKEN=$(jq -er '.subscription_token | select(type == "string" and test("\\A[A-Za-z0-9_-]{32,}\\z"))' <<<"$admin_json") \
  || { echo "secrets/admin.sops.yaml 的 subscription_token 缺失、短于 32 位或包含非法字符（仅允许字母、数字、_、-），不发布" >&2; exit 1; }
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
  mihomo_dir="$workdir/mihomo"
  mkdir -p "$mihomo_dir"
  cp "$out/clash.yaml" "$mihomo_dir/config.yaml"
  mihomo -t -d "$mihomo_dir" >/dev/null 2>&1 || { echo "Clash 配置校验失败" >&2; exit 1; }
fi

# ── 上传 Worker（所有凭据与分段内容通过 stdin / 0600 临时文件传递，不进命令行 argv）──
metafile="$workdir/meta.json"
printf '%s' "$TOKEN" | python3 -c '
import base64
import gzip
import json
import sys
from pathlib import Path

sb_path, clash_path, uris_path, meta_path = [Path(p) for p in sys.argv[1:5]]
token = sys.stdin.read()

def make_chunks(name: str, raw: bytes) -> list[dict]:
    b64 = base64.b64encode(gzip.compress(raw, compresslevel=9)).decode("ascii")
    return [
        {"type": "secret_text", "name": f"{name}_{idx}", "text": b64[i : i + 4000]}
        for idx, i in enumerate(range(0, len(b64), 4000))
    ]

uris_b64 = base64.b64encode(uris_path.read_bytes())
bindings = [{"type": "secret_text", "name": "TOKEN", "text": token}]
bindings.extend(make_chunks("SUB_SINGBOX", sb_path.read_bytes()))
bindings.extend(make_chunks("SUB_CLASH", clash_path.read_bytes()))
bindings.extend(make_chunks("SUB_URIS", uris_b64))

meta = {
    "main_module": "worker.js",
    "compatibility_date": "2026-11-01",
    "bindings": bindings,
}
Path(meta_path).write_text(json.dumps(meta, separators=(",", ":")), encoding="utf-8")
' "$out/sing-box.json" "$out/clash.yaml" "$out/uris.txt" "$metafile"
echo "订阅分段：$(jq -r '[.bindings[].name] | join(" ")' "$metafile")"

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

res=$(api -X PUT "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT}/workers/scripts/${SCRIPT}" \
  -F "metadata=@${metafile};type=application/json" \
  -F "worker.js=@cloudflare/sub-worker.js;filename=worker.js;type=application/javascript+module")
jq -e .success >/dev/null <<<"$res" || { echo "上传失败：$(jq -c .errors <<<"$res")" >&2; exit 1; }
echo "Worker ${SCRIPT} 已更新"

# 关闭默认的 *.workers.dev 子域，避免绕过自定义域名上的 WAF / 限流 / 日志策略
res=$(api -X POST "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT}/workers/scripts/${SCRIPT}/subdomain" \
  -H "Content-Type: application/json" --data '{"enabled":false}' || true)
jq -e .success >/dev/null 2>&1 <<<"$res" || echo "  （关闭 workers.dev 失败：$(jq -c .errors 2>/dev/null <<<"$res" || printf '%s' "$res")）" >&2

domain_payload=$(jq -n --arg h "$HOSTNAME" --arg s "$SCRIPT" --arg z "$ZONE" \
  '{hostname:$h, service:$s, zone_id:$z, environment:"production"}')
res=$(api -X PUT "https://api.cloudflare.com/client/v4/accounts/${ACCOUNT}/workers/domains" \
  -H "Content-Type: application/json" \
  --data "$domain_payload")
jq -e .success >/dev/null <<<"$res" || { echo "绑定域名失败：$(jq -c .errors <<<"$res")" >&2; exit 1; }
unset CF
echo "已绑定 https://${HOSTNAME}"

# ── 自检（TOKEN 经 curl -K - 传递，不进命令行 argv；严格断言 200 / 404）─────────
sleep 5
for kind in singbox clash uris; do
  code=""
  esc_url=$(curl_cfg_escape "https://${HOSTNAME}/${TOKEN}/${kind}") || exit 1
  for _ in 1 2 3 4 5 6; do
    code=$(printf 'url = "%s"\n' "$esc_url" \
      | curl -s -o /dev/null -m 20 -w '%{http_code}' -K - || true)
    [ -n "$code" ] && [ "$code" != "000" ] && break
    sleep 10
  done
  unset esc_url
  echo "  ${kind}: HTTP ${code}"
  [ "$code" = "200" ] || { echo "线上自检失败：${kind} 返回 HTTP ${code:-空}（应为 200）" >&2; exit 1; }
done
code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' "https://${HOSTNAME}/wrong-token/clash" || true)
echo "  错误 token: HTTP ${code}（应为 404）"
[ "$code" = "404" ] || { echo "线上自检失败：错误 token 返回 HTTP ${code:-空}（必须为 404）" >&2; exit 1; }

t="$workdir/live-singbox.json"
esc_url=$(curl_cfg_escape "https://${HOSTNAME}/${TOKEN}/singbox") || exit 1
printf 'url = "%s"\n' "$esc_url" \
  | curl -sf -m 20 -K - -o "$t" || { unset esc_url; echo "拉取线上 singbox 订阅失败" >&2; exit 1; }
unset esc_url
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
