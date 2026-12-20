#!/usr/bin/env bash
#
# 初始化 baxian 仓库（幂等，支持交互式与非交互式参数）。
#
#   ./scripts/init.sh --domain myproxy.net --email me@myproxy.net --user alice
#   ./scripts/init.sh --no-domain --user alice # 无域名纯 IP 模式（仅 VLESS+REALITY）
#   ./scripts/init.sh                          # 交互式引导输入
#
# 做的事：
#   1. 检查本机依赖（sops、age / age-keygen、jq、openssl、python3）
#   2. 检查或生成 admin age 密钥（~/.config/sops/age/keys.txt），绝不打印私钥
#   3. 更新 fleet.yaml 的 site.base_domain / site.acme_email / site.default_user 并同步 fleet.json
#   4. 同步 modules/users.nix 中的主用户名
#   5. 生成 .sops.yaml（登记 *admin 公钥）
#   6. 如 secrets/secrets.sops.yaml 不存在，则在内存中生成主用户随机凭据并直接 SOPS 加密落盘；
#      若已存在但缺少当前 --user 凭据，则在内存中合并新增该用户凭据并原子加密写回
#
# 重复运行不会覆盖已有的 age 密钥或已有用户的加密凭据。

set -euo pipefail

usage="用法: init.sh [--domain <根域名> --email <ACME邮箱> | --no-domain] [--user <主用户名>] [--age-key <路径>] [--non-interactive]"
base_domain=""
acme_email=""
default_user=""
age_key="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
non_interactive=0
no_domain=0

while [ $# -gt 0 ]; do
  case "$1" in
    --domain) base_domain="${2:?--domain 需要域名}"; shift 2 ;;
    --email) acme_email="${2:?--email 需要邮箱}"; shift 2 ;;
    --no-domain|--ip-only) no_domain=1; shift ;;
    --user) default_user="${2:?--user 需要用户名}"; shift 2 ;;
    --age-key) age_key="${2:?--age-key 需要路径}"; shift 2 ;;
    --non-interactive) non_interactive=1; shift ;;
    -h|--help) echo "$usage"; exit 0 ;;
    *) echo "未知参数: $1（$usage）" >&2; exit 1 ;;
  esac
done

if [ "$no_domain" = 1 ] && { [ -n "$base_domain" ] || [ -n "$acme_email" ]; }; then
  echo "错误：--no-domain 不能与 --domain 或 --email 同时使用" >&2
  exit 1
fi

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
umask 077
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

# ── 1. 检查本机工具 ───────────────────────────────────────
missing=()
for c in sops age-keygen jq openssl python3; do
  command -v "$c" >/dev/null 2>&1 || missing+=("$c")
