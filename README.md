# baxian-starter

一套开箱即用的单节点自建代理模板：**只需 1 台海外 Linux VPS + 1 个域名，用 Nix `system-manager` 声明式部署 `sing-box`（VLESS+REALITY + Hysteria2 端口跳跃），不动系统盘、零明文密钥入库。** 绝大多数人用单节点就足够；以后想加更多节点，或开启 Cloudflare 订阅链接与监控仪表盘，也都可以按需平滑扩展。

> **没用过 Nix / system-manager / sops？完全没关系。**
> **一句话就能开跑**：不用先建私有 Git 仓库，甚至不用手动 clone——直接把下面那句 Prompt 发给 Claude Code / Codex / Antigravity，AI 会自动拉取本仓库并调用内置 Skills 一步步带你把单节点跑通。

---

## 一句话直接开跑（AI 一键搭建 Prompt）

### 方式 A：还没 clone 仓库，直接把这句话发给 AI（最省事）

把 `<本仓库地址>` 换成仓库 URL 后，直接复制发给 Claude Code / Codex / Antigravity：

```text
帮我用 <本仓库地址> 搭建一台属于我自己的代理节点：
1. 先把它 git clone 到本地一个新目录（例如 ~/my-baxian），进入该目录并执行 git remote remove origin（纯本地使用，不需要建远程仓库）；
2. 直接读取该目录下的 AGENTS.md 和 skills/baxian-setup/SKILL.md，后续所有命令都在该目录内执行；
3. 默认按单节点流程一步步带我完成，只问我最少的必填信息，不要提前问多节点或 Cloudflare 扩展；
4. 遇到需要我备份密钥、配 DNS、开云安全组或写入/部署到服务器时，务必停下来讲清操作步骤并等我确认；
5. 严禁在对话里打印任何私钥、明文密码、客户端配置内容或带 token 的订阅链接。
```
> 提示：首次搭完后，以后直接用 Claude Code / Codex / Antigravity 打开该目录（`~/my-baxian`），就会自动发现下面 4 个 `/baxian-*` Skills。

### 方式 B：已经 clone 并打开了本仓库目录

仓库已按标准路径内置 4 个自动发现的 Skills（`.claude/skills/` 供 Claude Code 自动加载，`.agents/skills/` 供 Codex / Antigravity / Cursor 自动加载），打开目录后直接输入 `/baxian-setup` 或发一句话即可：

| Skill | 直接怎么喊（示例） | 做什么 |
|---|---|---|
| [`baxian-setup`](skills/baxian-setup/SKILL.md) | `/baxian-setup` 或「帮我搭一台代理节点」 | **首次从零搭建**（初始化 → 接入 VPS → DNS/防火墙 → 部署 → 冒烟测试 → 生成客户端配置） |
| [`baxian-users`](skills/baxian-users/SKILL.md) | `/baxian-users` 或「给朋友开个临时账号 / 导出配置」 | **用户与客户端管理**（新增/设到期日/停用/撤销用户、导出 Clash / sing-box / 链接、查流量/审计） |
| [`baxian-ops`](skills/baxian-ops/SKILL.md) | `/baxian-ops` 或「连不上帮我排查 / 打补丁 / 加节点」 | **排障与日常运维**（冒烟测试、连不上排查、安全补丁、重装 `--rekey`、回滚、加第 2+ 台节点） |
| [`baxian-cloudflare`](skills/baxian-cloudflare/SKILL.md) | `/baxian-cloudflare` 或「开启 Cloudflare 订阅链接」 | **可选云扩展**（Cloudflare Worker 自动订阅链接、Zero Trust 保护的状态监控面板、离线邮件告警） |

---

## 你只需要准备三样东西

1. **一台海外 Linux VPS**（推荐 Ubuntu 22.04 / 24.04 或 Debian 12+，也兼容 Oracle Linux 8/9；内存建议 ≥ 1 GB），能通过 SSH 密钥登录且有免密 `sudo`。
2. **一个可控 DNS 的域名**（任意注册商或 Cloudflare 均可；只需加 1 条 A 记录和 1 条 CNAME 记录）。
3. **本机基础工具**（macOS 一行装齐）：
   ```bash
   brew install sops age jq sing-box
   ```
   > 节点 SSH host key 转 age 公钥已内置纯 Python 实现，macOS 无需额外安装 `ssh-to-age`。

> **单节点起步零额外依赖**：不需要建远程 Git 仓库，也不需要配置 Cloudflare API Token、Workers、Access 或 D1 —— 节点部署好后，直接在本地生成 `sing-box.json` / `clash.yaml` / `links.txt` 就能导入手机和电脑使用。

