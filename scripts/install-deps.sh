#!/usr/bin/env bash
#
# 检查并自动安装 baxian 本机依赖工具（macOS / Linux / WSL2 Ubuntu）。
#
#   ./scripts/install-deps.sh --check              只读检查缺失工具（退出码 0=齐备，2=缺失，1=出错）
#   ./scripts/install-deps.sh --dry-run            只打印安装计划，不改动系统
#   ./scripts/install-deps.sh                      打印安装计划，交互确认后安装
#   ./scripts/install-deps.sh --yes                非交互直接安装（供 AI 获用户同意后或 CI 调用）
#   ./scripts/install-deps.sh --ip-only            无域名纯 IP 模式（不强求 dig / dnsutils）
#   ./scripts/install-deps.sh --bin-dir ~/.local/bin   指定 Linux 二进制安装目录（默认 ~/.local/bin）
#
# 安全约定：
#   - macOS 使用 Homebrew（不自动 curl | bash 安装 Homebrew）
#   - Linux / WSL2 通过包管理器装系统基础包，并从 GitHub Releases 下载固定版本 sops / sing-box，
#     全程 HTTPS + 内置固定 SHA256 校验通过后才原子安装到 --bin-dir（默认非 root 的 ~/.local/bin）
#   - 不静默修改 ~/.bashrc 或 ~/.zshrc；如 --bin-dir 不在 PATH 中仅打印一行导出提示

set -euo pipefail
umask 077

SOPS_VERSION="3.9.4"
SOPS_SHA256_AMD64="5488e32bc471de7982ad895dd054bbab3ab91c417a118426134551e9626e4e85"
SOPS_SHA256_ARM64="16564c6b181d88505d9e0dfef62771894293d85cde5884d9b1a843859eee174b"

SINGBOX_VERSION="1.13.19"
SINGBOX_SHA256_AMD64="ef88a9e577d474210867bd708933d042e9b70106529df2656182c9db90106aa1"
SINGBOX_SHA256_ARM64="7fe3597a95a3c5ad67477b1d7653b9ce097e0be7c676758eba1fcf558f353d57"

usage="用法: install-deps.sh [--check] [--dry-run] [--yes] [--ip-only|--no-domain] [--bin-dir <目录>] [-h|--help]"
mode="install"
yes=0
ip_only=0
bin_dir="${HOME}/.local/bin"

while [ $# -gt 0 ]; do
  case "$1" in
    --check) mode="check"; shift ;;
    --dry-run) mode="dry-run"; shift ;;
    -y|--yes) yes=1; shift ;;
    --ip-only|--no-domain) ip_only=1; shift ;;
    --bin-dir|--prefix)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "错误：$1 需要目录路径" >&2; exit 1; }
      bin_dir="$2"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "未知参数: $1（$usage）" >&2; exit 1 ;;
  esac
done

case "$bin_dir" in
  *$'\n'*|*$'\r'*) echo "错误：--bin-dir 不得包含换行字符" >&2; exit 1 ;;
esac
while [ "$bin_dir" != "/" ] && [ "${bin_dir%/}" != "$bin_dir" ]; do
  bin_dir="${bin_dir%/}"
done

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

os_name=$(uname -s)
arch_raw=$(uname -m)
arch=""
case "$arch_raw" in
  x86_64|amd64) arch="amd64" ;;
  aarch64|arm64) arch="arm64" ;;
  *) arch="unsupported" ;;
esac

is_wsl=0
if [ "$os_name" = "Linux" ] && [ -r /proc/version ] && grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
  is_wsl=1
fi

brew_bin=""
brew_dir=""
if [ "$os_name" = "Darwin" ]; then
  if command -v brew >/dev/null 2>&1; then
    brew_bin=$(command -v brew)
  elif [ -x /opt/homebrew/bin/brew ]; then
    brew_bin=/opt/homebrew/bin/brew
  elif [ -x /usr/local/bin/brew ]; then
    brew_bin=/usr/local/bin/brew
  fi
  [ -n "$brew_bin" ] && brew_dir="$(dirname "$brew_bin")"
