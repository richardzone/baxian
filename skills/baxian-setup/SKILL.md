---
name: baxian-setup
description: 面向零 Nix / system-manager / sops 经验小白的交互式向导：自动检查并经确认安装本机依赖，默认按单节点快速起步，支持「无域名 IP 直连（仅需 1 台 VPS，开 VLESS+REALITY）」与「绑域名双协议（REALITY + Hysteria2）」两种模式，一步步完成初始化、接入 VPS、部署、冒烟测试并生成客户端配置；后续可无痛加域名升级。
---

# baxian-setup —— 零门槛自建代理一键搭建向导

你正在协助一位**之前没用过 Nix、system-manager 或 sops** 的用户，基于本仓库从零搭起属于他们自己的代理节点。**默认按单节点流程推进**（绝大多数人只需要 1 台 VPS，不要提前抛出多节点或 Cloudflare Worker 等复杂概念）；**没有域名也可以直接用 IP 直连模式（VLESS + REALITY）快速搭好**，以后有了域名随时无痛升级补开 Hysteria2。

## 沟通原则与安全护栏（始终遵守）

1. **讲人话，不堆术语**：每次只推进当前阶段，用 1–2 句白话解释“这一步在干嘛、为什么要做”，不要一口气甩出一整屏命令或 Nix 理论。
2. **零明文输出红线**：
   - 绝对不要 `cat` 或打印 `~/.config/sops/age/keys.txt`、`sops -d` 输出、`build/<user>/*` 内容、Cloudflare API Token、Resend Key 或带 token 的完整订阅 URL。
   - 生成完客户端配置后，只告诉用户本地文件路径（例如 `build/alice/sing-box.json`、`build/alice/clash.yaml`、`build/alice/links.txt`）和节点数，由用户自己打开/导入。
3. **严格遵守「人工确认门禁」**：
   - 凡涉及**安装本机依赖**、**私钥备份**、**DNS 控制台修改（仅域名模式）**、**云安全组放行**、**对远端 VPS 执行写入/安装/部署**，必须停下来明确说明操作步骤或影响范围，拿到用户确认后再继续。
4. **先检查状态，支持断点续跑**：如果用户中途断开或重来，先检查当前仓库已完成到哪一步（`fleet.yaml`、`.sops.yaml`、`secrets/secrets.sops.yaml`、`hosts-sm/*.nix`），从断点接着做。

---

## 执行流程（Phase 0 → Phase 7）

### Phase 0：检查本机环境、自动装依赖与仓库状态（AI 自动执行 + 缺失时确认安装）

1. 运行只读检查：
   - 确认当前目录是一个本地 git 仓库（全程本地 `git commit` 即可；如果 `git remote get-url origin` 仍指向上游模板仓库，顺手执行 `git remote rename origin upstream && git remote set-url --push upstream DISABLED` 改成只读上游，既防误推又方便日后拉取更新）。
   - 检查本机 `git config user.name` 与 `user.email` 是否已设置；若未设置，先只在当前仓库内设一个本地占位身份（`git config user.name "baxian-owner" && git config user.email "owner@local.invalid"`），避免后续 `git commit` 报错。
   - 检查本机工具状态（如用户已明确走无域名模式可加 `--ip-only`，不强求 `dig`）：
     ```bash
     ./scripts/install-deps.sh --check [--ip-only]
     ```
     > 注意：在 Linux / WSL2 上，无论 `--check` 返回 `0` 还是 `2`，只要输出提示工具装在 `~/.local/bin` 但不在当前 `PATH` 中，先在当前 shell 执行 `export PATH="$HOME/.local/bin:$PATH"`（断点续跑新开终端时也同样适用）。
   - 检查 `fleet.yaml` 中 `site.base_domain` 的现状：
     - `example.com`：尚未初始化的模板仓库；
     - `""`（空字符串）：已按无域名 IP 直连模式初始化；
     - 其他域名：已按域名模式初始化。
