#!/usr/bin/env bash
#
# 把一台 Linux VPS 接入 fleet。幂等：已经做过的步骤会跳过，可以反复跑。
#
#   ./scripts/add-host.sh node1 --ssh ubuntu@203.0.113.10 --key ~/.ssh/id_ed25519 \
#       --tag "SG Node 1"
#
# 做的事：
#   1. 如 ~/.ssh/config 没有该别名，追加 Host <host> 配置并验证 SSH + 免密 sudo
#   2. 目标机装 Nix（复用了 deploy.sh --prepare-nix-only）
#   3. 从目标机 SSH host key 推导 age 公钥（本机装有 ssh-to-age 时优先本机推导，零依赖远端辅助机），
#      登记进 .sops.yaml（专属 secrets/hosts/<host> 规则 + 底部通用规则），跑 sops updatekeys
#   4. 生成本机 REALITY 私钥、Hysteria2 obfs 密码、向 auth.acme-dns.io 注册专属 acme-dns 账号，
#      加密写入 secrets/hosts/<host>.sops.yaml（仅 *admin 和 *<host> 可解），并核对 _acme-challenge CNAME
#   5. 生成 hosts-sm/<host>.nix（默认 stats.enable = false，秒级使用官方预编译 sing-box），
#      在 fleet.yaml 追加条目（status: pending）和 host_key，重新生成 fleet.json
#
# 机器重装后 host key 变化：加 --rekey 替换 .sops.yaml 公钥并更新 fleet.yaml 的 host_key。
# 私钥和密码全程只在内存/管道中处理，不落盘明文、不打印到终端。

set -euo pipefail

usage="用法: add-host.sh <host> [--ssh user@addr --key <私钥>] [--system <x86_64-linux|aarch64-linux>] [--tag 名称] [--domain 域名] [--handshake 域名] [--rekey]"
host="${1:?$usage}"; shift
ssh_target="" key="" system="" tag="" domain="" handshake="www.microsoft.com" rekey=0
while [ $# -gt 0 ]; do
  case "$1" in
    --ssh) ssh_target="${2:?--ssh 需要 user@addr}"; shift 2 ;;
    --key) key="${2:?--key 需要私钥路径}"; shift 2 ;;
    --system) system="${2:?--system 需要架构}"; shift 2 ;;
    --tag) tag="${2:?--tag 需要展示名}"; shift 2 ;;
    --domain) domain="${2:?--domain 需要域名}"; shift 2 ;;
    --handshake) handshake="${2:?--handshake 需要域名}"; shift 2 ;;
    --rekey) rekey=1; shift ;;
    -h|--help) echo "$usage"; exit 0 ;;
    *) echo "未知参数: $1（$usage）" >&2; exit 1 ;;
  esac
done

# 校验节点名（用于 Nix 属性名和 YAML anchor）
if ! printf '%s\n' "$host" | grep -Eq '^[A-Za-z][A-Za-z0-9_-]*$'; then
  echo "错误：主机名「${host}」不合法，只能包含字母、数字、连字符和下划线，且须以字母开头" >&2
  exit 1
fi

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

[ -f .sops.yaml ] || { log "缺少 .sops.yaml：请先运行 ./scripts/init.sh 初始化仓库"; exit 1; }
[ -s secrets/secrets.sops.yaml ] || { log "缺少 secrets/secrets.sops.yaml：请先运行 ./scripts/init.sh 初始化仓库"; exit 1; }
grep -q 'ENC\[' secrets/secrets.sops.yaml || { log "secrets/secrets.sops.yaml 未加密，拒绝继续"; exit 1; }

for c in sops jq openssl python3 curl; do
  command -v "$c" >/dev/null 2>&1 || { log "缺少 $c"; exit 1; }
done
if ! command -v sing-box >/dev/null 2>&1 && ! command -v docker >/dev/null 2>&1; then
  log "缺少 sing-box（或 docker），无法生成 REALITY 密钥对；macOS 可运行：brew install sing-box"
  exit 1
fi

base_domain=$(python3 scripts/fleet_yaml.py --site base_domain 2>/dev/null || true)
if [ -z "$domain" ]; then
  if [ -z "$base_domain" ] || [ "$base_domain" = "example.com" ]; then
    log "fleet.yaml 的 site.base_domain 仍是示例值或为空：请先跑 ./scripts/init.sh 或显式传 --domain"
    exit 1
  fi
  domain="${host}.${base_domain}"