---

## 核心架构与安全特性

### 协议栈

| 协议 | 默认端口 | 证书 | 定位 |
|---|---|---|---|
| **VLESS + REALITY** | `443/tcp` | 无需证书 | 主力抗主动探测：握手转发给真实大站，SNI 不暴露自有域名 |
| **Hysteria 2** | `30000-30030/udp` | ACME DNS-01 | 高丢包/弱网首选，带 `nftables` 端口跳跃对抗 UDP QoS |
| **TUIC v5**（可选） | `30443/udp` | ACME DNS-01 | QUIC 备选，默认关闭；开启需在主机配置（`hosts-sm/<host>.nix`）与 `modules/users.nix` 两处同步启用 |
| **NaiveProxy**（可选） | 跟随 REALITY 端口/udp | ACME DNS-01 | 走真 Chrome HTTP/3 栈，默认关闭；开启需在主机配置（`hosts-sm/<host>.nix`）与 `modules/users.nix` 两处同步启用 |

### 为什么这套模板比手搓脚本更稳、更安全

- **零明文凭据入库（SOPS + age 按主机隔离）**：
  - 共享用户凭据在 `secrets/secrets.sops.yaml`（每人独立 UUID/密码，撤销某人只需删配置重部署）。
  - 每台节点自己的 REALITY 私钥、Hysteria2 obfs 密码、`acme-dns` 凭据单独放在 `secrets/hosts/<host>.sops.yaml`，**只加密给 admin 和该节点本身**（由节点 SSH host key 派生 age 密钥，构建期自动校验收件人数必须恰好为 2）。
  - 启动前在 `/run/baxian`（内存盘 tmpfs，权限 `0600`）渲染真实配置，不落硬盘、不进 Nix store。
- **证书零全局权限（`acme-dns` 委派）**：
  - 只需在 DNS 为节点配一条 `_acme-challenge.<域名> CNAME <subdomain>.auth.acme-dns.io`。节点上**不存任何 Cloudflare / DNS 服务商 API Token**。
- **双层防 SSRF / 探测内网与云元数据**：
  - 路由层（`modules/proxy-lib.nix`）：强制先 `resolve` 解析域名，拒绝私网 IP、`100.64.0.0/10`（CGNAT / 阿里云元数据 `100.100.100.200`）、`0.0.0.0/8` 和 `::ffff:0:0/96`（防 AAAA IPv4 映射绕过）。
  - 防火墙层（`scripts/egress-guard.sh`）：按 `sing-box` DynamicUser UID 动态加载 `nftables` 表 `inet baxian-egress`，管住 UDP 会话的后续包（内网 UDP 静默丢弃不触发 EPERM 断连，TCP/IPv6 直接 reject，53 端口放行）。
- **默认秒级部署**：
  - 新节点默认 `stats.enable = false`，直接从 `cache.nixos.org` 拉取预编译 `sing-box`，省去低配机器上 15–30 分钟的 Go 源码编译。
- **安全部署与防误回收**：
  - `deploy.sh` 部署前自动检查 `fleet.json` 同步、关键文件已 `git add`、密文校验、小内存保护（`< 0.85 GB` 拒绝本机构建，拦 512 MB / 682 MB 微型实例且不误伤标称 1 GB 实测 ~0.95 GB 的常规 VPS）。
  - 激活前自动登记 `system-manager` profile 与 GC root，避免每周 Nix GC 回收在跑闭包；仅当渲染配置真实变化时才重启 `sing-box`。

---

## 手动快速开始（不想用 AI 引导时）

```bash
# 0. 克隆到本地并断开模板远端（纯本地使用，无需建远程 Git 仓库）
git clone <本仓库地址> my-baxian && cd my-baxian
git remote remove origin

# 1. 初始化站点配置、生成 admin age 密钥与 .sops.yaml、加密生成主用户凭据
./scripts/init.sh --domain yourdomain.com --email you@yourdomain.com --user alice
# ⚠️ 立即把 ~/.config/sops/age/keys.txt 备份到密码管理器！
# 提示：仓库内脚本都会自动使用 ~/.config/sops/age/keys.txt；
# 如需在 macOS 终端手工运行 sops，请加前缀：
#   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops secrets/secrets.sops.yaml
# （或把 export SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt 写入 ~/.zshrc）

# 2. 接入你的 VPS（自动装 Nix、推导 age 公钥、注册 acme-dns、生成主机配置与加密密钥）
./scripts/add-host.sh node1 --ssh ubuntu@203.0.113.10 --key ~/.ssh/id_ed25519 --tag "SG Node 1"

# 3. 按脚本提示在 DNS 控制台配好两条灰云（DNS Only）记录：
#    A      node1.yourdomain.com                 -> <VPS_IP>
#    CNAME  _acme-challenge.node1.yourdomain.com -> <subdomain>.auth.acme-dns.io
#    并在云控制台安全组放行 TCP 443 与 UDP 30000-30030

# 4. 暂存、跑离线总检并本地提交（不需要 git push）
git add -A
./scripts/check-all.sh
git commit -m "chore: init site and add node1"

# 5. 先只构建确认无误，再激活部署
./scripts/deploy.sh node1 --build
./scripts/deploy.sh node1

# 6. 端到端冒烟测试（单节点本机直测 REALITY + Hysteria2）
./scripts/smoke-test.sh node1

# 7. 把 fleet.yaml 里 node1 的 status 改成 live，同步 fleet.json，生成客户端配置
python3 scripts/fleet_yaml.py --write-json
./scripts/client-config.py
# 客户端配置在 build/<你的用户名>/（links.txt / sing-box.json / clash.yaml / uris.txt）
```

