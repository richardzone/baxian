# AGENTS.md —— 给在本仓库协作的 AI Agent

本仓库是基于 `baxian` 的个人自建代理节点仓库：用 Nix `system-manager` 在现有 Linux VPS 上声明式管理 `sing-box`（VLESS+REALITY + Hysteria2 端口跳跃），用 `sops + age` 按主机隔离加密密钥。
请默认跟随用户使用的语言沟通（未指定时使用简体中文），**默认按单节点工作流推进**（建议把模板远端改为只读 `upstream` 方便日后拉取更新；支持无域名纯 IP 直连和有域名双协议两种模式）。按用户意图优先调用内置 Skills（已通过 `.agents/skills/` 与 `.claude/skills/` 自动发现）：

| 用户意图 | 优先调用的 Skill |
|---|---|
| 首次初始化、从零搭节点、接入第一台 VPS | [skills/baxian-setup/SKILL.md](skills/baxian-setup/SKILL.md) |
| 给亲友开账号、临时过期账号、停用/撤销、导出客户端配置、查流量/审计 | [skills/baxian-users/SKILL.md](skills/baxian-users/SKILL.md) |
| 排障/连不上、冒烟测试、打系统补丁、重装 `--rekey`、回滚、加第 2+ 台节点 | [skills/baxian-ops/SKILL.md](skills/baxian-ops/SKILL.md) |
| 开启 Cloudflare 自动订阅链接、Fleet 状态监控面板、离线邮件告警 | [skills/baxian-cloudflare/SKILL.md](skills/baxian-cloudflare/SKILL.md) |

---

## 一、绝对红线（任何情况下不得违反）

1. **零明文密钥输出**：
   - 绝对不要读取并打印 `~/.config/sops/age/keys.txt` 的私钥内容、`sops -d` 解密后的明文、`secrets/*.sops.yaml` 解密值、`build/<user>/*` 客户端配置文件内容、Cloudflare API Token、Resend API Key、或包含真实 token 的订阅链接。
   - 比较客户端配置前后变化时只比较 SHA-256 哈希；发布订阅时一律传 `--no-print-links`（`./scripts/publish-subscriptions.sh --no-print-links`）。
   - 生成完 `build/<user>/` 后，只告诉用户本地文件路径和节点数，让用户自行打开或导入客户端。
2. **绝不擅自中断线上服务或改云资源**：
   - 未经用户**明确确认**，不得执行任何会写入远端服务器、重启服务、改防火墙、重启机器或调用外部云 API 的命令。
   - 只读探测（本机检查、`dig`、`./scripts/check-all.sh`、`./scripts/patch-host.sh <host>` 默认只读报告）可以直接执行。
3. **禁止提交未加密凭据**：
   - 任何提交前必须跑 `./scripts/check-all.sh`（内置 `scripts/check-sanitized.py` 检查），确认无未加密 secrets、无明文私钥、`fleet.json` 已与 `fleet.yaml` 同步。

---

## 二、AI 自动执行 vs 人工确认门禁

| 类别 | 具体事项 | 方式 |
|---|---|---|
| **AI 可直接执行** | 运行 `./scripts/install-deps.sh --check` / `--dry-run` 检查本机工具与仓库状态、跑 `./scripts/check-all.sh`、读写仓库配置文件、跑 `fleet_yaml.py --write-json`、跑 `./scripts/init.sh`（非交互参数）、`dig` 校验 DNS 记录、生成本地 `build/<user>/` 配置（不打印内容） | 自动执行并汇报摘要 |
| **本机工具安装** | 运行 `./scripts/install-deps.sh --yes` 安装缺失本机工具 | **先说明将安装的工具清单，获用户确认后执行** |
| **门禁 1：私钥备份** | 首次生成 `~/.config/sops/age/keys.txt` 后 | **停下**，提醒用户备份到密码管理器并确认完成 |
| **门禁 2：DNS 配置（仅域名模式）** | 新增节点 A/AAAA 记录、`_acme-challenge.<域名>` CNAME（必须灰云 / DNS Only）；纯 IP 模式跳过 | **停下**，给出准确记录值，等用户配好后用 `dig` 实测通过再继续 |
| **门禁 3：云安全组** | 在云厂商控制台放行 `443/tcp`（纯 IP 模式只需这一条；域名模式再放行 `30000-30030/udp`） | **停下**，等用户确认已放行 |
| **门禁 4：远端写入与部署** | `add-host.sh`（会装 Nix）、`deploy.sh`、`deploy-fleet.sh`、`patch-host.sh --apply/--reboot` | **先向用户说明目标节点、改动范围及是否重启 `sing-box`，获得明确同意后再执行** |
| **门禁 5：外部云扩展（可选）** | `publish-subscriptions.sh`、`publish-fleet-dashboard.sh`、`set-fleet-alert-key.sh`、修改 Cloudflare Access/D1/Resend | **获得明确同意后再执行** |

