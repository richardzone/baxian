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

### 场景 1：新增用户（普通用户或带过期时间的临时用户）

1. **向用户确认最少信息**：
   - 用户名（须以字母或下划线开头，仅字母/数字/下划线/连字符，如 `bob`）
   - 可选：到期日期（`YYYY-MM-DD`，默认永久不填）、备注（`note`）、是否需要独立端口（`dedicatedInbound`，绝大多数人填 `false` 即可）
2. **编辑 `modules/users.nix`**，在 `baxian.proxy.users = { ... };` 内追加该用户块（参考仓库里主用户的写法，默认开启 `[ "reality" "hysteria2" ]`）：
   ```nix
   bob = {
     protocols = [ "reality" "hysteria2" ];
     dedicatedInbound = false;
     expires = "2026-12-31"; # 可选，无到期日则省略或填 null
     note = "朋友临时使用";
   };
   ```
3. **生成并加密该用户随机凭据**（脚本不会在终端打印明文）：
   ```bash
   ./scripts/keygen.sh --user '<用户名>'
   ```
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
   ./scripts/client-config.py --user '<用户名>'
   ```
   只把 `build/<用户名>/` 里的文件清单和导入建议发给用户。如果用户开启了 Cloudflare 订阅 Worker，再询问是否需要运行 `./scripts/publish-subscriptions.sh --no-print-links`（门禁 5）。

---

### 场景 2：停用或彻底撤销用户

- **临时停用（保留凭据，方便以后恢复）**：
  1. 在 `modules/users.nix` 该用户块中设置 `enable = false;`。
  2. 跑 `./scripts/check-all.sh` → 本地 `git commit`。
  3. 拿到门禁 4 确认后重新部署（`deploy.sh <host>` 或 `deploy-fleet.sh --all`）；`sing-box` 重载后该用户立即断连。
- **彻底撤销（不再使用）**：
  1. 从 `modules/users.nix` 删除该用户块。
  2. 提示用户可在本地终端用 `SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops secrets/secrets.sops.yaml` 删掉 `users.<用户名>` 键（或在用户同意下由脚本无回显删除）。
  3. 跑 `./scripts/check-all.sh` → 本地 `git commit` → 门禁 4 确认后重新部署。

---

### 场景 3：重新生成客户端配置

当节点列表、域名或用户参数更新后：

```bash
./scripts/client-config.py                 # 为所有启用用户生成
./scripts/client-config.py --user '<名>'   # 只为单个用户生成
```

- 汇报 `build/<用户名>/` 下生成的文件路径与可用节点数即可，绝不打印文件内容。
- 提醒用户：`build/` 已被 `.gitignore` 忽略，发给手机或其他设备请走 AirDrop / 端到端加密通道。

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
  - 均为只读 SSH 查询，直接汇总可读结果即可；不要把敏感目标地址以外的系统密钥或配置打印出来。
