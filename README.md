# baxian

[中文](#中文) | [English](#english)

> **用一台普通海外云服务器，15 分钟搭一个只属于你自己的稳定代理。**
> 不需要懂 Linux 运维、Nix 或各种网络术语——复制下面一句话发给 AI 助手（Claude Code / Codex / Antigravity），它会一步步带你搞定。
>
> **Turn one affordable overseas cloud server into your own private, reliable proxy in ~15 minutes.**
> No Linux ops or networking background needed—just paste one prompt into Claude Code, Codex, or Antigravity, and the AI walks you through every step.

---

<a id="中文"></a>
## 中文

### 1. 你只需要准备一样东西（域名可选）

1. **必填：一台海外云服务器（VPS）**：最普通的 1 核 1G 内存就够用（推荐 Ubuntu 或 Debian，Oracle Linux 也支持），需支持 **SSH 密钥登录**与**免密 `sudo`**（一般云厂商默认账号都已配好，Debian `root` 缺 `sudo` 或非 root 需密码时排查手册有 1 行命令搞定）。
2. **可选：一个自己的域名（没有也能直接搭！）**：
   - **没有域名（推荐小白起步）**：直接走 **IP 直连模式（VLESS + REALITY）**，零域名、零 DNS 解析、只需放行 1 个端口（`TCP 443`），买好 VPS 就能直接用；日后买了域名随时可以无痛升级开启 Hysteria2。
   - **有自己的域名**（任意域名商买的，或支持 CNAME 的免费域名如 [deSEC](https://desec.io/) `*.dedyn.io`）：自动同时开启 **VLESS + REALITY + Hysteria2** 双协议，多一条针对弱网和移动网络优化的备用线路。

> **零门槛起步**：不需要懂 Nix，不需要折腾 Cloudflare 账号，**本机需要的免费小工具 AI 也会自动检查并经你确认后通过 `./scripts/install-deps.sh` 一键装好**（macOS 走 Homebrew，Linux / Windows WSL2 Ubuntu 通过系统包管理器 + SHA256 校验安装）。全程在你自己电脑上操作（首次部署约需 15–20 分钟，其中在 1G VPS 上首次搭建需等几分钟），搭完就能直接在手机和电脑上用。

---

### 2. 怎么开始？（复制一句话发给 AI）

#### 还没下载代码：直接复制这句话发给 AI（最省事）

直接复制下面这段话发给 Claude Code / Codex / Antigravity：

```text
帮我用 https://github.com/richardzone/baxian 搭建一台属于我自己的代理节点：
1. 先把它 git clone 到本地一个新目录（例如 ~/my-baxian），进入该目录，把上游远端改成只读（git remote rename origin upstream && git remote set-url --push upstream DISABLED）；
2. 直接读取该目录下的 AGENTS.md 和 skills/baxian-setup/SKILL.md，后续所有命令都在该目录内执行；
3. 先帮我检查本机缺什么工具，有缺失的话经我确认后用 ./scripts/install-deps.sh 自动装好；
4. 默认按单节点流程一步步带我完成，先问我有没有域名（没有就直接走无域名 IP 直连模式），用大白话沟通，只问我最少的必填信息，不要提前问多节点或 Cloudflare 扩展；
5. 遇到需要我备份钥匙、加域名解析（如使用域名）、开云服务器端口或部署到服务器时，停下来讲清楚怎么点、等我确认再继续。
```

AI 会自动帮你装好本机依赖并把繁琐的命令都跑完；碰到需要你自己动手的地方（比如备份主钥匙、放行端口，或有域名时加 2 条解析记录），它会**停下来用大白话告诉你怎么点**，绝不乱动你的服务器。

#### 搭完之后：打开 `~/my-baxian`，平时一句话就能管

仓库内置了 4 个 AI 小助手（Claude Code、Codex、Antigravity 打开目录都会自动发现 Skills；Cursor 会读取 `AGENTS.md`），以后需要啥直接说人话就行：

| 想做什么 | 直接这样跟 AI 说（或输入指令） |
|---|---|
| **从零搭节点** | 「帮我搭一台代理节点」或 `/baxian-setup` |
| **给家人朋友开账号 / 导出配置** | 「给朋友开个独立账号」/「停用某个账号」/ `/baxian-users` |
| **连不上排查 / 升级 / 加新服务器** | 「连不上帮我查一下」/「给服务器打安全补丁」/「再加一台节点」/ `/baxian-ops` |
| **手机一键自动更新订阅 / 看在线面板** | 「帮我配个 Cloudflare 自动订阅链接」或 `/baxian-cloudflare` |

---

### 3. 搭好之后怎么用？

部署完成并测通后，AI 会在你电脑的 `build/<你的名字>/` 里生成现成配置——**不用配 Cloudflare，直接导入手机和电脑就能用**（`clash.yaml` 和 `sing-box.json` 都已自带国内网站自动直连分流）：

| 设备 | 推荐免费/常用软件 | 导入哪个文件 | 怎么打开开关 |
|---|---|---|---|
| **iPhone / iPad** | **Shadowrocket（小火箭）**（付费，需非国区 Apple ID）<br>免费替代：**Karing** / 官方 **sing-box**（`>= 1.12`） | 小火箭：复制 `links.txt` 里的链接<br>Karing / sing-box：导入 `sing-box.json` | 选中节点后打开顶部总开关（小火箭保持默认「配置」模式即可国内直连） |
| **Android** | **FlClash**（推荐，官方 GitHub 下载）<br>或 **Karing** / 官方 **sing-box**（`>= 1.12`） | FlClash：导入 `clash.yaml`<br>Karing / sing-box：导入 `sing-box.json` | 点「配置」选本地文件导入并选中 → 回到首页点启动开关 |
| **Mac / Windows** | **Clash Verge Rev** 或 **FlClash**（官方 GitHub 下载）<br>备选：**Karing** / 官方 **sing-box**（`>= 1.12`） | 导入 `clash.yaml`（本地导入；Clash Verge 也可直接拖入）<br>Karing / sing-box：导入 `sing-box.json` | 点中配置生效 → 打开 **「系统代理（System Proxy）」**（FlClash 同步点启动；按需开 TUN） |

- **想要自动更新的「订阅链接」（可选）**：以后加节点或升级双协议不想手动重导，随时跟 AI 说「帮我配个 Cloudflare 自动订阅链接」（`/baxian-cloudflare`），它会帮你生成各客户端通用的 HTTPS 订阅地址。
- 详细一步步操作（软件去哪下、怎么安全传到手机、怎么确认连上了、3 个常见小坑）请看 **[客户端安装与导入指南](skills/baxian-setup/references/client-setup.md)**。

> **记得备份钥匙**：你的密钥和配置文件都只保存在你自己的电脑和服务器上。建议把主钥匙 `~/.config/sops/age/keys.txt` 和 SSH 私钥一起存进密码管理器；日后也可以按需把本地配置目录备份到加密网盘或私人 Git 备份中。

---

### 4. 为什么用它，而不是网上随便找的一键脚本？

- **更稳、更抗干扰**：无域名即可跑伪装成正常访问大网站的 `VLESS + REALITY`；配上域名还能再开一条针对弱网和高丢包优化的 `Hysteria2`，手机出门切流量也流畅。
- **不把密码明文到处留**：所有密码全部自动加密保存；即使每台服务器，也只能解开属于自己的那一份密钥。
- **不弄脏你的服务器**：不会重装系统，不会乱改你服务器上已有的程序；万一哪天改坏了，随时可以一键退回上一个正常版本。
- **从小用到大不折腾**：一个人一台服务器直接够用；以后想给朋友开独立账号（随时单独收回）、加第 2 台服务器、或者做个状态监控页，随时喊 AI 加上即可。

---

### 5. 进阶与技术细节（按需点开，新手可跳过）

<details>
<summary><b>不想用 AI？点这里看纯手动操作步骤（7 步）</b></summary>

```bash
# 0. 下载到本地并把模板远端改为只读 upstream，并一键安装本机依赖工具
git clone https://github.com/richardzone/baxian my-baxian && cd my-baxian
git remote rename origin upstream
git remote set-url --push upstream DISABLED
./scripts/install-deps.sh

# 1. 初始化仓库和加密钥匙（二选一：无域名纯 IP 起步，或带域名双协议）
./scripts/init.sh --no-domain --user alice                                         # 无域名 IP 直连（仅 REALITY）
# ./scripts/init.sh --domain yourdomain.com --email you@yourdomain.com --user alice # 有域名双协议（REALITY + Hysteria2）
# ⚠️ 请立刻把 ~/.config/sops/age/keys.txt 和你的 SSH 私钥备份到密码管理器（如 1Password / Bitwarden）

# 2. 首次连一次 VPS 信任指纹并确认免密 sudo，再接入云服务器
ssh -i ~/.ssh/id_ed25519 ubuntu@203.0.113.10 'sudo -n true'
./scripts/add-host.sh node1 --ssh ubuntu@203.0.113.10 --key ~/.ssh/id_ed25519 --tag "SG Node 1"

# 3. 放行云安全组端口（无域名只开 TCP 443，无需 DNS）：
#    - 无域名纯 IP 模式：仅放行 TCP 443
#    - 有域名双协议模式：额外放行 UDP 30000-30030，并在域名后台加 2 条灰云（DNS Only）解析：
#        A      node1.yourdomain.com                 -> <服务器公网IP>
#        CNAME  _acme-challenge.node1.yourdomain.com -> <脚本提示的地址>.auth.acme-dns.io

# 4. 本地自检、暂存并保存记录
./scripts/check-all.sh
git add .sops.yaml fleet.yaml fleet.json modules/users.nix hosts-sm/ secrets/
git commit -m "chore: init site and add node1"

# 5. 构建并部署到服务器
./scripts/deploy.sh node1 --build
./scripts/deploy.sh node1

# 6. 自动连通性测试（确认代理真的通了；纯 IP 模式自动只测 REALITY）
./scripts/smoke-test.sh node1

# 7. 把 fleet.yaml 里 node1 的 status 改成 live，同步提交并生成客户端文件
python3 scripts/fleet_yaml.py --write-json
git add fleet.yaml fleet.json && git commit -m "chore: mark node1 live"
./scripts/client-config.py
# 去 build/<你的名字>/ 拿文件导入客户端即可

# 日后从纯 IP 升级为域名 + Hysteria2（随时可用，保留原 REALITY 密钥、旧客户端无需重配）：
#   ./scripts/init.sh --domain yourdomain.com --email you@yourdomain.com --non-interactive
#   ./scripts/add-host.sh node1 --enable-domain
#   # 随后按第 3 步配 2 条 DNS 并放行 UDP 30000-30030，提交后重跑 deploy.sh / smoke-test.sh / client-config.py
```

</details>

<details>
<summary><b>给想深入审查的工程师：技术栈、安全设计与目录结构</b></summary>

- **协议栈**：无域名纯 IP 模式仅开启 `VLESS + REALITY`（`443/tcp`，无需证书）；绑定域名后自动同时开启 `Hysteria 2`（`30000-30030/udp`，ACME DNS-01 证书 + `nftables` 端口跳跃）；另预留 `TUIC v5` 与 `NaiveProxy` 可选开关。
- **声明式部署**：基于 Nix `system-manager` 在现有 Ubuntu / Debian / Oracle Linux 上管理 `sing-box`、`nftables` 防火墙与内核安全基线；默认 `stats.enable = false` 直接命中 `cache.nixos.org` 预编译二进制，避免 1 GB VPS 编译 OOM。
- **密钥与权限隔离**：
  - `sops + age` 加密管理凭据：共享用户凭据在 `secrets/secrets.sops.yaml`，单机私钥在 `secrets/hosts/<host>.sops.yaml`（由节点 SSH Ed25519 host key 派生 age 公钥，仅 admin + 该节点 2 个收件人可解）。
  - 启动前在 `/run/baxian`（内存盘 `tmpfs`，`0600`）动态渲染配置，不落硬盘、不进 `/nix/store`。
  - 通过 `acme-dns` CNAME 委派签发证书，节点上**不存**任何云商或 DNS 全局 API Token。
- **双层防 SSRF**：`sing-box` 路由层（`modules/proxy-lib.nix`）先解析再拦截私网 / CGNAT / 云元数据 IP + `::ffff:0:0/96`，防火墙层（`scripts/egress-guard.sh`）按 `DynamicUser` UID 用 `nftables` 兜底后续包。
- **主要目录**：
  - `fleet.yaml` / `fleet.json`：站点与节点清单（单一事实来源）
  - `modules/`：Nix 模块（代理配置、安全基线、用户清单、可选状态上报）
  - `hosts-sm/`：单台节点参数
  - `scripts/`：初始化、接入、部署、冒烟测试、生成客户端、安全补丁与离线自检（`check-all.sh`）
  - `skills/`（及 `.agents/skills/`、`.claude/skills/` 软链）：4 个内置 AI Skills
  - `cloudflare/`：可选扩展（订阅 Worker 与 Zero Trust 监控面板）

</details>

- **参考手册**：[AI 搭建指南](skills/baxian-setup/SKILL.md) · [客户端安装与导入指南](skills/baxian-setup/references/client-setup.md) · [DNS 与云防火墙速查](skills/baxian-setup/references/dns-and-firewall.md) · [常见问题排查](skills/baxian-setup/references/troubleshooting.md) · [可选 Cloudflare 订阅与监控](skills/baxian-setup/references/cloudflare-extensions.md) · [日常运维手册](docs/runbook.md)

---

<a id="english"></a>
## English

### 1. What You Need (Just 1 VPS—Domain Is Optional)

1. **Required: One overseas cloud server (VPS)**: a basic 1 vCPU / 1 GB RAM Linux server is plenty (Ubuntu or Debian recommended; Oracle Linux also works), with **SSH key login** and **passwordless `sudo`** (default on most cloud images; see Troubleshooting if minimal Debian lacks `sudo`).
2. **Optional: One domain name (not required to get started!)**:
   - **No domain (easiest start)**: run in **IP-direct mode (`VLESS + REALITY`)**—zero domain, zero DNS records, zero certificates, only 1 firewall port (`TCP 443`). You can upgrade smoothly anytime later once you have a domain.
   - **With a domain** (any registrar, or a free CNAME-capable domain such as [deSEC](https://desec.io/) `*.dedyn.io`): automatically enables dual protocols (**`VLESS + REALITY` + `Hysteria2`**) for stronger resilience on lossy mobile networks.

> **Zero extra setup**: you do not need to know Nix or set up a Cloudflare account, and **your AI assistant checks and installs any missing local CLI tools for you** via `./scripts/install-deps.sh` (Homebrew on macOS; package manager + SHA256-verified binaries on Linux / WSL2 Ubuntu). Everything runs locally (first-time setup takes ~15–20 minutes, including a few minutes for the initial setup on a 1 GB VPS), and once deployed you get ready-to-import config files for your phone and laptop.

---

### 2. How to Start (Just Paste One Prompt to Your AI)

#### Haven't downloaded the repo yet? Paste this directly into your AI (easiest)

Copy and send directly to Claude Code, Codex, or Antigravity:

```text
Help me set up my own personal proxy server using https://github.com/richardzone/baxian:
1. Clone it into a new local folder (e.g. ~/my-baxian), cd into it, and rename the remote to read-only upstream (`git remote rename origin upstream && git remote set-url --push upstream DISABLED`);
2. Read AGENTS.md and skills/baxian-setup/SKILL.md in that folder directly, and run all commands inside that folder;
3. Check my local CLI tools first, and if anything is missing, ask my confirmation and install them automatically with ./scripts/install-deps.sh;
4. Guide me in English using plain, beginner-friendly language and follow the single-node workflow: ask first whether I have a domain (if not, use IP-direct mode), ask only for the minimum required info, and skip multi-node or Cloudflare add-ons for now;
5. Stop and explain clearly before key backup, DNS setup (if using a domain), cloud firewall ports, or any remote write/deployment to my server, and wait for my confirmation.
```

The AI installs missing local tools and handles all the complex commands for you. Whenever a step needs you to click something (backing up your master key, opening firewall ports, or adding 2 DNS records if using a domain), it pauses and tells you exactly what to do in plain language.

#### After setup: open `~/my-baxian` and manage everything in plain English

This repo includes 4 built-in AI skills (auto-discovered by Claude Code, Codex, and Antigravity; Cursor uses `AGENTS.md`):

| What You Want to Do | Just Ask Your AI (or Run the Skill) |
|---|---|
| **Set up a server from scratch** | "Set up my proxy node" or `/baxian-setup` |
| **Add friends/family or export configs** | "Add a guest user" / "Disable a user" / `/baxian-users` |
| **Fix issues, update OS, or add another server** | "Troubleshoot connection" / "Patch my server" / "Add a 2nd node" / `/baxian-ops` |
| **Auto-updating phone subscription / dashboard** | "Set up a Cloudflare subscription link" or `/baxian-cloudflare` |

---

### 3. How to Connect Once It's Ready

After deployment and an automatic connection check, ready-to-use files are saved locally in `build/<your-name>/`—**no Cloudflare needed, ready to import right away** (both `clash.yaml` and `sing-box.json` already route domestic/local traffic direct):

| Device | Recommended App | Which File to Import | How to Turn It On |
|---|---|---|---|
| **iPhone / iPad** | **Shadowrocket** (paid, non-CN Apple ID)<br>Free options: **Karing** / official **sing-box** (`>= 1.12`) | Shadowrocket: copy links from `links.txt`<br>Karing / sing-box: import `sing-box.json` | Select your node and toggle the main switch ON (keep Shadowrocket on default `Config` routing) |
| **Android** | **FlClash** (recommended, official GitHub Releases)<br>or **Karing** / official **sing-box** (`>= 1.12`) | FlClash: import `clash.yaml`<br>Karing / sing-box: import `sing-box.json` | Open **Profiles** → import local file & select it → tap the Start switch on Home |
| **macOS / Windows** | **Clash Verge Rev** or **FlClash** (official GitHub Releases)<br>Alternative: **Karing** / official **sing-box** (`>= 1.12`) | Import `clash.yaml` (local file; drag & drop works in Clash Verge)<br>Karing / sing-box: import `sing-box.json` | Click the imported profile to activate → toggle **System Proxy** ON (plus Start in FlClash; optional TUN) |

- **Want an auto-updating subscription URL later (optional)?** Just ask your AI to set up a Cloudflare subscription link (`/baxian-cloudflare`)—great if you add servers or upgrade protocols later without re-importing files manually.
- For step-by-step downloads, safe file transfer to your phone, connection checks, and common gotchas, see the **[Client Setup Guide](skills/baxian-setup/references/client-setup.md)**.

> **Back up your keys**: Your secrets and config files stay on your own computer and server. Save both `~/.config/sops/age/keys.txt` and your SSH private key in a password manager (and optionally back up your local folder to encrypted cloud storage or a personal Git backup).

---

### 4. Why Use This Instead of Random One-Click Scripts?

- **Fast and reliable**: works out of the box with no domain using `VLESS + REALITY` (disguised as normal HTTPS traffic to major websites), and adds `Hysteria2` for lossy mobile networks whenever you attach a domain.
- **No plaintext secrets lying around**: all passwords and keys are encrypted automatically; each server can only unlock its own secrets.
- **Keeps your server clean**: never wipes your disk or touches existing apps, and you can cleanly roll back to the previous working state anytime.
- **Grows with you**: great for 1 person on 1 server today; easily add guest accounts, extra servers, or a Cloudflare subscription/status page later with one prompt.

---

### 5. Advanced & Technical Details (Optional—Beginners Can Skip)

<details>
<summary><b>Prefer doing it manually without AI? (7 commands)</b></summary>

```bash
# 0. Clone locally, set the template remote to read-only upstream, and install local CLI tools
git clone https://github.com/richardzone/baxian my-baxian && cd my-baxian
git remote rename origin upstream
git remote set-url --push upstream DISABLED
./scripts/install-deps.sh

# 1. Initialize encrypted secrets (pick IP-direct without a domain, or dual-protocol with a domain)
./scripts/init.sh --no-domain --user alice                                         # No domain (VLESS+REALITY)
# ./scripts/init.sh --domain yourdomain.com --email you@yourdomain.com --user alice # Domain (REALITY+Hysteria2)
# ⚠️ Back up ~/.config/sops/age/keys.txt and your SSH private key to your password manager right away!

# 2. Trust your VPS SSH fingerprint once & verify passwordless sudo, then onboard
ssh -i ~/.ssh/id_ed25519 ubuntu@203.0.113.10 'sudo -n true'
./scripts/add-host.sh node1 --ssh ubuntu@203.0.113.10 --key ~/.ssh/id_ed25519 --tag "SG Node 1"

# 3. Open cloud firewall ports (IP-direct needs only TCP 443 and zero DNS records):
#    - IP-direct mode: open TCP 443 only
#    - Domain mode: also open UDP 30000-30030 and add 2 DNS records (grey cloud / DNS Only on Cloudflare):
#        A      node1.yourdomain.com                 -> <VPS_IP>
#        CNAME  _acme-challenge.node1.yourdomain.com -> <subdomain>.auth.acme-dns.io

# 4. Run offline self-checks, stage, and commit locally
./scripts/check-all.sh
git add .sops.yaml fleet.yaml fleet.json modules/users.nix hosts-sm/ secrets/
git commit -m "chore: init site and add node1"

# 5. Build first, then deploy
./scripts/deploy.sh node1 --build
./scripts/deploy.sh node1

# 6. Run end-to-end smoke test (IP-direct automatically tests REALITY only)
./scripts/smoke-test.sh node1

# 7. Set node1 status: live in fleet.yaml, sync & commit, and generate client configs
python3 scripts/fleet_yaml.py --write-json
git add fleet.yaml fleet.json && git commit -m "chore: mark node1 live"
./scripts/client-config.py
# Import the generated files from build/<your-name>/

# Upgrade from IP-direct to Domain + Hysteria2 anytime later (keeps existing REALITY keys):
#   ./scripts/init.sh --domain yourdomain.com --email you@yourdomain.com --non-interactive
#   ./scripts/add-host.sh node1 --enable-domain
#   # Then add the 2 DNS records & open UDP 30000-30030 (step 3), commit, and re-run deploy.sh / smoke-test.sh / client-config.py
```

</details>

<details>
<summary><b>For engineers: Architecture, Security Model & Repo Layout</b></summary>

- **Protocols**: IP-direct mode enables `VLESS + REALITY` (`443/tcp`, certless); attaching a domain also enables `Hysteria 2` (`30000-30030/udp`, ACME DNS-01 + `nftables` port hopping), with optional `TUIC v5` and `NaiveProxy`.
- **Declarative host management**: Nix `system-manager` manages `sing-box`, `nftables`, and OS hardening on existing Ubuntu, Debian, or Oracle Linux hosts without replacing the OS. Defaults to `stats.enable = false` to pull prebuilt binaries from `cache.nixos.org` (safe on 1 GB VPSes).
- **Secret & permission isolation**:
  - `sops + age` encrypts shared user credentials (`secrets/secrets.sops.yaml`) and per-host secrets (`secrets/hosts/<host>.sops.yaml`, encrypted only to admin + the host's SSH Ed25519-derived age key).
  - Runtime config is rendered into `/run/baxian` (`tmpfs`, `0600`) at service start—never on disk or in `/nix/store`.
  - Certificates use `acme-dns` CNAME delegation so no cloud/DNS provider API token ever sits on the VPS.
- **Dual-layer SSRF guard**: `sing-box` routing (`modules/proxy-lib.nix`) resolves and blocks private/CGNAT/cloud-metadata IPs and `::ffff:0:0/96`; `nftables` (`scripts/egress-guard.sh`) enforces egress filtering per `DynamicUser` UID.
- **Layout**: `fleet.yaml` / `fleet.json` (inventory), `modules/` (Nix modules), `hosts-sm/` (per-host config), `scripts/` (CLI & `check-all.sh` test suite), `skills/` + `.agents/skills/` + `.claude/skills/` (4 AI skills), `cloudflare/` (optional subscription & Zero Trust Fleet dashboard Workers).

</details>

- **Guides & References (Chinese — your AI assistant will still guide you in English)**: [AI Setup Skill](skills/baxian-setup/SKILL.md) · [Client Setup Guide](skills/baxian-setup/references/client-setup.md) · [DNS & Cloud Firewall Guide](skills/baxian-setup/references/dns-and-firewall.md) · [Troubleshooting](skills/baxian-setup/references/troubleshooting.md) · [Optional Cloudflare Extensions](skills/baxian-setup/references/cloudflare-extensions.md) · [Operations Runbook](docs/runbook.md)
