#!/usr/bin/env bash
#
# 生成随机凭据：
#   ./scripts/keygen.sh --user guest-alice --write-sops  # 推荐：静默生成并直接加密写入 secrets/secrets.sops.yaml（零明文输出、不落盘）
#   ./scripts/keygen.sh                                  # 打印主用户 + hosts-sm/ 下全部主机 YAML（仅供本地终端手工粘贴）
#   ./scripts/keygen.sh --user guest-alice               # 打印单个新用户的凭据 YAML（勿在 AI 对话中运行！）
#   ./scripts/keygen.sh --host node1                     # 打印一台主机的服务端密钥 YAML
#
# 接入新机器推荐直接用 ./scripts/add-host.sh（会自动生成密钥、注册 acme-dns 并加密写入 secrets/hosts/<host>.sops.yaml）。
# 依赖：--write-sops 需 sops、python3；打印模式需 openssl、uuidgen；生成主机密钥时需 sing-box（或 docker）。

set -euo pipefail

SINGBOX_IMAGE="ghcr.io/sagernet/sing-box:v1.13.14"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

err() { echo "错误: $*" >&2; exit 1; }

only_user=""
only_host=""
write_sops=0
while [ $# -gt 0 ]; do
  case "$1" in
    --user)
      [ $# -ge 2 ] && [ -n "$2" ] && [[ "$2" != -* ]] || err "--user 需要提供合法用户名"
      only_user="$2"; shift 2 ;;
    --host)
      [ $# -ge 2 ] && [ -n "$2" ] && [[ "$2" != -* ]] || err "--host 需要提供合法主机名"
      only_host="$2"; shift 2 ;;
    --write-sops) write_sops=1; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) err "未知参数: $1" ;;
  esac
done

if [ -n "$only_user" ]; then
  [[ "$only_user" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]] \
    || err "用户名「${only_user}」不合法：必须以字母或下划线开头，仅含字母、数字、下划线、连字符"
fi

if [ "$write_sops" = 1 ]; then
  [ -n "$only_user" ] && [ -z "$only_host" ] || err "--write-sops 必须与 --user <用户名> 搭配使用（节点密钥请用 ./scripts/add-host.sh）"
  command -v sops >/dev/null 2>&1 || err "找不到 sops"
  command -v python3 >/dev/null 2>&1 || err "找不到 python3"
  cd "$REPO_ROOT"
  [ -s secrets/secrets.sops.yaml ] || err "缺少 secrets/secrets.sops.yaml（请先运行 ./scripts/init.sh）"
  grep -q 'ENC\[' secrets/secrets.sops.yaml || err "secrets/secrets.sops.yaml 未加密，拒绝写入"
  export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
  [ -r "$SOPS_AGE_KEY_FILE" ] || err "找不到可读的 age 私钥：${SOPS_AGE_KEY_FILE}"
  status=$(python3 - "$only_user" <<'PY'
import json, os, secrets, string, subprocess, sys, uuid
from pathlib import Path

os.umask(0o077)
user = sys.argv[1]
target = Path("secrets/secrets.sops.yaml")
alphabet = string.ascii_letters + string.digits

def randpw(n: int = 32) -> str:
    return "".join(secrets.choice(alphabet) for _ in range(n))

try:
    dec = subprocess.run(
        ["sops", "-d", "--output-type", "json", str(target)],
        text=True, capture_output=True, check=True,
    )
except subprocess.CalledProcessError as e:
    raise SystemExit(f"sops 解密 {target} 失败：{(e.stderr or '').strip()}")

data = json.loads(dec.stdout)
if not isinstance(data, dict):
    data = {}
users = data.get("users")
if not isinstance(users, dict):
    users = {}
    data["users"] = users

if user in users:
    print("unchanged")
    sys.exit(0)

users[user] = {
    "vless_uuid": str(uuid.uuid4()),
    "hysteria2_password": randpw(),
    "tuic_uuid": str(uuid.uuid4()),
    "tuic_password": randpw(),
    "naive_password": randpw(),
}

tmp = target.parent / f"{target.name}.tmp.{os.getpid()}"
try:
    res = subprocess.run(
        [
            "sops", "-e",
            "--filename-override", str(target),
            "--input-type", "json",
            "--output-type", "yaml",
            "/dev/stdin",
        ],
        input=json.dumps(data),
        text=True, capture_output=True, check=True,
    )
    if "ENC[" not in res.stdout:
        raise SystemExit("加密校验失败：未检测到 ENC[")
    tmp.write_text(res.stdout, encoding="utf-8")
    os.replace(tmp, target)
except subprocess.CalledProcessError as e:
    raise SystemExit(f"sops 加密失败：{(e.stderr or '').strip()}")
finally:
    if tmp.exists():
        tmp.unlink()
print("merged")
PY
)
  case "$status" in
    merged)
      echo "已为用户 ${only_user} 生成随机凭据并加密写入 secrets/secrets.sops.yaml（明文未落盘、未打印）" >&2 ;;
    unchanged)
      echo "secrets/secrets.sops.yaml 中已存在用户 ${only_user} 的凭据，保留未动" >&2 ;;
    *)
      err "写入 secrets/secrets.sops.yaml 返回异常状态：${status}" ;;
  esac
  exit 0
fi

for cmd in openssl uuidgen; do
  command -v "$cmd" >/dev/null 2>&1 || err "找不到 $cmd"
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
  1. 新增用户（推荐零明文）：运行 `./scripts/keygen.sh --user <用户名> --write-sops` 直接静默加密写入 `secrets/secrets.sops.yaml`
     （或在本机终端手工运行 `sops secrets/secrets.sops.yaml` 粘进 users 段并保存）
  2. 新增节点：推荐直接使用 `./scripts/add-host.sh`，会自动生成并加密 `secrets/hosts/<host>.sops.yaml`
  3. 确认已加密：`head secrets/secrets.sops.yaml` 必须看到 ENC[...] 后才可 git add
EOF