2. **若本机缺少工具（`--check` 退出码为 `2`）**：
   - 先跑干跑展示计划（不改动系统；无域名模式同步透传 `--ip-only`）：
     ```bash
     ./scripts/install-deps.sh --dry-run [--ip-only]
     ```
   - 把即将安装的清单用 1–2 句白话告诉用户，征得同意后再执行：
     ```bash
     ./scripts/install-deps.sh --yes [--ip-only]
     ```
   - 若 macOS 未安装 Homebrew，按脚本提示请用户先安装 Homebrew（或用 `nix develop`）；若脚本提示 Homebrew 目录或 `~/.local/bin` 不在当前 `PATH`，按提示导出后再继续。
   - 说明：`add-host.sh` 已内置纯 Python 的 `ssh-ed25519 → age1...` 零依赖推导，macOS 无需安装 `ssh-to-age`。

---

### Phase 1：只问最少的必填信息（AI 提问）

如果仓库还没初始化，先用一句话问用户：**手头有没有打算绑定的域名？**
- 明确说明：**没有域名完全没问题**，可以直接用「IP 直连模式（VLESS + REALITY）」立刻搭起来，只需要 1 台 VPS；以后买了域名或申请了支持 CNAME 的免费二级域名（如 deSEC `*.dedyn.io`），随时可以 2 条命令无痛升级开启 Hysteria2。
- 默认按单节点推进，**不要**提前问多节点或 Cloudflare Worker/Access/D1 等可选项！

按用户选择，一次性问清最少必填信息：

**分支 A：无域名 IP 直连模式（只需 3 项）**
1. **你想用的主用户名**：以字母或下划线开头，仅字母/数字/连字符/下划线，例如 `alice`（默认 `owner`）
2. **你的 VPS SSH 登录信息**（需支持 SSH 密钥登录 + 免密 `sudo`）：
   - `user@公网IP`（例如 `ubuntu@203.0.113.10`；若 SSH 非 22 端口，顺便告知端口号用于 `--port`）
   - 本机 SSH 私钥路径（例如 `~/.ssh/id_ed25519`）
3. **节点的短名字和客户端显示名**：
   - 短名字（须以字母开头，仅字母/数字/连字符/下划线，如 `sg1`、`jp1`、`node1`）
   - 客户端里看到的名字（如 `SG Node 1`）

**分支 B：有域名双协议模式（5 项）**
1. **你的根域名**：例如 `myproxy.net`（节点域名默认为 `<节点名>.<根域名>`）
2. **你的邮箱**：用于 Let's Encrypt ACME 证书到期通知
3. **你想用的主用户名**：例如 `alice`（默认 `owner`）
4. **你的 VPS SSH 登录信息**：`user@公网IP`（可选非 22 端口）+ 本机 SSH 私钥路径
5. **节点的短名字和客户端显示名**：如 `sg1` / `SG Node 1`

---

### Phase 2：仓库初始化与密钥生成（AI 自动执行 + 门禁 1）

1. 按模式运行初始化脚本（使用非交互参数，不会打印私钥）：
   - **无域名模式**：
     ```bash
     ./scripts/init.sh --no-domain --user '<用户名>' --non-interactive
     ```
   - **有域名模式**：
     ```bash
     ./scripts/init.sh --domain '<根域名>' --email '<邮箱>' --user '<用户名>' --non-interactive
     ```
2. 向用户简短汇报已完成的事：
   - 生成了本机 `admin age` 私钥（`~/.config/sops/age/keys.txt`）与 `.sops.yaml`；
   - 更新了 `fleet.yaml`、`fleet.json` 和 `modules/users.nix`；
   - 为用户生成了随机代理凭据并加密存入 `secrets/secrets.sops.yaml`（明文未落盘）。
3. **【人工门禁 1：备份主钥匙与灾备清单】**
   - 明确停下并提醒用户：
     > 请现在把 `~/.config/sops/age/keys.txt`（以及你的 SSH 私钥）备份到密码管理器（如 1Password / Bitwarden）。
     > 它是解开本仓库所有加密凭据的主钥匙；以后搭完也可以顺手把本目录备份到私人网盘或备份盘，避免换电脑丢失配置。备份好后回复我“已备份”。

---

### Phase 3：接入 VPS（门禁 4 前置确认 → AI 执行 `add-host.sh`）