fi
tag="${tag:-$host}"

# ── 1. SSH 别名与免密 sudo 检查 ──────────────────────────
if ! grep -qE "^Host ([^#]* )?${host}( |$)" "$HOME/.ssh/config" 2>/dev/null; then
  [ -n "$ssh_target" ] && [ -n "$key" ] || { log "$HOME/.ssh/config 里没有 ${host}，需要提供 --ssh user@addr 和 --key <私钥>"; exit 1; }
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  log "$HOME/.ssh/config 加别名 ${host} → ${ssh_target}"
  printf '\nHost %s\n    HostName %s\n    User %s\n    IdentityFile %s\n    IdentitiesOnly yes\n' \
    "$host" "${ssh_target#*@}" "${ssh_target%@*}" "$key" >> "$HOME/.ssh/config"
fi
ssh -n -o BatchMode=yes -o ConnectTimeout=20 "$host" 'sudo -n true' \
  || { log "连不上 ${host}，或没有免密 sudo（首次连接请先手工 ssh ${host} 确认指纹）"; exit 1; }

# 架构：没给就从目标机自动读取
if [ -z "$system" ]; then
  case "$(ssh -n "$host" uname -m)" in
    x86_64) system=x86_64-linux ;;
    aarch64) system=aarch64-linux ;;
    *) log "认不出架构，请用 --system 指定 x86_64-linux 或 aarch64-linux"; exit 1 ;;
  esac
fi

# ── 2. 目标机装 Nix ─────────────────────────────────────
"$REPO/scripts/deploy.sh" "$host" --prepare-nix-only

# ── 3. 从目标机 SSH host key 推导 age 公钥 ───────────────
# 优先用本机 ssh-to-age（不依赖远端大内存辅助机，682 MB 微型实例也能直接接入）；
# 本机没有时再看 AGE_HELPER / site.planner；最后内存足够时在目标机上 nix run。
hk_line=$(ssh -n "$host" 'cat /etc/ssh/ssh_host_ed25519_key.pub')
if command -v ssh-to-age >/dev/null 2>&1; then
  agekey=$(printf '%s\n' "$hk_line" | ssh-to-age)
else
  ram=$(python3 "$REPO/scripts/fleet_yaml.py" --get "$host" shape.ram_gb 2>/dev/null || true)
  if [ -z "$ram" ]; then
    ram=$(ssh -n "$host" "awk '/^MemTotal:/{printf \"%.2f\", \$2/1048576}' /proc/meminfo" 2>/dev/null || true)
  fi
  is_small=0
  if [ -n "$ram" ] && awk -v r="$ram" 'BEGIN { exit !(r + 0 > 0 && r + 0 < 1) }'; then
    is_small=1
  fi
  helper="${AGE_HELPER:-$(python3 "$REPO/scripts/fleet_yaml.py" --auto-planner 2>/dev/null || true)}"
  if [ "$is_small" = 1 ]; then
    if [ -n "$helper" ] && [ "$helper" != "$host" ]; then
      log "${host} 内存约 ${ram} GB，在辅助机 ${helper} 上推导 age 公钥"
      agekey=$(printf '%s\n' "$hk_line" \
        | ssh -o BatchMode=yes -o ConnectTimeout=15 "$helper" '. /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
          nix run nixpkgs#ssh-to-age 2>/dev/null') \
        || { log "在 ${helper} 上推导 age 公钥失败；建议本机安装 ssh-to-age（brew install ssh-to-age）"; exit 1; }
    else
      log "${host} 内存不足 1 GB（${ram} GB），且本机未安装 ssh-to-age、也没有可用辅助机"
      log "请先在本机安装 ssh-to-age（macOS: brew install ssh-to-age），或传 AGE_HELPER=<大内存节点>"
      exit 1
    fi
  else
    log "本机未安装 ssh-to-age，在 ${host} 上通过 nix run 推导 age 公钥"
    agekey=$(ssh -n "$host" '. /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
      nix run nixpkgs#ssh-to-age -- -i /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null')
  fi
fi

case "$agekey" in
  age1*) ;;
  *) log "推导 age 公钥失败（输出：${agekey}）"; exit 1 ;;
esac

python3 - "$host" "$agekey" "$rekey" <<'PY'
import re, sys
from pathlib import Path

h, k, rekey = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
p = Path(".sops.yaml")
s = p.read_text(encoding="utf-8")
orig = s

