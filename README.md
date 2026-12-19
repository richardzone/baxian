# baxian-starter

[中文](#中文) | [English](#english)

> **用一台普通海外云服务器，10 分钟搭一个只属于你自己的稳定代理。**
> 不需要懂 Linux 运维、Nix 或各种网络术语——复制下面一句话发给 AI 助手（Claude Code / Codex / Antigravity），它会一步步带你搞定。
>
> **Turn one affordable overseas cloud server into your own private, reliable proxy in ~10 minutes.**
> No Linux ops or networking background needed—just paste one prompt into Claude Code, Codex, or Antigravity, and the AI walks you through every step.

---

<a id="中文"></a>
## 中文

### 1. 你只需要准备三样东西

1. **一台海外云服务器（VPS）**：最普通的 1 核 1G 内存就够用（推荐 Ubuntu 或 Debian，Oracle Linux 也支持），只要能用 SSH 密钥登上去就行。
2. **一个自己的域名**：任意域名商买的都可以，后面只需要在域名后台加 2 条解析记录。
3. **本机装 4 个免费小工具**（macOS 终端运行这一行即可；忘了装 AI 也会提醒你）：
   ```bash
   brew install sops age jq sing-box
   ```

> **零门槛起步**：不需要懂 Nix，不需要建 GitHub 私有仓库，也不需要折腾 Cloudflare 账号——全程在你自己电脑上操作，搭完就能直接在手机和电脑上用。

---

### 2. 怎么开始？（复制一句话发给 AI）

#### 还没下载代码：直接复制这句话发给 AI（最省事）

把 `<本仓库地址>` 换成当前页面网址，发给 Claude Code / Codex / Antigravity：

```text
帮我用 <本仓库地址> 搭建一台属于我自己的代理节点：
1. 先把它 git clone 到本地一个新目录（例如 ~/my-baxian），进入该目录并执行 git remote remove origin（纯本地使用，不需要建远程仓库）；
2. 直接读取该目录下的 AGENTS.md 和 skills/baxian-setup/SKILL.md，后续所有命令都在该目录内执行；
3. 默认按单节点流程一步步带我完成，用大白话沟通，只问我最少的必填信息，不要提前问多节点或 Cloudflare 扩展；
4. 遇到需要我备份钥匙、加域名解析、开云服务器端口或部署到服务器时，停下来讲清楚怎么点、等我确认再继续；
5. 严禁在对话里打印任何私钥、明文密码、客户端配置内容或带 token 的订阅链接。
```

AI 会自动帮你把繁琐的命令都跑完；碰到需要你自己动手的地方（比如备份主钥匙、在网页后台加 2 条域名记录、放行端口），它会**停下来用大白话告诉你怎么点**，绝不乱动你的服务器。

#### 搭完之后：打开 `~/my-baxian`，平时一句话就能管

仓库内置了 4 个 AI 小助手（Claude Code、Codex、Antigravity、Cursor 打开目录都会自动识别），以后需要啥直接说人话就行：

| 想做什么 | 直接这样跟 AI 说（或输入指令） |
|---|---|
| **从零搭节点** | 「帮我搭一台代理节点」或 `/baxian-setup` |
| **给家人朋友开账号 / 导出配置** | 「给朋友开个独立账号」/「停用某个账号」/ `/baxian-users` |
| **连不上排查 / 升级 / 加新服务器** | 「连不上帮我查一下」/「给服务器打安全补丁」/「再加一台节点」/ `/baxian-ops` |
| **手机一键自动更新订阅 / 看在线面板** | 「帮我配个 Cloudflare 自动订阅链接」或 `/baxian-cloudflare` |

---

### 3. 搭好之后怎么用？

部署完成并测通后，AI 会在你电脑的 `build/<你的名字>/` 文件夹里生成现成的配置文件，直接导入你常用的客户端就行：

- **手机（iPhone / Android）**：导入 `sing-box.json`（推荐 `sing-box` / `Karing`）或直接复制 `links.txt` 里的链接导入 `Shadowrocket（小火箭）`。
- **电脑（Mac / Windows）**：导入 `clash.yaml`（`Clash Verge Rev` / `FlClash`）或 `sing-box.json`。

> 隐私放心：你的密码、钥匙和配置文件都只存在你自己电脑和服务器上，AI 不会把任何密码或配置内容打印进聊天记录。

---

### 4. 为什么用它，而不是网上随便找的一键脚本？

- **更稳、更抗干扰**：默认同时配好两条高速线路——一条伪装成正常访问大网站，一条专门针对弱网和高丢包优化，手机出门切流量也流畅。
- **不把密码明文到处留**：所有密码全部自动加密保存；即使每台服务器，也只能解开属于自己的那一份密钥。
- **不弄脏你的服务器**：不会重装系统，不会乱改你服务器上已有的程序；万一哪天改坏了，随时可以一键退回上一个正常版本。
- **从小用到大不折腾**：一个人一台服务器直接够用；以后想给朋友开独立账号（随时单独收回）、加第 2 台服务器、或者做个状态监控页，随时喊 AI 加上即可。

---

### 5. 进阶与技术细节（按需点开，新手可跳过）

<details>
<summary><b>不想用 AI？点这里看纯手动操作步骤（7 步）</b></summary>

```bash
# 0. 下载到本地并断开模板远端（纯本地使用，无需建远程仓库）
git clone <本仓库地址> my-baxian && cd my-baxian
git remote remove origin

# 1. 初始化你的域名、邮箱、用户名和加密钥匙
./scripts/init.sh --domain yourdomain.com --email you@yourdomain.com --user alice
# ⚠️ 请立刻把 ~/.config/sops/age/keys.txt 备份到你的密码管理器（如 1Password / Bitwarden）

# 2. 接入你的云服务器（自动装好运行环境并生成加密密钥）
./scripts/add-host.sh node1 --ssh ubuntu@203.0.113.10 --key ~/.ssh/id_ed25519 --tag "SG Node 1"

# 3. 按脚本提示去域名后台加 2 条解析（如果用 Cloudflare，记得选「仅 DNS / 灰云」）：
#    A      node1.yourdomain.com                 -> <服务器公网IP>
#    CNAME  _acme-challenge.node1.yourdomain.com -> <脚本提示的地址>.auth.acme-dns.io
#    并在云服务器安全组放行 TCP 443 和 UDP 30000-30030

# 4. 本地自检并保存记录
git add -A
./scripts/check-all.sh
git commit -m "chore: init site and add node1"

# 5. 构建并部署到服务器
./scripts/deploy.sh node1 --build
./scripts/deploy.sh node1

# 6. 自动连通性测试（确认代理真的通了）
./scripts/smoke-test.sh node1

# 7. 把 fleet.yaml 里 node1 的 status 改成 live，同步并生成客户端文件
python3 scripts/fleet_yaml.py --write-json
./scripts/client-config.py
# 去 build/<你的名字>/ 拿文件导入客户端即可
```

</details>

<details>
<summary><b>给想深入审查的工程师：技术栈、安全设计与目录结构</b></summary>

- **协议栈**：默认开启 `VLESS + REALITY`（`443/tcp`，无需证书）与 `Hysteria 2`（`30000-30030/udp`，ACME DNS-01 证书 + `nftables` 端口跳跃）；另预留 `TUIC v5` 与 `NaiveProxy` 可选开关。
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

- **参考手册**：[AI 搭建指南](skills/baxian-setup/SKILL.md) · [DNS 与云防火墙速查](skills/baxian-setup/references/dns-and-firewall.md) · [常见问题排查](skills/baxian-setup/references/troubleshooting.md) · [可选 Cloudflare 订阅与监控](skills/baxian-setup/references/cloudflare-extensions.md) · [日常运维手册](docs/runbook.md)

---

<a id="english"></a>
## English

### 1. What You Need (Just 3 Things)

1. **One overseas cloud server (VPS)**: a basic 1 vCPU / 1 GB RAM Linux server is plenty (Ubuntu or Debian recommended; Oracle Linux also works), as long as you can log in with an SSH key.
2. **One domain name you own**: from any domain registrar—you will only add 2 DNS records later.
3. **4 free CLI tools on your computer** (one line on macOS; the AI will check and remind you if anything is missing):
   ```bash
   brew install sops age jq sing-box
   ```

> **Zero extra setup**: you do not need to know Nix, create a private GitHub repo, or set up a Cloudflare account. Everything runs locally on your machine, and once deployed you get ready-to-import config files for your phone and laptop.

---

### 2. How to Start (Just Paste One Prompt to Your AI)

#### Haven't downloaded the repo yet? Paste this directly into your AI (easiest)

Replace `<repo-url>` with this repository's URL and send it to Claude Code, Codex, or Antigravity:

```text
Help me set up my own personal proxy server using <repo-url>:
1. Clone it into a new local folder (e.g. ~/my-baxian), cd into it, and run `git remote remove origin` (local-only, no remote Git repo needed);
2. Read AGENTS.md and skills/baxian-setup/SKILL.md in that folder directly, and run all commands inside that folder;
3. Follow the single-node workflow in plain, beginner-friendly language and only ask for the minimum required info (skip multi-node and Cloudflare add-ons for now);
4. Stop and explain clearly before key backup, DNS setup, cloud firewall ports, or any remote write/deployment to my server, and wait for my confirmation;
5. Never print private keys, plaintext passwords, generated client config contents, or tokenized subscription URLs in chat.
```

The AI handles all the complex commands for you. Whenever a step needs you to click something (backing up your master key, adding 2 DNS records, opening firewall ports), it pauses and tells you exactly what to do in plain language.

#### After setup: open `~/my-baxian` and manage everything in plain English

This repo includes 4 built-in AI skills (auto-discovered by Claude Code, Codex, Antigravity, and Cursor):

| What You Want to Do | Just Ask Your AI (or Run the Skill) |
|---|---|
| **Set up a server from scratch** | "Set up my proxy node" or `/baxian-setup` |
| **Add friends/family or export configs** | "Add a guest user" / "Disable a user" / `/baxian-users` |
| **Fix issues, update OS, or add another server** | "Troubleshoot connection" / "Patch my server" / "Add a 2nd node" / `/baxian-ops` |
| **Auto-updating phone subscription / dashboard** | "Set up a Cloudflare subscription link" or `/baxian-cloudflare` |

---

### 3. How to Connect Once It's Ready

After deployment and an automatic connection check, your ready-to-use files are saved locally in `build/<your-name>/`:

- **Phone (iOS / Android)**: import `sing-box.json` (`sing-box` / `Karing`), or copy the links in `links.txt` into `Shadowrocket`.
- **Laptop (macOS / Windows)**: import `clash.yaml` (`Clash Verge Rev` / `FlClash`) or `sing-box.json`.

> Your passwords and keys stay strictly on your own computer and server—never printed in AI chat logs.

---

### 4. Why Use This Instead of Random One-Click Scripts?

- **Fast and reliable**: configures two modern protocols out of the box—one disguised as normal HTTPS traffic to major websites, and one tuned for high-packet-loss mobile networks.
- **No plaintext secrets lying around**: all passwords and keys are encrypted automatically; each server can only unlock its own secrets.
- **Keeps your server clean**: never wipes your disk or touches existing apps, and you can cleanly roll back to the previous working state anytime.
- **Grows with you**: great for 1 person on 1 server today; easily add guest accounts, extra servers, or a Cloudflare subscription/status page later with one prompt.

---

### 5. Advanced & Technical Details (Optional—Beginners Can Skip)

<details>
<summary><b>Prefer doing it manually without AI? (7 commands)</b></summary>

```bash
# 0. Clone locally and disconnect the template remote
git clone <repo-url> my-baxian && cd my-baxian
git remote remove origin

# 1. Initialize your domain, email, username, and encrypted secrets
./scripts/init.sh --domain yourdomain.com --email you@yourdomain.com --user alice
# ⚠️ Back up ~/.config/sops/age/keys.txt to your password manager right away!

# 2. Onboard your VPS
./scripts/add-host.sh node1 --ssh ubuntu@203.0.113.10 --key ~/.ssh/id_ed25519 --tag "SG Node 1"

# 3. Add the 2 DNS records printed by the script (grey cloud / DNS Only on Cloudflare):
#    A      node1.yourdomain.com                 -> <VPS_IP>
#    CNAME  _acme-challenge.node1.yourdomain.com -> <subdomain>.auth.acme-dns.io
#    And open TCP 443 + UDP 30000-30030 in your cloud security group / firewall.

# 4. Run offline self-checks and commit locally
git add -A
./scripts/check-all.sh
git commit -m "chore: init site and add node1"

# 5. Build first, then deploy
./scripts/deploy.sh node1 --build
./scripts/deploy.sh node1

# 6. Run end-to-end smoke test
./scripts/smoke-test.sh node1

# 7. Set node1 status: live in fleet.yaml, sync fleet.json, and generate client configs
python3 scripts/fleet_yaml.py --write-json
./scripts/client-config.py
# Import the generated files from build/<your-name>/
```

</details>

<details>
<summary><b>For engineers: Architecture, Security Model & Repo Layout</b></summary>

- **Protocols**: `VLESS + REALITY` (`443/tcp`, certless) + `Hysteria 2` (`30000-30030/udp`, ACME DNS-01 + `nftables` port hopping), with optional `TUIC v5` and `NaiveProxy`.
- **Declarative host management**: Nix `system-manager` manages `sing-box`, `nftables`, and OS hardening on existing Ubuntu, Debian, or Oracle Linux hosts without replacing the OS. Defaults to `stats.enable = false` to pull prebuilt binaries from `cache.nixos.org` (safe on 1 GB VPSes).
- **Secret & permission isolation**:
  - `sops + age` encrypts shared user credentials (`secrets/secrets.sops.yaml`) and per-host secrets (`secrets/hosts/<host>.sops.yaml`, encrypted only to admin + the host's SSH Ed25519-derived age key).
  - Runtime config is rendered into `/run/baxian` (`tmpfs`, `0600`) at service start—never on disk or in `/nix/store`.
  - Certificates use `acme-dns` CNAME delegation so no cloud/DNS provider API token ever sits on the VPS.
- **Dual-layer SSRF guard**: `sing-box` routing (`modules/proxy-lib.nix`) resolves and blocks private/CGNAT/cloud-metadata IPs and `::ffff:0:0/96`; `nftables` (`scripts/egress-guard.sh`) enforces egress filtering per `DynamicUser` UID.
- **Layout**: `fleet.yaml` / `fleet.json` (inventory), `modules/` (Nix modules), `hosts-sm/` (per-host config), `scripts/` (CLI & `check-all.sh` test suite), `skills/` + `.agents/skills/` + `.claude/skills/` (4 AI skills), `cloudflare/` (optional subscription & Zero Trust Fleet dashboard Workers).

</details>

- **Guides & References**: [AI Setup Skill](skills/baxian-setup/SKILL.md) · [DNS & Cloud Firewall Guide](skills/baxian-setup/references/dns-and-firewall.md) · [Troubleshooting](skills/baxian-setup/references/troubleshooting.md) · [Optional Cloudflare Extensions](skills/baxian-setup/references/cloudflare-extensions.md) · [Operations Runbook](docs/runbook.md)