---

## 仓库结构

```text
fleet.yaml                     单一事实来源：site 全局配置 + 节点清单 + 告警阈值
fleet.json                     由 scripts/fleet_yaml.py --write-json 生成给 Nix 读取（勿手改）
flake.nix / flake.lock         Nix system-manager 入口与锁定依赖版本
.sops.yaml.example             SOPS 加密规则模板（init.sh 会生成真实 .sops.yaml）
hosts-sm/                      每台节点的代理参数（端口、REALITY 公钥与握手目标、协议开关）
modules/
  base-sm.nix                  时钟同步断言、SELinux 预检、vnstat、关闭 rpcbind
  proxy-options.nix            baxian.proxy.* 选项定义（零硬编码）
  proxy-lib.nix                纯函数配置生成、端口推导、防 SSRF 路由规则
  proxy-sm.nix                 systemd 沙箱、启动前 tmpfs 解密渲染、nftables、Nix GC
  security-sm.nix              CVE 缓解（Copy Fail / PwnKit）与宿主机内核补丁基线
  fleet-report.nix             可选：5 分钟 SSHSIG 签名状态自报（配了 site.fleet_ingest_domain 才启用）
  users.nix                    代理用户清单（开通 / 停用 / 撤销）
secrets/                       SOPS 加密凭据（secrets.sops.yaml 与 hosts/<host>.sops.yaml）
cloudflare/                    可选扩展：订阅 Worker（sub-worker.js）与 Fleet 仪表盘 Worker
scripts/
  init.sh                      一键初始化仓库与密钥体系
  add-host.sh                  接入新节点（或 --rekey 重建密钥）
  deploy.sh / deploy-fleet.sh  单台 / 多台金丝雀部署（均兼容 macOS bash 3.2）
  smoke-test.sh                真实连节点验证出口 IP（支持单机本机测或 --hy2-via 借节点测）
  client-config.py             生成 links.txt / sing-box.json / clash.yaml / uris.txt
  fleet_yaml.py                解析 fleet.yaml、生成/校验 fleet.json、自动挑选 planner/builder
  egress-guard.sh              sing-box 出站防 SSRF nftables 规则脚本
  patch-host.sh                宿主机安全补丁报告、离线更新与安全重启
  audit-log.py / traffic-report.py  访问审计与按用户流量报表（均读取 fleet.yaml SSH 配置）
  check-sanitized.py           安全脱敏与未加密密钥扫描
  check-all.sh                 一键离线总检（脱敏 + 语法 + shellcheck + 全部 Python/Node 单测）
skills/                        内置 4 个 AI Skills（baxian-setup / baxian-users / baxian-ops / baxian-cloudflare）
.agents/skills/ & .claude/skills/  自动发现软链（供 Antigravity / Codex / Claude Code 打开即用）
docs/runbook.md                日常运维、扩缩容、回滚、补丁与排障手册
```

---

## 下一步文档

- **AI 引导搭建**：[skills/baxian-setup/SKILL.md](skills/baxian-setup/SKILL.md)
- **DNS 与各云厂商防火墙速查**：[skills/baxian-setup/references/dns-and-firewall.md](skills/baxian-setup/references/dns-and-firewall.md)
- **可选 Cloudflare 订阅与仪表盘**：[skills/baxian-setup/references/cloudflare-extensions.md](skills/baxian-setup/references/cloudflare-extensions.md)
- **常见问题排障**：[skills/baxian-setup/references/troubleshooting.md](skills/baxian-setup/references/troubleshooting.md)
- **日常运维手册**：[docs/runbook.md](docs/runbook.md)