def ensure_own_rule(src: str) -> str:
    """这台机器专属的 secrets/hosts/<h>.sops.yaml 规则：仅 admin 和它自己，必须插在通用规则前面。"""
    own = f"  - path_regex: secrets/hosts/{h}\\.sops\\.ya?ml$"
    if own in src:
        return src
    g = src.find("  - path_regex: secrets/.*\\.sops\\.ya?ml$")
    if g < 0:
        raise SystemExit(".sops.yaml 缺少通用规则 secrets/.*\\.sops\\.ya?ml$，无法安全添加主机规则")
    print(f"  .sops.yaml 添加 {h} 专属规则（secrets/hosts/{h}.sops.yaml 仅 admin 和 {h} 可解）", file=sys.stderr)
    return src[:g] + own + "\n    key_groups:\n      - age:\n          - *admin\n          - *" + h + "\n" + src[g:]

m = re.search(rf"^  - &{re.escape(h)}\s+(age1\w+)$", s, re.M)
if m and m.group(1) == k:
    print(f"  .sops.yaml 已有 {h}（公钥一致）", file=sys.stderr)
elif m and not rekey:
    raise SystemExit(f"  .sops.yaml 里 {h} 的公钥和机器上的不一致（机器重装过？）；核对指纹后加 --rekey")
elif m:
    s = s[:m.start()] + f"  - &{h}  {k}" + s[m.end():]
    print(f"  .sops.yaml 替换 {h} 的公钥", file=sys.stderr)
else:
    anchors = list(re.finditer(r"^  - &[A-Za-z0-9_-]+\s+age1\w+$", s, re.M))
    if not anchors:
        raise SystemExit(".sops.yaml 里找不到任何 age 公钥锚点（请先运行 ./scripts/init.sh）")
    s = s[:anchors[-1].end()] + f"\n  - &{h}  {k}" + s[anchors[-1].end():]
    refs = list(re.finditer(r"^          - \*[A-Za-z0-9_-]+$", s, re.M))
    if not refs:
        raise SystemExit(".sops.yaml 里找不到通用规则的收件人引用")
    s = s[:refs[-1].end()] + f"\n          - *{h}" + s[refs[-1].end():]
    print(f"  .sops.yaml 登记 {h}", file=sys.stderr)

s = ensure_own_rule(s)
if s != orig:
    p.write_text(s, encoding="utf-8")
PY

sops updatekeys -y secrets/secrets.sops.yaml >/dev/null 2>&1
log "secrets/secrets.sops.yaml 已按 .sops.yaml 更新收件人"
if [ -f "secrets/hosts/${host}.sops.yaml" ]; then
  sops updatekeys -y "secrets/hosts/${host}.sops.yaml" >/dev/null 2>&1 \
    || { log "secrets/hosts/${host}.sops.yaml 更新收件人失败；修好后重跑 --rekey"; exit 1; }
  log "secrets/hosts/${host}.sops.yaml 已按 .sops.yaml 更新收件人（admin、${host}）"
fi

# ── 4. 主机专属密钥（REALITY + Hysteria2 obfs + acme-dns）──
pubkey="" sid=""
hf="secrets/hosts/${host}.sops.yaml"

seal() {
  local tmp="${hf}.tmp.$$"
  if sops -e --filename-override "$hf" --input-type json --output-type yaml /dev/stdin > "$tmp"; then
    mv "$tmp" "$hf"
  else
    rm -f "$tmp"
    log "加密 ${hf} 失败（请检查 .sops.yaml 中这台的规则或公钥）"
    exit 1
  fi
}

register_acmedns() {
  local reg
  reg=$(curl -sS -m 20 -X POST https://auth.acme-dns.io/register) \
    && printf '%s' "$reg" | jq -e 'has("username") and has("password") and has("subdomain") and has("fulldomain")' >/dev/null \
    || { log "向 auth.acme-dns.io 注册 acme-dns 账号失败，未写入任何密钥；稍后重跑即可"; exit 1; }
  printf '%s' "$reg"
}

gen_reality_keypair() {
  if command -v sing-box >/dev/null 2>&1; then
    sing-box generate reality-keypair
  else
    docker run --rm ghcr.io/sagernet/sing-box:v1.13.14 generate reality-keypair
  fi
}

if [ ! -s "$hf" ]; then
  reg=$(register_acmedns)
  kp=$(gen_reality_keypair)
  priv=$(awk '/PrivateKey/{print $2}' <<<"$kp" | tr -d '\r')
  pubkey=$(awk '/PublicKey/{print $2}' <<<"$kp" | tr -d '\r')
  obfs=$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 32)
  sid=$(openssl rand -hex 8)
  mkdir -p secrets/hosts
  printf '%s' "$reg" | jq -c --arg a "$priv" --arg b "$obfs" \
    '{reality_private_key: $a, hysteria2_obfs: $b,
      acmedns_username: .username, acmedns_password: .password, acmedns_subdomain: .subdomain}' | seal
  unset kp priv obfs reg
  log "已生成 ${host} 的 REALITY 私钥、Hysteria2 obfs 和 acme-dns 账号（${hf}）"