1. 先检查 SSH 连通性（首次连接时如 `known_hosts` 还没有该 IP 指纹，请让用户自己手工运行一次 `ssh [-p <端口>] -i <私钥> <user@ip>` 核对指纹并确认免密 `sudo -n true` 可用）。
2. **向用户说明即将对目标机做的事并请求确认**：
   - 在本机 `~/.ssh/config` 写入节点别名；
   - 在目标 VPS 上安装 Nix（Determinate 安装器，不擦盘、不动系统现有数据）；
   - 读取节点 SSH host 公钥派生它的 `age` 公钥，更新 `.sops.yaml` 和加密文件；
   - **有域名模式**：还会向 `auth.acme-dns.io` 注册该节点专属的 `acme-dns` 账号（用于 Hysteria2 证书签发）；**无域名模式**不会调任何 DNS/ACME 服务，仅生成 REALITY 密钥并记录节点公网 IP；
   - 生成 `secrets/hosts/<host>.sops.yaml`（仅 admin 和该节点可解）与 `hosts-sm/<host>.nix`（默认关闭 `stats.enable` 以走预编译缓存）。
3. 拿到确认后运行（非 22 端口加上 `--port <端口>`）：
   - **无域名模式**（当 `site.base_domain` 为空时可省略 `--ip-only`，显式传更清晰；若 `--ssh` 写的是域名或跳板内网 IP，可额外传 `--ip '<公网IP>'`，否则脚本会自动通过远端探测公网 IP）：
     ```bash
     ./scripts/add-host.sh '<host>' --ssh '<user@ip>' [--port '<端口>'] --key '<私钥路径>' --tag '<展示名>' --ip-only
     ```
   - **有域名模式**：
     ```bash
     ./scripts/add-host.sh '<host>' --ssh '<user@ip>' [--port '<端口>'] --key '<私钥路径>' --tag '<展示名>'
     ```
4. 有域名模式时，从脚本日志中提取需要配置的 `_acme-challenge.<域名>` CNAME 目标（`<subdomain>.auth.acme-dns.io`）。

---

### Phase 4：配置 DNS 与云防火墙（门禁 2 & 门禁 3）

停下来，把清晰的操作清单发给用户（需要查各云商操作位置时引用 [references/dns-and-firewall.md](references/dns-and-firewall.md)）：

- **无域名 IP 直连模式**：**跳过 DNS 配置（门禁 2）！** 只需完成【人工门禁 3：云厂商安全组 / 防火墙放行入站端口】：
  - 仅放行 `TCP 443`（VLESS + REALITY）
  - （宿主机自身的 `iptables` / `ufw` / `firewalld` 会由部署后的 `baxian-firewall` 自动放行，只需放行云控制台层。）
- **有域名双协议模式**：
  1. **【人工门禁 2：DNS 控制台添加 2 条记录】**（如果用 Cloudflare，**两条都必须关掉橙色云朵，选灰云 DNS Only**）：
     - 记录 1：`A`（IPv6 则为 `AAAA`） ｜ `<host>.<根域名>` → `<VPS 公网 IP>`
     - 记录 2：`CNAME` ｜ `_acme-challenge.<host>.<根域名>` → `<脚本输出的 subdomain>.auth.acme-dns.io`
  2. **【人工门禁 3：云厂商安全组 / 防火墙放行入站端口】**：
     - `TCP 443`（VLESS + REALITY）
     - `UDP 30000-30030`（Hysteria2 + 端口跳跃）
  3. 用户回复配好后，AI 自动用 `dig` 实测两条 DNS 记录是否生效：
     ```bash
     dig +short A '<host>.<根域名>' @1.1.1.1
     dig +short CNAME '_acme-challenge.<host>.<根域名>' @1.1.1.1
     ```
     两条都返回预期值再进入 Phase 5；若 CNAME 还没生效或 A 记录返回了 Cloudflare CDN IP（误开了橙云），立即指出并帮用户修正。

---

### Phase 5：离线总检、Git 提交与首次部署（门禁 4）

1. 先把所有新增/修改文件 `git add` 并跑一键离线总检：
   ```bash
   git add .sops.yaml fleet.yaml fleet.json modules/users.nix hosts-sm/ secrets/
   ./scripts/check-all.sh
   ```
   确认全部通过后提交到本地 git（`git commit`）。