done
if [ ${#missing[@]} -gt 0 ]; then
  log "缺少必要工具：${missing[*]}"
  log "可运行 ./scripts/install-deps.sh 自动安装（macOS 也可手动执行 brew install sops age jq sing-box）"
  exit 1
fi
if ! command -v sing-box >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
  log "提示：尚未安装 sing-box（add-host.sh 与本地 smoke-test.sh 需要它）；可运行 ./scripts/install-deps.sh 自动安装"
fi

# ── 2. 读取或询问必填参数 ─────────────────────────────────
cur_domain=$(python3 scripts/fleet_yaml.py --site base_domain 2>/dev/null || echo "example.com")
cur_email=$(python3 scripts/fleet_yaml.py --site acme_email 2>/dev/null || echo "you@example.com")
cur_user=$(python3 scripts/fleet_yaml.py --site default_user 2>/dev/null || echo "owner")

if [ "$no_domain" = 0 ] && [ -z "$base_domain" ]; then
  if [ "$non_interactive" = 1 ]; then
    log "非交互模式必须提供 --domain <域名> --email <邮箱>，或传入 --no-domain 走纯 IP 模式"; exit 1
  fi
  read -r -p "你的根域名（没有域名直接回车或输入 none 走纯 IP 的 VLESS+REALITY 模式；有域名如 myproxy.net）[当前 ${cur_domain:-无域名}]: " base_domain
  if [ "$base_domain" = "none" ] || { [ -z "$base_domain" ] && { [ -z "$cur_domain" ] || [ "$cur_domain" = "example.com" ]; }; }; then
    no_domain=1
    base_domain=""
    acme_email=""
  elif [ -z "$base_domain" ]; then
    base_domain="$cur_domain"
  fi
fi
if [ "$no_domain" = 0 ] && [ -z "$acme_email" ]; then
  if [ "$non_interactive" = 1 ]; then
    log "缺少 --email（非交互模式使用域名时必须提供）"; exit 1
  fi
  read -r -p "ACME 证书通知邮箱 [当前 ${cur_email:-未设置}]: " acme_email
  acme_email="${acme_email:-$cur_email}"
fi
if [ -z "$default_user" ]; then
  if [ "$non_interactive" = 1 ]; then
    default_user="$cur_user"
  else
    read -r -p "主代理用户名（仅字母/数字/连字符/下划线）[当前 ${cur_user}]: " default_user
    default_user="${default_user:-$cur_user}"
  fi
fi

for _val in "$base_domain" "$acme_email" "$default_user"; do
  case "$_val" in
    *$'\n'*|*$'\r'*)
      log "错误：域名、邮箱或用户名不得包含换行控制字符"
      exit 1 ;;
  esac
done

if [ "$no_domain" = 1 ]; then
  base_domain=""
  acme_email=""
  log "模式：无域名纯 IP 直连（仅启用 VLESS+REALITY，日后买域名可随时用 init.sh --domain 升级）"
else
  # 校验根域名格式（禁止示例占位域名、IP 字面量、端口、协议前缀、空白或 YAML 特殊字符）
  if [ -z "$base_domain" ] || [ "$base_domain" = "example.com" ] || [ "$base_domain" = "example.invalid" ] \
     || ! printf '%s\n' "$base_domain" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$' \
     || printf '%s\n' "$base_domain" | grep -Eq '^[0-9]+(\.[0-9]+)+$'; then
    log "根域名「${base_domain}」不合法：请填你自己的真实根域名（例如 myproxy.net），无域名请传 --no-domain"
    exit 1
  fi

  # 校验邮箱格式（禁止空白、#、反斜杠或缺少 @）
  if [ -z "$acme_email" ] || ! printf '%s\n' "$acme_email" | grep -Eq '^[^[:space:]#\\@]+@[^[:space:]#\\@]+\.[^[:space:]#\\@]+$'; then
    log "ACME 通知邮箱「${acme_email}」不合法：请填写标准邮箱地址（不得含空白、# 或反斜杠）"
    exit 1
  fi
fi

# 校验用户名合法性（与 modules/users.nix 和 client-config.py 的 Nix 标识符规则一致）
if ! printf '%s\n' "$default_user" | grep -Eq '^[A-Za-z_][A-Za-z0-9_-]*$'; then
  log "主用户名「${default_user}」不合法：必须以字母或下划线开头，仅含字母、数字、下划线、连字符"
  exit 1
fi

# ── 3. 检查或生成 admin age 密钥 ──────────────────────────
if [ ! -s "$age_key" ]; then
  mkdir -p "$(dirname "$age_key")"
  age-keygen -o "$age_key" >/dev/null 2>&1
  chmod 600 "$age_key"
  log "已生成新的 admin age 私钥：${age_key}（权限 600）"
  log "⚠️  【重要】请立刻把 ${age_key} 备份到你的密码管理器（1Password / Bitwarden）！"
  log "    丢了它就再也解不开 secrets/*.sops.yaml。切勿把它提交进 git。"
else
  log "复用已有 admin age 私钥：${age_key}"
fi

admin_pub=$(awk '/^# public key: /{print $4; exit}' "$age_key")
if [ -z "$admin_pub" ] && command -v age-keygen >/dev/null 2>&1; then
  admin_pub=$(age-keygen -y "$age_key" 2>/dev/null || true)
fi
if ! printf '%s\n' "$admin_pub" | grep -Eq '^age1[0-9a-z]{58}$'; then
  log "无法从 ${age_key} 提取有效的 age 公钥"
  exit 1
fi
log "admin age 公钥：${admin_pub}"

# ── 4. 更新 fleet.yaml 并生成 fleet.json ──────────────────
python3 - "$base_domain" "$acme_email" "$default_user" <<'PY'
import datetime, re, sys
from pathlib import Path

domain, email, user = sys.argv[1:4]
p = Path("fleet.yaml")
text = p.read_text(encoding="utf-8")

def replace_site_field(src: str, key: str, val: str) -> str:
    yaml_val = '""' if val == "" else val
    pat = rf"^(  {re.escape(key)}:\s*)([^\s#]+|\"[^\"]*\"|'[^']*')(\s*(?:#.*)?)$"
    out, n = re.subn(pat, lambda m: f"{m.group(1)}{yaml_val}{m.group(3)}", src, count=1, flags=re.M)
    if n != 1:
        raise SystemExit(f"fleet.yaml 里找不到 site.{key}")
    return out

text = re.sub(r"^updated:\s*\S+", f"updated: {datetime.date.today().isoformat()}", text, count=1, flags=re.M)
text = replace_site_field(text, "base_domain", domain)
text = replace_site_field(text, "acme_email", email)
text = replace_site_field(text, "default_user", user)
p.write_text(text, encoding="utf-8")
PY
python3 scripts/fleet_yaml.py --write-json
log "已更新 fleet.yaml 并同步 fleet.json"

# ── 5. 同步 modules/users.nix 主用户名 ────────────────────
python3 - "$cur_user" "$default_user" <<'PY'
import re, sys
from pathlib import Path

old_u, new_u = sys.argv[1:3]
p = Path("modules/users.nix")
text = p.read_text(encoding="utf-8")
if old_u != new_u and not re.search(rf"^    {re.escape(new_u)}\s*=\s*\{{", text, re.M):
    new_text, n = re.subn(rf"^(    ){re.escape(old_u)}(\s*=\s*\{{)", rf"\g<1>{new_u}\g<2>", text, count=1, flags=re.M)
    if n == 1:
        p.write_text(new_text, encoding="utf-8")
        print(f"已将 modules/users.nix 主用户从 {old_u} 更新为 {new_u}", file=sys.stderr)
PY

# ── 6. 生成或更新 .sops.yaml ──────────────────────────────
if [ ! -f .sops.yaml ]; then
  sed "s/REPLACE_WITH_YOUR_ADMIN_AGE_PUBLIC_KEY/${admin_pub}/" .sops.yaml.example > .sops.yaml
  log "已从模板生成 .sops.yaml"
else
  python3 - "$admin_pub" <<'PY'
import re, sys
from pathlib import Path

pub = sys.argv[1]
p = Path(".sops.yaml")
text = p.read_text(encoding="utf-8")
m = re.search(r"^  - &admin\s+(\S+)$", text, re.M)
if m and m.group(1) != pub:
    if m.group(1).startswith("REPLACE_"):
        text = text[:m.start(1)] + pub + text[m.end(1):]
        p.write_text(text, encoding="utf-8")
        print("已替换 .sops.yaml 中的 admin 占位公钥", file=sys.stderr)
    else:
        print(f"⚠️  .sops.yaml 已有不同的 &admin 公钥（{m.group(1)}），保留未动", file=sys.stderr)
PY
fi

# ── 7. 生成或补齐 secrets/secrets.sops.yaml ───────────────
export SOPS_AGE_KEY_FILE="$age_key"
if [ -s secrets/secrets.sops.yaml ] && ! grep -q 'ENC\[' secrets/secrets.sops.yaml; then
  log "错误：secrets/secrets.sops.yaml 已存在但未加密！请先加密或删除后重试"
  exit 1
fi

sec_status=$(python3 - "$default_user" <<'PY'
import json
import os
import secrets
import string
import subprocess
import sys
import uuid
from pathlib import Path

user = sys.argv[1]
target = Path("secrets/secrets.sops.yaml")
alphabet = string.ascii_letters + string.digits


def new_creds() -> dict:
    def randpw(n: int = 32) -> str:
        return "".join(secrets.choice(alphabet) for _ in range(n))

    return {
        "vless_uuid": str(uuid.uuid4()),
        "hysteria2_password": randpw(),
        "tuic_uuid": str(uuid.uuid4()),
        "tuic_password": randpw(),
        "naive_password": randpw(),
    }


def encrypt_atomic(data: dict) -> None:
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
            text=True,
            capture_output=True,
            check=True,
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


if not target.exists() or target.stat().st_size == 0:
    encrypt_atomic({"users": {user: new_creds()}})
    print("created")
else:
    try:
        dec = subprocess.run(
            ["sops", "-d", "--output-type", "json", str(target)],
            text=True,
            capture_output=True,
            check=True,
        )
    except subprocess.CalledProcessError as e:
        raise SystemExit(f"sops 解密已有 {target} 失败：{(e.stderr or '').strip()}")
    data = json.loads(dec.stdout)
    if not isinstance(data, dict):
        data = {}
    users = data.get("users")
    if not isinstance(users, dict):
        users = {}
        data["users"] = users
    if user in users:
        print("unchanged")
    else:
        users[user] = new_creds()
        encrypt_atomic(data)
        print("merged")
PY
)
case "$sec_status" in
  created)
    log "已生成并加密 secrets/secrets.sops.yaml（主用户：${default_user}；明文未落盘、未打印）" ;;
  merged)
    log "已为 secrets/secrets.sops.yaml 合并新增用户 ${default_user} 的加密凭据（明文未落盘、未打印）" ;;
  unchanged)
    log "secrets/secrets.sops.yaml 已存在且包含用户 ${default_user} 的加密凭据，保留未动" ;;
  *)
    log "处理 secrets/secrets.sops.yaml 出现异常状态：${sec_status}"; exit 1 ;;
esac

log "初始化完成！"
log "下一步："
log "  1. 确认已备份 ${age_key} 到密码管理器"
log "  2. （可选，macOS 推荐）如需平时在终端直接运行 sops，可将下面一行加入 ~/.zshrc："
log "     export SOPS_AGE_KEY_FILE=\"${age_key}\""
log "  3. 接入第一台节点："
log "     ./scripts/add-host.sh node1 --ssh ubuntu@<VPS_IP> --key ~/.ssh/id_ed25519 --tag \"SG Node 1\""