---

## 三、数据单一事实来源与常见防踩坑

1. **`fleet.yaml` 是单一事实来源**：
   - 站点全局配置（`site.*`）与节点元数据（架构、域名/IP、`status`、SSH 别名、`host_key`）全部在 `fleet.yaml` 维护。
   - 每次修改 `fleet.yaml` 后必须运行：
     ```bash
     python3 scripts/fleet_yaml.py --write-json
     ```
     并将 `fleet.yaml` 与 `fleet.json` 一起 `git add` / 提交。
   - 不要手改 `fleet.json`，不要在 `hosts-sm/*.nix` 里重复写 `domain` 或 `status`。
2. **`deploy.sh` 只同步 git 已跟踪的文件**：
   - 新增或修改配置后，务必先 `git add` 再部署；`deploy.sh` 已内置 `fleet.json` 同步检查与关键文件 git 跟踪检查。
3. **默认关闭 `stats.enable`（避免长时间源码编译）**：
   - `modules/proxy-options.nix` 默认 `stats.enable = false`，直接命中 `cache.nixos.org` 预编译二进制。
   - 除非用户明确要求按人头流量统计（`traffic-report.py`）且构建机内存 + swap 充足，不要把 `stats.enable` 改成 `true`。
4. **小内存机器（`< 0.85 GB` RAM）防 OOM**：
   - `shape.ram_gb < 0.85` 的微型实例（如 512 MB / 682 MB；标称 1 GB 实测 ~0.95 GB 不受影响）不要本机构建或求值，使用 `--builder <同架构大内存节点>`；多节点部署用 `./scripts/deploy-fleet.sh`。
   - 推导 age 公钥时 `add-host.sh` 优先使用本机 `ssh-to-age`，未安装时直接走内置纯 Python 零依赖实现，不在微型实例上跑 `nix run`。
5. **macOS bash 3.2 兼容**：
   - 本仓库所有 `scripts/*.sh` 必须通过 macOS 系统自带 `/bin/bash -n` 检查，不使用 bash 4+ 专属语法（如 `declare -A`）。
6. **Oracle Linux 8 / SELinux**：
   - `hosts-sm/<host>.nix` 需加 `system-manager.allowAnyDistro = true;`（`add-host.sh` 会自动检测写入）。
   - systemd unit 调用的脚本必须用 `writeShellScriptBin` 或 `writeShellApplication`（放在 `bin/` 下标为 `bin_t`），避免 `203/EXEC`。
7. **时钟同步**：
   - REALITY 强校验时间戳（允许偏差约 1 分钟），时钟未同步会导致握手静默失败；`base-sm.nix` 已设部署前断言。

---

## 四、提交前与部署前必跑检查

每次修改代码、配置或脚本后，运行一键总检：

```bash
./scripts/check-all.sh
```

要求全部通过（退出码 0）。如果某项因本机缺少工具（如 `sing-box`）被跳过，必须如实告知用户，不可谎称已通过。

部署到真机后，按顺序验证：
1. `./scripts/deploy.sh <host> --build`（确认构建和假凭据 `sing-box check` 通过）
2. `./scripts/deploy.sh <host>`（激活并确认 `sing-box`、`baxian-firewall`、`baxian-sysctl` 全部 `active` 且 PID 稳定）
3. `./scripts/smoke-test.sh <host>`（真实连接并核对出口 IP；纯 IP 模式自动仅测 REALITY，域名模式下如本机网络拦 UDP 可加 `--hy2-via <另一台节点>` 或先 `--no-hy2` 验证 REALITY）