elif ! sops -d --extract '["acmedns_username"]' "$hf" >/dev/null 2>&1; then
  reg=$(register_acmedns)
  sops -d --output-type json "$hf" \
    | jq -c --argjson r "$(printf '%s' "$reg" | jq -c '{acmedns_username: .username, acmedns_password: .password, acmedns_subdomain: .subdomain}')" '. + $r' \
    | seal
  unset reg
  log "已为 ${host} 补上 acme-dns 账号（${hf}）"
else
  log "${hf} 已存在，不重新生成密钥"
fi

# 每次核对 _acme-challenge 的 CNAME（Hysteria2 证书依赖它）
sub=$(sops -d --extract '["acmedns_subdomain"]' "$hf")
want="${sub}.auth.acme-dns.io"; unset sub
if ! command -v dig >/dev/null 2>&1; then
  log "⚠️  本机没有 dig，请自行确认 DNS 记录（DNS Only / 灰云）：_acme-challenge.${domain}  CNAME  ${want}"
elif ! have=$(dig +short +time=3 +tries=1 CNAME "_acme-challenge.${domain}" @1.1.1.1 2>/dev/null); then
  log "⚠️  无法查询 _acme-challenge.${domain} 的 CNAME；它应指向 ${want}"
elif [ "${have%.}" = "$want" ]; then
  log "_acme-challenge.${domain} CNAME 已指向 ${want}"
else
  have="${have%.}"
  log "⚠️  请在你的 DNS 控制台新增/修改一条 CNAME（务必关闭代理 / 灰云 DNS Only）："
  log "    类型: CNAME   名称: _acme-challenge.${domain}   目标: ${want}"
  log "    当前查到：${have:-（无）}。配置完成后可重跑本脚本核对。"
fi

# ── 5. hosts-sm/<host>.nix 和 fleet.yaml ─────────────────
f="hosts-sm/${host}.nix"
if [ -f "$f" ]; then
  log "${f} 已存在，不覆盖"
  [ -z "$pubkey" ] || log "⚠️  新生成了密钥，请把 ${f} 的 realityPublicKey 改成 ${pubkey}、realityShortId 改成 ${sid}"
else
  [ -n "$pubkey" ] || { log "${hf} 已有密钥但没有 ${f}，公钥无从得知；确认未部署过可删掉 ${hf} 重跑"; exit 1; }
  os=$(ssh -n "$host" '. /etc/os-release; echo "$ID $PRETTY_NAME"')
  any_distro=""
  case "${os%% *}" in
    nixos|ubuntu|debian) ;;
    *) any_distro="  # system-manager 默认只允许 NixOS / Ubuntu / Debian；${os#* } 需显式放开
  system-manager.allowAnyDistro = true;
" ;;
  esac
  cat > "$f" <<EOF
{ ... }:

# ${tag} · ${system} · ${os#* }
# 由 scripts/add-host.sh 生成于 $(date +%F)。域名与上线状态在 fleet.yaml 维护。
{
${any_distro}  baxian.proxy = {
    enable = true;
    tag = "${tag}";

    protocols = {
      tuic = false;
      naive = false;
    };

    realityHandshake = "${handshake}";
    realityShortId = "${sid}";
    realityPublicKey = "${pubkey}";

    # 默认关闭按用户流量统计以直接命中官方预编译 sing-box 缓存（开启后会从源码编译）
    stats.enable = false;
  };
}
EOF
  log "已生成 ${f}"
fi