fi

# 检查工具是否可用（先查 PATH，再查 bin_dir，最后查 macOS Homebrew 兜底目录）
find_tool() {
  local t="$1"
  if command -v "$t" >/dev/null 2>&1; then
    command -v "$t"
    return 0
  fi
  if [ -x "${bin_dir}/${t}" ]; then
    printf '%s\n' "${bin_dir}/${t}"
    return 0
  fi
  if [ -n "$brew_dir" ] && [ -x "${brew_dir}/${t}" ]; then
    printf '%s\n' "${brew_dir}/${t}"
    return 0
  fi
  return 1
}

required_tools=(sops age-keygen jq sing-box rsync curl openssl python3 git ssh)
if [ "$ip_only" = 0 ]; then
  required_tools+=(dig)
fi

missing_tools=()
in_bindir_only=()
in_brewdir_only=()
for t in "${required_tools[@]}"; do
  if command -v "$t" >/dev/null 2>&1; then
    :
  elif [ -x "${bin_dir}/${t}" ]; then
    in_bindir_only+=("$t")
  elif [ -n "$brew_dir" ] && [ -x "${brew_dir}/${t}" ]; then
    in_brewdir_only+=("$t")
  else
    missing_tools+=("$t")
  fi
done

print_status() {
  local wsl_tag=""
  [ "$is_wsl" = 1 ] && wsl_tag=", WSL2"
  echo "系统：${os_name} (${arch_raw}${wsl_tag})"
  for t in "${required_tools[@]}"; do
    local p=""
    if p=$(command -v "$t" 2>/dev/null); then
      printf '  ✅ %-12s %s\n' "$t" "$p"
    elif [ -x "${bin_dir}/${t}" ]; then
      printf '  ⚠️  %-12s %s（不在当前 PATH 中）\n' "$t" "${bin_dir}/${t}"
    elif [ -n "$brew_dir" ] && [ -x "${brew_dir}/${t}" ]; then
      printf '  ⚠️  %-12s %s（不在当前 PATH 中）\n' "$t" "${brew_dir}/${t}"
    else
      printf '  ❌ %-12s 未安装\n' "$t"
    fi
  done
}

if [ "$mode" = "check" ]; then
  print_status
  if [ ${#in_bindir_only[@]} -gt 0 ]; then
    echo "提示：以下工具已装在 ${bin_dir}，请将它加入 PATH：export PATH=\"${bin_dir}:\$PATH\"" >&2
  fi
  if [ ${#in_brewdir_only[@]} -gt 0 ]; then
    echo "提示：Homebrew 工具已装在 ${brew_dir}，请先运行：eval \"\$(\"${brew_bin}\" shellenv)\"" >&2
  fi
  if [ ${#missing_tools[@]} -gt 0 ]; then
    echo "缺失工具：${missing_tools[*]}" >&2
    exit 2
  fi
  exit 0
fi

if [ ${#missing_tools[@]} -eq 0 ]; then
  log "所有必需工具均已安装，无需改动。"
  if [ ${#in_bindir_only[@]} -gt 0 ]; then
    log "提示：部分工具位于 ${bin_dir} 且未在当前 PATH 中，可运行：export PATH=\"${bin_dir}:\$PATH\""
  fi
  if [ ${#in_brewdir_only[@]} -gt 0 ]; then
    log "提示：部分 Homebrew 工具位于 ${brew_dir} 且未在当前 PATH 中，可运行：eval \"\$(\"${brew_bin}\" shellenv)\""
  fi
  exit 0
fi

# 拒绝原生 Windows (Git Bash / MSYS / Cygwin)
case "$os_name" in
  Darwin|Linux) ;;
  *)
    echo "不支持当前系统（${os_name}）。Windows 请使用 WSL2 Ubuntu 后再运行本脚本。" >&2
    exit 1 ;;
esac

if [ "$os_name" = "Linux" ] && [ "$arch" = "unsupported" ]; then
  echo "不支持当前 Linux CPU 架构（${arch_raw}），仅支持 x86_64/amd64 与 aarch64/arm64。" >&2
  exit 1
fi

sha256_file() {
  local f="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$f" | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$f" | awk '{print tolower($NF)}'
  else
    echo "错误：找不到 sha256sum / shasum / openssl，无法校验下载文件 SHA256" >&2
    return 1
  fi
}

# ── 构建安装计划 ───────────────────────────────────────────
brew_pkgs=()
sys_pkgs=()
need_sops=0
need_singbox=0
pkg_mgr=""

if [ "$os_name" = "Darwin" ]; then
  for t in "${missing_tools[@]}"; do
    case "$t" in
      sops) brew_pkgs+=(sops) ;;
      age-keygen) brew_pkgs+=(age) ;;
      jq) brew_pkgs+=(jq) ;;
      sing-box) brew_pkgs+=(sing-box) ;;
      rsync) brew_pkgs+=(rsync) ;;
      dig) brew_pkgs+=(bind) ;;
      curl) brew_pkgs+=(curl) ;;
      openssl) brew_pkgs+=(openssl) ;;
      python3) brew_pkgs+=(python3) ;;
      git) brew_pkgs+=(git) ;;
      ssh) brew_pkgs+=(openssh) ;;
    esac
  done
