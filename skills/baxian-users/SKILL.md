---
name: baxian-users
description: 管理 baxian 代理用户与客户端配置：新增亲友/临时用户（可选到期日）、停用或撤销用户、生成或重新导出 sing-box / Clash / Shadowrocket 客户端配置，以及按需查看单节点或多节点的流量与访问审计。全程零明文密钥输出。
---

# baxian-users —— 用户与客户端配置管理

你正在帮用户管理本仓库里的代理用户（开通、修改、到期停用、彻底撤销）或重新生成客户端配置文件。

## 绝对安全红线

1. **严禁打印任何凭据或客户端配置内容**：不要 `cat`、`head` 或回显 `secrets/secrets.sops.yaml` 解密值、`$HOME/.config/sops/age/keys.txt`、`build/<user>/*` 文件内容，或带真实 token 的订阅链接。
2. 生成完客户端配置后，**只汇报文件路径和节点数量**（例如 `build/bob/sing-box.json`、`build/bob/clash.yaml`、`build/bob/links.txt`），由用户自己打开或经加密通道发给对方。
3. 写入远端服务器（`deploy.sh` / `deploy-fleet.sh`）或发布云端订阅（`publish-subscriptions.sh`）前，**必须先获得用户明确确认**（门禁 4 / 门禁 5）。

---

## 常见场景与执行步骤

### 场景 1：新增用户（普通用户或临时用户）

1. **向用户确认最少信息**：
   - 用户名（须以字母或下划线开头，仅字母/数字/下划线/连字符，如 `bob`）
   - 可选：到期提醒日期（`YYYY-MM-DD`，默认不填；**务必告知用户：`expires` 仅作记录与提醒，不会自动断连**，到期后需按「场景 2」把该用户设为 `enable = false;` 并重新部署才会生效）、备注（`note`）、是否需要独立端口（`dedicatedInbound`，绝大多数人填 `false` 即可；**注意：`dedicatedInbound = true` 依赖域名 + Hysteria2，无域名纯 IP 节点不可开启**）
2. **编辑 `modules/users.nix`**，在 `baxian.proxy.users = { ... };` 内追加该用户块（默认开启 `[ "reality" "hysteria2" ]`：**无域名纯 IP 节点仅 `reality` 生效，因此 `protocols` 必须包含 `"reality"`**；保留 `"hysteria2"` 可在日后升级域名时自动生效）：
   ```nix
   bob = {
     protocols = [ "reality" "hysteria2" ];
     dedicatedInbound = false;
     expires = "2026-12-31"; # 可选：仅作记录提醒，不会自动失效
     note = "朋友临时使用";
   };
   ```
3. **静默生成并直接加密写入 `secrets/secrets.sops.yaml`**（**务必带 `--write-sops`**；不带 `--write-sops` 会把明文打印到 stdout，**禁止**在 AI 对话中裸跑）：
   ```bash
   ./scripts/keygen.sh --user '<用户名>' --write-sops
   ```
   - 脚本在内存中生成随机凭据并经 `sops` 加密合并进 `secrets/secrets.sops.yaml`，明文既不落盘也不打印；若该用户凭据已存在则会保留未动。
4. **离线总检并本地提交**：
   ```bash
   git add modules/users.nix secrets/secrets.sops.yaml
   ./scripts/check-all.sh
   git commit -m "feat: add user <用户名>"
   ```
5. **【人工门禁 4：确认部署生效】**：向用户说明将更新哪些节点，拿到同意后部署：
   - 单节点：`./scripts/deploy.sh '<host>'`
   - 多节点：`./scripts/deploy-fleet.sh --all`
   - （仅凭据变化时 `deploy.sh` 会自动增量渲染并校验后再重启 `sing-box`。）
6. **生成该用户的客户端配置**（绝不打印内容！）：
   ```bash
   ./scripts/client-config.py '<用户名>'
   ```
   - 只把 `build/<用户名>/` 里的文件清单和节点数量发给用户，不要只甩路径：按对方使用的手机（iPhone / Android）和电脑（Mac / Windows）系统，参考 [客户端安装与导入指南](../baxian-setup/references/client-setup.md) 给出可直接转发给亲友的大白话安装、导入、开开关步骤，并提醒经 AirDrop 或加密通道传输、导入后顺手删记录。
   - *说明*：Cloudflare 订阅 Worker（`publish-subscriptions.sh`）默认只发布 `SUB_USER`（即主用户 `site.default_user`），不会为新加的亲友生成独立订阅，直接发 `build/<用户名>/` 配置文件即可。

---

### 场景 2：停用或彻底撤销用户

- **临时停用（保留凭据，方便以后恢复；到期停用也走此流程）**：
  1. 在 `modules/users.nix` 该用户块中设置 `enable = false;`。
  2. `git add modules/users.nix` → 跑 `./scripts/check-all.sh` → 本地 `git commit`。
  3. 拿到门禁 4 确认后重新部署（`deploy.sh <host>` 或 `deploy-fleet.sh --all`）；`sing-box` 重载后该用户立即断连。
- **彻底撤销（不再使用）**：
  1. 从 `modules/users.nix` 删除该用户块。
  2. 提示用户在自己的本机终端（不要在 AI 对话内）运行 `SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops secrets/secrets.sops.yaml` 删掉 `users.<用户名>` 键。
  3. `git add modules/users.nix secrets/secrets.sops.yaml` → 跑 `./scripts/check-all.sh` → 本地 `git commit` → 门禁 4 确认后重新部署。

---

### 场景 3：重新生成客户端配置

当节点列表、域名或用户参数更新后：

```bash
./scripts/client-config.py              # 仅为默认主用户（fleet.yaml 的 site.default_user）生成
./scripts/client-config.py '<用户名>'   # 为指定单个用户生成（亦兼容 --user '<用户名>'）
```

- 如需为多个启用用户刷新，按用户名逐个运行即可。
- 汇报 `build/<用户名>/` 下生成的文件路径与可用节点数即可，绝不打印文件内容。
- 参考 [客户端安装与导入指南](../baxian-setup/references/client-setup.md) 提醒用户如何安全传到手机并重新导入（`build/` 已被 `.gitignore` 忽略，优先走 AirDrop / 端到端加密通道，导入后删原文件；如果主用户已开启 `/baxian-cloudflare`，重新发布订阅后客户端点更新即可）。

---

### 场景 4：查看流量统计与访问审计（只读，可选）

- **按用户流量报表**：
  ```bash
  ./scripts/traffic-report.py
  ```
  > 注意：需在对应 `hosts-sm/<host>.nix` 中开启 `stats.enable = true` 才会记录按人头流量（默认关闭以命中预编译缓存）。
- **访问审计日志**：
  ```bash
  ./scripts/audit-log.py
  ```
  > 注意：需在对应 `hosts-sm/<host>.nix` 中开启 `baxian.proxy.auditLog = true` 才会记录按用户访问目标（默认关闭）。
  - 均为只读 SSH 查询，直接汇总可读结果即可；不要把系统密钥或配置打印出来。
