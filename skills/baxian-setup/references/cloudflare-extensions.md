# 可选扩展：Cloudflare 订阅 Worker 与 Fleet 监控仪表盘

**单节点本地使用完全不需要本页内容。** 当你希望：
1. 在手机/电脑客户端配一个**自动更新的订阅链接**（换节点或改密码后客户端自动拉新），或
2. 拥有一个带权限保护的 **Fleet 实时状态仪表盘 + 节点离线邮件告警**，

可以按需开启下面两个扩展（均为 Cloudflare 免费额度可覆盖）。

---

## 公共前置准备（两个扩展共用）

1. 域名托管在 Cloudflare DNS。
2. 在 Cloudflare 控制台查看并记下两个公开 ID（非机密）：
   - **Account ID**：任意域名 Overview 右下角
   - **Zone ID**：同页右下角
3. 创建一个**最小权限**的 Cloudflare API Token（My Profile → API Tokens → Create Token → Custom Token）：
   - `Account` → `Workers Scripts` → `Edit`
   - `Zone` → `Workers Routes` → `Edit`（含自定义域名绑定）
   - Zone Resources 限定为你的那一个域名。
4. 创建加密文件 `secrets/admin.sops.yaml`（按 `.sops.yaml` 规则**只有 admin 能解，任何代理节点都解不开**）：
   ```bash
   cp secrets/admin.example.yaml secrets/admin.sops.yaml
   # 用 `openssl rand -hex 24` 生成至少 32 位随机字符串填入 subscription_token
   # 填入上面的 cloudflare_publish_token
   SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops -e -i secrets/admin.sops.yaml
   head secrets/admin.sops.yaml   # 确认看到 ENC[...] 再 git add
   ```
5. 在 `fleet.yaml` 的 `site:` 段填入 `cloudflare_account_id` 和 `cloudflare_zone_id`，运行 `python3 scripts/fleet_yaml.py --write-json`。

---

## 扩展一：Cloudflare 订阅 Worker（`publish-subscriptions.sh`）

让客户端（sing-box / SFI / SFA / Clash Verge / FlClash / Shadowrocket）通过 HTTPS 链接每 24 小时自动同步最新节点列表。

1. 在 `fleet.yaml` 的 `site:` 段填写：
   ```yaml
   sub_domain: sub.yourdomain.com
   sub_worker_name: baxian-sub
   ```
2. 同步 JSON 并提交：
   ```bash
   python3 scripts/fleet_yaml.py --write-json
   ```
3. 发布订阅：
   - 如果由 AI 助手执行，**务必加 `--no-print-links`** 防止含 token 的订阅地址打印在对话里：
     ```bash
     ./scripts/publish-subscriptions.sh --no-print-links
     ```
   - 你自己在本机终端查看订阅链接：
     ```bash
     ./scripts/publish-subscriptions.sh --links
     ```
4. 之后每次增删节点或改配置，重新跑一遍 `./scripts/publish-subscriptions.sh` 即可。

> **安全说明**：订阅内容与 `TOKEN` 全部存在 Cloudflare Worker 的加密 Secret 绑定中；错误 token 一律返回 404。如果怀疑订阅链接泄露，在 `secrets/admin.sops.yaml` 里换一个新 `subscription_token` 重新发布，旧链接立即失效。

---

## 扩展二：Cloudflare Fleet 监控仪表盘（`publish-fleet-dashboard.sh`）

各节点每 5 分钟通过本机 SSH host key 签名上报系统负载、内存、磁盘、vnstat 流量、证书到期、服务状态与出站防 SSRF 表状态到 D1，并在 Cloudflare Access 保护的网页上展示。

### 一次性控制台准备（人工操作）

> **本机依赖**：发布仪表盘脚本 `publish-fleet-dashboard.sh` 会在上传前运行 Node 验签自测（`scripts/test-fleet-sshsig.mjs`），需本机安装 `node`（macOS：`brew install node`）。

1. **建 D1 数据库**：Cloudflare 控制台 → Storage & Databases → D1 → Create database（如 `baxian-fleet`），记下 **Database ID (UUID)**。表结构会在 Worker 首次运行时自动建好。
2. **建 Cloudflare Access 应用**（Zero Trust → Access → Applications → Add an application → Self-hosted）：
   - Application domain：`fleet.yourdomain.com`
   - Policy：Allow，规则设为 Emails = 你的邮箱（One-time PIN 登录即可，会话可设 1 个月）
   - 记下：
     - **Team domain**：例如 `https://your-team.cloudflareaccess.com`
     - **Application Audience (AUD) Tag**
   - *注意*：`fleet-ingest.yourdomain.com` **不要**加到 Access 里（节点靠 SSH host key 签名认证，不走浏览器登录）。
3. **填写 `fleet.yaml` 的 `site:` 段**：
   ```yaml
   fleet_domain: fleet.yourdomain.com
   fleet_ingest_domain: fleet-ingest.yourdomain.com
   fleet_worker_name: baxian-fleet
   fleet_d1_id: "<D1 UUID>"
   access_team: "https://your-team.cloudflareaccess.com"
   access_aud: "<AUD Tag>"
   ```
4. **同步 JSON、本地提交并重新部署节点**（让节点开启 `baxian-fleet-report.timer`；若绑定了自己的远程 Git 仓库也一并 `git push`，否则 `publish-fleet-dashboard.sh` 会自动用本地 `HEAD` 作为目标版本）：
   ```bash
   python3 scripts/fleet_yaml.py --write-json
   git add fleet.yaml fleet.json
   git commit -m "feat: configure fleet dashboard"
   # 如果绑定了自己的远程仓：git push
   ./scripts/deploy.sh <节点名>       # 单节点（多节点用 ./scripts/deploy-fleet.sh --all）
   ```
5. **发布仪表盘 Worker**：
   ```bash
   ./scripts/publish-fleet-dashboard.sh
   ```
   脚本会自动校验 `fleet.yourdomain.com` 已被 Access 拦下（返回 302 到登录页），以及 `fleet-ingest.yourdomain.com` 拒绝 GET 页面请求（返回 404）。

### 可选：离线邮件告警（Resend）

如果希望节点离线超过 30 分钟或证书快过期时收到邮件通知：

1. 在 [Resend](https://resend.com/) 添加一个**独立发件子域名**（例如 `alert.yourdomain.com`）并按提示在 Cloudflare DNS 加 SPF / DKIM / 退信 MX 记录。
   - **重要**：不要在根域名开 Cloudflare Email Routing，避免接管你原本的企业邮/个人邮 MX！
2. 在 Resend 创建一个 `Sending access` 的 API Key，限定只能从 `alert.yourdomain.com` 发信。
3. 在 `fleet.yaml` 的 `site:` 段填入 `alert_from`（如 `fleet@alert.yourdomain.com`）和 `alert_to`（你的收件邮箱），同步 `fleet.json`、提交并更新 Worker 环境变量：
   ```bash
   python3 scripts/fleet_yaml.py --write-json
   git add fleet.yaml fleet.json && git commit -m "feat: configure fleet alert email"
   ./scripts/publish-fleet-dashboard.sh --no-probe
   ```
4. 在本机终端运行：
   ```bash
   ./scripts/set-fleet-alert-key.sh
   ```
   按提示无回显粘贴 Resend API Key。脚本会先发一封测试邮件确认通畅，再把 Key 存为 Worker 加密变量 `RESEND_API_KEY`（不入库、不落盘）。