else
  if command -v apt-get >/dev/null 2>&1; then
    pkg_mgr="apt"
  elif command -v dnf >/dev/null 2>&1; then
    pkg_mgr="dnf"
  elif command -v yum >/dev/null 2>&1; then
    pkg_mgr="yum"
  elif command -v pacman >/dev/null 2>&1; then
    pkg_mgr="pacman"
  elif command -v apk >/dev/null 2>&1; then
    pkg_mgr="apk"
  fi
  for t in "${missing_tools[@]}"; do
    case "$t" in
      sops) need_sops=1 ;;
      sing-box) need_singbox=1 ;;
      age-keygen) sys_pkgs+=(age) ;;
      jq) sys_pkgs+=(jq) ;;
      rsync) sys_pkgs+=(rsync) ;;
      curl) sys_pkgs+=(curl ca-certificates) ;;
      openssl) sys_pkgs+=(openssl) ;;
      python3) sys_pkgs+=(python3) ;;
      git) sys_pkgs+=(git) ;;
      ssh)
        case "$pkg_mgr" in
          apt) sys_pkgs+=(openssh-client) ;;
          dnf|yum) sys_pkgs+=(openssh-clients) ;;
          *) sys_pkgs+=(openssh) ;;
        esac ;;
      dig)
        case "$pkg_mgr" in
          apt) sys_pkgs+=(dnsutils) ;;
          dnf|yum) sys_pkgs+=(bind-utils) ;;
          apk) sys_pkgs+=(bind-tools) ;;
          pacman) sys_pkgs+=(bind) ;;
          *) sys_pkgs+=(dnsutils) ;;
        esac ;;
    esac
  done
  if [ "$need_singbox" = 1 ] && ! command -v tar >/dev/null 2>&1; then
    sys_pkgs+=(tar)
  fi
fi

sops_url="https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.${arch}"
sb_url="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/sing-box-${SINGBOX_VERSION}-linux-${arch}.tar.gz"
sops_sha="$SOPS_SHA256_AMD64"
sb_sha="$SINGBOX_SHA256_AMD64"
if [ "$arch" = "arm64" ]; then
  sops_sha="$SOPS_SHA256_ARM64"
  sb_sha="$SINGBOX_SHA256_ARM64"
fi

echo "将安装以下缺失工具（${os_name} / ${arch_raw}）："
if [ "$os_name" = "Darwin" ]; then
  if [ -n "$brew_bin" ]; then
    echo "  Homebrew：${brew_bin} install ${brew_pkgs[*]}"
  else
    echo "  未检测到 Homebrew（https://brew.sh），需先安装 Homebrew（或使用 nix develop）。"
  fi
