---
name: baxian-cloudflare
description: 可选 Cloudflare 扩展配置向导：独立开启 Cloudflare Worker 订阅链接（供手机/电脑一键自动更新节点），或部署受 Cloudflare Zero Trust 保护的 Fleet 状态监控仪表盘与可选 Resend 离线邮件告警。全程遵守零明文凭据红线与门禁 5 确认。
---

# baxian-cloudflare —— 可选 Cloudflare 订阅与监控仪表盘

本 Skill 对应 [cloudflare-extensions.md](../baxian-setup/references/cloudflare-extensions.md)，两项扩展彼此完全独立，**单节点或多节点均可按需开启其中一项或两项**（Cloudflare Worker 本身需要一个托管在 Cloudflare 的域名来绑定 `sub.*` / `fleet.*`，后端代理节点既可以是域名模式也可以是纯 IP 模式）。

## 绝对安全红线与门禁 5

1. **零明文输出**：
   - 绝对不要打印 Cloudflare API Token、`secrets/admin.sops.yaml` 解密值、Resend API Key、或包含真实 token 的完整订阅链接。
   - 发布订阅时**一律**传 `--no-print-links`：`./scripts/publish-subscriptions.sh --no-print-links`。
2. **门禁 5（外部云资源确认）**：
   - 凡涉及写入 Cloudflare Workers、绑定自定义域名、修改 D1/Access、或调用 `publish-subscriptions.sh` / `publish-fleet-dashboard.sh` / `set-fleet-alert-key.sh`，必须先说明操作范围并获得用户明确确认后再执行。

---

## 入口：先确认用户要开哪一项

如果用户没有明说，先简短问清要开哪一项：
1. **自动订阅链接（推荐给想在手机上点一下刷新节点的用户）**：只需要一个 Cloudflare 托管域名 + 1 个受限 API Token，无需 D1 或 Zero Trust。
2. **状态监控仪表盘（看节点在线状态、证书到期、月流量，可选离线邮件告警）**：需要 Cloudflare D1 + Zero Trust Access（邮箱验证码登录）。

完整配置参数、Token 最小权限清单与操作细则以 [cloudflare-extensions.md](../baxian-setup/references/cloudflare-extensions.md) 为准。

---

## 扩展 A：Cloudflare Worker 订阅链接

1. **前置确认**：检查用户域名是否已接入 Cloudflare DNS，以及 `secrets/admin.sops.yaml` 是否已配置（若未配置，按参考手册引导用户创建最小权限 Token 与 32 位以上 `subscription_token`，并由用户在本机终端用 `sops` 仅加密给 admin 存入 `secrets/admin.sops.yaml`；**不要**让用户把 Token 直接粘贴进聊天）。
2. **配置 `fleet.yaml` 的 `site:` 字段**：填入 `cloudflare_account_id`、`cloudflare_zone_id`、`sub_domain`（如 `sub.<域名>`）和 `sub_worker_name`（如 `baxian-sub`）→ 运行 `python3 scripts/fleet_yaml.py --write-json` → 跑 `./scripts/check-all.sh` → 本地 `git commit`。
3. **【门禁 5 确认】**后发布（严禁省略 `--no-print-links`）：
   ```bash
   ./scripts/publish-subscriptions.sh --no-print-links
   ```
4. 告诉用户怎样在**自己的本机终端**查看订阅链接（不要由 AI 运行 `--links` 或打印链接）：
   ```bash
   ./scripts/publish-subscriptions.sh --links
   ```
   并参考 [客户端安装与导入指南](../baxian-setup/references/client-setup.md) 用大白话告诉用户这 3 条链接（`.../clash`、`.../singbox`、`.../uris`）分别粘贴进手机/电脑的哪个软件里。

---

## 扩展 B：Fleet 状态监控仪表盘（+ 可选离线邮件告警）

1. **检查本机依赖**：确认已安装 `node`（`publish-fleet-dashboard.sh` 上传前会运行 `scripts/test-fleet-sshsig.mjs` 验签自测）。
2. **引导用户在 Cloudflare 控制台完成一次性准备**（详细步骤见参考手册）：
   - 建 D1 数据库，记下 Database ID；
   - 在 Zero Trust → Access → Applications 建 Self-hosted 应用保护 `fleet.<域名>`（Include Emails 仅填自己的邮箱，不要加 `Everyone`；**不要**把 `fleet-ingest.<域名>` 加进 Access），记下 Team domain 与 AUD Tag。
3. **更新 `fleet.yaml` 的 `site:` 字段**：填入 `cloudflare_account_id`、`cloudflare_zone_id`、`fleet_domain`、`fleet_ingest_domain`、`fleet_worker_name`、`fleet_d1_id`、`access_team`、`access_aud` → 跑 `python3 scripts/fleet_yaml.py --write-json` → `./scripts/check-all.sh` → 本地 `git commit`（若用户绑定了自己的远程仓再 `git push`）。
4. **【门禁 4 确认】**重新部署节点，启用 5 分钟 SSHSIG 状态自报定时器：
   - 单节点：`./scripts/deploy.sh '<host>'`
   - 多节点：`./scripts/deploy-fleet.sh --all`
5. **【门禁 5 确认】**发布仪表盘 Worker：
   ```bash
   ./scripts/publish-fleet-dashboard.sh
   ```
   确认脚本内置探针通过（`fleet.<域名>` 返回 302 跳转 Access 登录，`fleet-ingest.<域名>` 拒绝 GET 返回 404）。
6. **可选离线邮件告警（Resend）**：仅在用户主动需要时，按参考手册配置独立发件子域名，并在 `fleet.yaml` 的 `site:` 段填入 `alert_from` / `alert_to` → 先同步 `python3 scripts/fleet_yaml.py --write-json` 并提交 → 拿到门禁 5 确认后重跑 `./scripts/publish-fleet-dashboard.sh --no-probe`（先把 `ALERT_FROM` / `ALERT_TO` 写入 Worker 环境变量）→ 最后由用户在**本机终端**交互运行 `./scripts/set-fleet-alert-key.sh`（无回显输入 Resend Key）。