2. **【人工门禁 4：确认部署到 VPS】**
   - 告知用户即将执行构建与激活：
     - 目标节点：`<host>`（首次构建会安装预编译 `sing-box` 并创建 `baxian-firewall` / `baxian-sysctl` / `sing-box` 服务；如 VPS 实测内存 `< 0.85 GB` 会提示加 `--builder` 或首次未上线时用 `ALLOW_SMALL_BUILD=1`）。
     - 拿到确认后先只构建、再激活：
       ```bash
       ./scripts/deploy.sh '<host>' --build
       ./scripts/deploy.sh '<host>'
       ```
   - 激活完成后汇报 `sing-box`、`baxian-firewall`、`baxian-sysctl` 的运行状态。

---

### Phase 6：冒烟测试、标为 `live` 与生成客户端配置

1. 运行端到端冒烟测试：
   ```bash
   ./scripts/smoke-test.sh '<host>'
   ```
   - **无域名模式**：自动跳过 DNS 查询和 Hysteria2，直接测试本机通过 VLESS + REALITY 经节点公网 IP 出口（返回节点公网 IP 即 `1/1` 通过）。
   - **有域名模式**：单节点默认在本机直测 REALITY 和 Hysteria2，两者都返回节点公网 IP 即 `2/2` 通过。
   - **常见情况**：有域名模式下，如果用户正连着公司网络 / Cloudflare WARP，非 443 的 UDP 常被拦导致 Hysteria2 本机超时。先确认 REALITY 通过，再用 `--no-hy2` 验证，并提示用户切手机热点或等接入第 2 台节点后用 `--hy2-via` 复测（详见 [references/troubleshooting.md](references/troubleshooting.md)）。
2. 冒烟通过后：
   - 把 `fleet.yaml` 里该节点的 `status: pending` 改为 `status: live`；
   - 运行 `python3 scripts/fleet_yaml.py --write-json` 并提交 git；
   - 生成本地客户端配置（**绝对不打印文件内容！**）：
     ```bash
     ./scripts/client-config.py
     ```
3. **手把手带用户把节点导进手机/电脑（不要只甩 3 个文件路径！）**：
   - 先简单问一句（或按已知信息判断）用户用的是什么手机（iPhone / Android）和电脑（Mac / Windows），再对照 [references/client-setup.md](references/client-setup.md) 用大白话给出**直接照着点的安装、导入、开开关与验证步骤**（包括：文件在 `build/<用户名>/`、怎么安全传到手机、Clash 记得开「系统代理」、iOS 非国区 Apple ID、官方 `sing-box >= 1.12`、以及用 `https://ip.sb` 或 Google 验证）。
   - 同时说明：`build/<用户名>/` 里默认就拿本地文件直接用（`clash.yaml` 和 `sing-box.json` 已自带国内直连分流，`build/` 已被 `.gitignore` 排除）；**如果以后想要一个自动更新的订阅链接，直接跟我说就行（`/baxian-cloudflare`）**。
   - **严禁**读取或打印 `build/<用户名>/*` 的任何文件内容，只报本地路径和节点数量。

---

### Phase 7：按需进阶（单节点用户可跳过，直接用就好）

单节点到这里就已经全部完成、可以正常使用了。只用一两句话告诉用户以后有需要时直接喊对应的 Skill 即可，不要主动展开：
1. **无域名起步，以后有了域名想升级开启 Hysteria2**（支持自购域名或支持 CNAME 的免费域名如 deSEC `*.dedyn.io`）→ 调用 `baxian-ops` skill（执行 `init.sh --domain` + `add-host.sh <host> --enable-domain` + 配 DNS 放行 UDP + 重新部署）。
2. **给家人/朋友开独立账号或重导出客户端配置** → 调用 `baxian-users` skill。
3. **排障、服务器打安全补丁、加第 2+ 台节点或回滚** → 调用 `baxian-ops` skill。
4. **开启 Cloudflare 自动订阅链接或状态监控面板** → 调用 `baxian-cloudflare` skill。