else
  if [ ${#sys_pkgs[@]} -gt 0 ]; then
    case "$pkg_mgr" in
      apt) echo "  系统包：sudo apt-get update && sudo apt-get install -y ${sys_pkgs[*]}" ;;
      dnf|yum) echo "  系统包：sudo ${pkg_mgr} install -y ${sys_pkgs[*]}" ;;
      pacman) echo "  系统包：sudo pacman -S --needed --noconfirm ${sys_pkgs[*]}" ;;
      apk) echo "  系统包：sudo apk add --no-cache ${sys_pkgs[*]}" ;;
      *) echo "  系统包（未识别包管理器，请手动安装）：${sys_pkgs[*]}" ;;
    esac
  fi
  if [ "$need_sops" = 1 ]; then
    echo "  sops v${SOPS_VERSION}：${sops_url} -> ${bin_dir}/sops（SHA256 校验）"
  fi
  if [ "$need_singbox" = 1 ]; then
    echo "  sing-box v${SINGBOX_VERSION}：${sb_url} -> ${bin_dir}/sing-box（SHA256 校验）"
  fi
fi

if [ "$mode" = "dry-run" ]; then
  exit 0
fi

if [ "$yes" != 1 ]; then
  if [ ! -t 0 ]; then
    echo "错误：非交互终端下未传 --yes，已拒绝自动安装（请确认计划后加 --yes 运行）" >&2
    exit 1
  fi
  read -r -p "确认按以上计划安装？[y/N]: " ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) echo "已取消安装。" >&2; exit 1 ;;
  esac
fi

# ── 执行安装 ───────────────────────────────────────────────
if [ "$os_name" = "Darwin" ]; then
  if [ -z "$brew_bin" ]; then
    echo "错误：未检测到 Homebrew。请先访问 https://brew.sh 安装 Homebrew（或使用 nix develop），再重跑本脚本。" >&2
    exit 1
  fi
  log "运行：${brew_bin} install ${brew_pkgs[*]}"
  "$brew_bin" install "${brew_pkgs[@]}"
