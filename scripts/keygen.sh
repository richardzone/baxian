#!/usr/bin/env bash
#
# 生成随机凭据，输出 YAML（仅供粘贴进 sops 编辑界面或参考，切勿把明文落盘提交）：
#   ./scripts/keygen.sh                        # 主用户 + hosts-sm/ 下全部主机
#   ./scripts/keygen.sh --user guest-alice     # 只生成一个新用户的凭据
#   ./scripts/keygen.sh --host node1           # 只生成一台主机的服务端密钥
#
# 接入新机器推荐直接用 ./scripts/add-host.sh（会自动生成密钥、注册 acme-dns 并加密写入 secrets/hosts/<host>.sops.yaml）。
# 依赖：openssl、uuidgen；生成主机密钥时需 sing-box（或 docker）。

set -euo pipefail

SINGBOX_IMAGE="ghcr.io/sagernet/sing-box:v1.13.14"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

err() { echo "错误: $*" >&2; exit 1; }

for cmd in openssl uuidgen; do
  command -v "$cmd" >/dev/null 2>&1 || err "找不到 $cmd"
done

only_user=""
only_host=""
while [ $# -gt 0 ]; do
  case "$1" in
    --user) only_user="${2:-}"; shift 2 ;;
    --host) only_host="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) err "未知参数: $1" ;;
  esac
done

default_user=$(python3 "$REPO_ROOT/scripts/fleet_yaml.py" --site default_user 2>/dev/null || echo "owner")

# 生成不含 shell 特殊字符的随机密码
randpw() { openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 32; }
lc_uuid() { uuidgen | tr '[:upper:]' '[:lower:]'; }

public_notes=()

# ══ 用户凭据 ══════════════════════════════════════════
if [ -z "$only_host" ]; then
  users=("${only_user:-$default_user}")
  echo "users:"
  for u in "${users[@]}"; do
    echo "  正在生成用户 $u ..." >&2
    cat <<EOF
  ${u}:
    vless_uuid: $(lc_uuid)
    hysteria2_password: $(randpw)
    tuic_uuid: $(lc_uuid)
    tuic_password: $(randpw)
    naive_password: $(randpw)
EOF
  done
  echo ""
fi

# ══ 主机服务端密钥 ════════════════════════════════════
if [ -z "$only_user" ]; then
  hosts=()
  if [ -n "$only_host" ]; then
    hosts=("$only_host")
  else
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      b="$(basename "$f" .nix)"
      case "$b" in _*) continue ;; esac
      hosts+=("$b")
    done < <(find "$REPO_ROOT/hosts-sm" -maxdepth 1 -name '*.nix' | sort)
  fi

  if [ ${#hosts[@]} -gt 0 ]; then
    echo "hosts:"
    for h in "${hosts[@]}"; do
      echo "  正在生成主机 $h ..." >&2
      if command -v sing-box >/dev/null 2>&1; then
        keypair=$(sing-box generate reality-keypair)
      else
        command -v docker >/dev/null 2>&1 || err "需要 sing-box 或 docker 来生成 REALITY 密钥对"
        keypair=$(docker run --rm "$SINGBOX_IMAGE" generate reality-keypair)
      fi
      priv=$(awk -F': *' '/PrivateKey/ {print $2}' <<<"$keypair" | tr -d '\r')
      pub=$(awk -F': *' '/PublicKey/  {print $2}' <<<"$keypair" | tr -d '\r')
      sid=$(openssl rand -hex 8)

      [ -n "$priv" ] && [ -n "$pub" ] || err "$h 的 REALITY 密钥对解析失败"

      cat <<EOF
  ${h}:
    reality_private_key: ${priv}
    hysteria2_obfs: $(randpw)
EOF

      public_notes+=("$(printf 'hosts-sm/%s.nix:\n      realityShortId   = "%s";\n      realityPublicKey = "%s";' "$h" "$sid" "$pub")")
    done
    echo ""
  elif [ -n "$only_host" ]; then
    err "没有指定有效的主机名"
  fi
fi

if [ ${#public_notes[@]} -gt 0 ]; then
  {
    echo ""
    echo "────────────────────────────────────────────────────────"
    echo "以下是非机密值，填到对应的 hosts-sm/*.nix（不要放进 secrets）："
    echo ""
    printf '  %s\n' "${public_notes[@]}"
  } >&2
fi

cat >&2 <<'EOF'

────────────────────────────────────────────────────────
下一步：
  1. 新增用户：运行 `sops secrets/secrets.sops.yaml`，把 users 段粘进去并保存（自动加密）
  2. 新增节点：推荐直接使用 `./scripts/add-host.sh`，会自动生成并加密 `secrets/hosts/<host>.sops.yaml`
  3. 确认已加密：`head secrets/secrets.sops.yaml` 必须看到 ENC[...] 后才可 git add
EOF