os_pretty=$(ssh -n "$host" '. /etc/os-release; echo "$PRETTY_NAME"')
ram_gb=$(ssh -n "$host" "awk '/^MemTotal:/{printf \"%.2f\", \$2/1048576}' /proc/meminfo" 2>/dev/null || echo "")
cpu_n=$(ssh -n "$host" "nproc" 2>/dev/null || echo "")
disk_gb=$(ssh -n "$host" "df -BG / | awk 'NR==2{sub(\"G\",\"\",\$2); print \$2}'" 2>/dev/null || echo "")

added=$(python3 - "$host" "$system" "$domain" "$os_pretty" "$ram_gb" "$cpu_n" "$disk_gb" <<'PY'
import datetime, re, sys
from pathlib import Path

h, sysname, domain, os_pretty, ram_gb, cpu_n, disk_gb = sys.argv[1:8]
p = Path("fleet.yaml")
s = p.read_text(encoding="utf-8")
if re.search(rf"^  - name: {re.escape(h)}$", s, re.M):
    print("exists")
    sys.exit(0)

arch = sysname.split("-")[0]
shape_lines = [f"      arch: {arch}"]
if cpu_n.isdigit():
    shape_lines.append(f"      cpu: {cpu_n}")
if re.fullmatch(r"\d+(\.\d+)?", ram_gb):
    shape_lines.append(f"      ram_gb: {ram_gb}")
if disk_gb.isdigit():
    shape_lines.append(f"      disk_gb: {disk_gb}")

entry = (
    f"  - name: {h}\n"
    f"    domain: {domain}\n"
    f"    ip: null\n"
    f"    provider: null\n"
    f"    account: null\n"
    f"    region: null\n"
    f"    shape:\n"
    + "\n".join(shape_lines) + "\n"
    f"    os: {os_pretty}\n"
    f"    stack: system-manager\n"
    f"    status: pending\n"
    f"    ssh: {h}\n"
    f"    host_key: \"\"\n"
    f"    protocols: [REALITY, Hysteria2]\n"
    f"    services: []\n"
    f"    stats: false\n"
    f"    note: 由 scripts/add-host.sh 生成于 {datetime.date.today().isoformat()}\n\n"
)

# 兼容初始模板里的 `hosts: []`
if re.search(r"^hosts:\s*\[\]\s*$", s, re.M):
    s = re.sub(r"^hosts:\s*\[\]\s*$", "hosts:\n" + entry.rstrip("\n"), s, count=1, flags=re.M)
else:
    m = re.search(r"^  # ── 待重建", s, re.M) or re.search(r"^  # ── 已下线", s, re.M)
    s = s[:m.start()] + entry + s[m.start():] if m else s.rstrip("\n") + "\n\n" + entry

p.write_text(s, encoding="utf-8")
print("added")
PY
)
[ "$added" = added ] && log "fleet.yaml 已追加 ${host}（status: pending）"

# ── 6. 写入 host_key（供可选仪表盘验签）──────────────────
hk=$(printf '%s\n' "$hk_line" | cut -d" " -f1,2)
fleet_changed=$(python3 - "$host" "$hk" <<'PY'
import re, sys
from pathlib import Path

h, hk = sys.argv[1], sys.argv[2]
p = Path("fleet.yaml")
s = p.read_text(encoding="utf-8")
m = re.search(rf"^  - name: {re.escape(h)}\n(?:(?!^  - ).*\n?)*", s, re.M)
if not m:
    print("nohost"); sys.exit(0)
block = m.group(0)
k = re.search(r'^(    host_key: )"([^"]*)"', block, re.M)
if not k:
    print("nokey"); sys.exit(0)
if k.group(2) == hk:
    print("same"); sys.exit(0)
nb = block[:k.start(2)] + hk + block[k.end(2):]
p.write_text(s[:m.start()] + nb + s[m.end():], encoding="utf-8")
print("updated")
PY
)
case "$fleet_changed" in
  updated) log "fleet.yaml 里 ${host} 的 host_key 已更新" ;;
  same) ;;
  *) log "⚠️  fleet.yaml 里没有 ${host} 的 host_key 字段（${fleet_changed}），可手工补上：${hk}" ;;
esac

python3 scripts/fleet_yaml.py --write-json
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git add .sops.yaml secrets/secrets.sops.yaml "secrets/hosts/${host}.sops.yaml" "$f" fleet.yaml fleet.json
fi
log "完成。请先配置 DNS（A 记录 + _acme-challenge CNAME）并提交 git，然后运行："
log "  ./scripts/deploy.sh ${host} --build"
log "  ./scripts/deploy.sh ${host}"