else
  if [ ${#sys_pkgs[@]} -gt 0 ]; then
    sudo_prefix=()
    if [ "$(id -u)" != "0" ]; then
      if command -v sudo >/dev/null 2>&1; then
        sudo_prefix=(sudo)
      else
        echo "错误：需要 root 或 sudo 安装系统包：${sys_pkgs[*]}" >&2
        exit 1
      fi
    fi
    case "$pkg_mgr" in
      apt)
        "${sudo_prefix[@]+"${sudo_prefix[@]}"}" apt-get update -qq
        "${sudo_prefix[@]+"${sudo_prefix[@]}"}" env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${sys_pkgs[@]}" ;;
      dnf|yum)
        "${sudo_prefix[@]+"${sudo_prefix[@]}"}" "$pkg_mgr" install -y "${sys_pkgs[@]}" ;;
      pacman)
        "${sudo_prefix[@]+"${sudo_prefix[@]}"}" pacman -S --needed --noconfirm "${sys_pkgs[@]}" ;;
      apk)
        "${sudo_prefix[@]+"${sudo_prefix[@]}"}" apk add --no-cache "${sys_pkgs[@]}" ;;
      *)
        echo "错误：无法识别系统包管理器，请手动安装：${sys_pkgs[*]}" >&2
        exit 1 ;;
    esac
  fi

  if [ "$need_sops" = 1 ] || [ "$need_singbox" = 1 ]; then
    command -v curl >/dev/null 2>&1 || { echo "错误：缺少 curl，无法下载二进制" >&2; exit 1; }
    mkdir -p "$bin_dir"
    tmp=$(mktemp -d)
    sops_tmp=""
    sb_tmp=""
    trap 'rm -rf "$tmp" ${sops_tmp:+"$sops_tmp"} ${sb_tmp:+"$sb_tmp"}' EXIT

    if [ "$need_sops" = 1 ]; then
      log "下载 sops v${SOPS_VERSION} (${arch})…"
      curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 120 \
        "$sops_url" -o "$tmp/sops"
      got=$(sha256_file "$tmp/sops")
      if [ "$got" != "$sops_sha" ]; then
        echo "错误：sops SHA256 校验失败！期望 ${sops_sha}，实际 ${got}" >&2
        exit 1
      fi
      sops_tmp=$(mktemp "${bin_dir}/.sops.tmp.XXXXXX")
      cp "$tmp/sops" "$sops_tmp"
      chmod 0755 "$sops_tmp"
      mv -f "$sops_tmp" "${bin_dir}/sops"
      sops_tmp=""
      "${bin_dir}/sops" --version >/dev/null
      log "已安装 ${bin_dir}/sops（SHA256 校验通过）"
    fi

    if [ "$need_singbox" = 1 ]; then
      command -v tar >/dev/null 2>&1 || { echo "错误：缺少 tar，无法解压 sing-box" >&2; exit 1; }
      log "下载 sing-box v${SINGBOX_VERSION} (${arch})…"
      curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 120 \
        "$sb_url" -o "$tmp/sing-box.tar.gz"
      got=$(sha256_file "$tmp/sing-box.tar.gz")
      if [ "$got" != "$sb_sha" ]; then
        echo "错误：sing-box SHA256 校验失败！期望 ${sb_sha}，实际 ${got}" >&2
        exit 1
      fi
      member="sing-box-${SINGBOX_VERSION}-linux-${arch}/sing-box"
      mkdir -p "$tmp/extract"
      tar_extra=()
      tar_help=$(tar --help 2>&1 || true)
      case "$tar_help" in
        *--no-same-owner*) tar_extra+=(--no-same-owner --no-same-permissions) ;;
      esac
      tar -xzf "$tmp/sing-box.tar.gz" -C "$tmp/extract" "${tar_extra[@]+"${tar_extra[@]}"}" "$member"
      sb_tmp=$(mktemp "${bin_dir}/.sing-box.tmp.XXXXXX")
      cp "$tmp/extract/${member}" "$sb_tmp"
      chmod 0755 "$sb_tmp"
      mv -f "$sb_tmp" "${bin_dir}/sing-box"
      sb_tmp=""
      "${bin_dir}/sing-box" version >/dev/null
      log "已安装 ${bin_dir}/sing-box（SHA256 校验通过）"
    fi
  fi
fi

# ── 安装后复核 ─────────────────────────────────────────────
still_missing=()
for t in "${required_tools[@]}"; do
  find_tool "$t" >/dev/null 2>&1 || still_missing+=("$t")
done
if [ ${#still_missing[@]} -gt 0 ]; then
  echo "错误：安装结束后仍缺少：${still_missing[*]}" >&2
  exit 1
fi

log "所有必需工具已就绪！"
if [ "$os_name" = "Darwin" ] && [ -n "$brew_dir" ]; then
  case ":${PATH}:" in
    *":${brew_dir}:"*) ;;
    *)
      echo "提示：Homebrew 目录 ${brew_dir} 尚未在当前 PATH 中，可先运行：" >&2
      echo "  eval \"\$(\"${brew_bin}\" shellenv)\"" >&2 ;;
  esac
elif [ "$os_name" = "Linux" ] && { [ "$need_sops" = 1 ] || [ "$need_singbox" = 1 ]; }; then
  case ":${PATH}:" in
    *":${bin_dir}:"*) ;;
    *)
      echo "提示：${bin_dir} 尚未在当前 PATH 中，可先运行（并按需写入 ~/.bashrc / ~/.zshrc）：" >&2
      echo "  export PATH=\"${bin_dir}:\$PATH\"" >&2 ;;
  esac
fi
