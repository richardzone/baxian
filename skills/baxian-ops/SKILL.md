---
name: baxian-ops
description: 日常运维与排障向导：运行冒烟测试、排查代理连不上/Hysteria2 超时/证书签发失败/SELinux 或小内存 OOM、给服务器检查并安装系统安全补丁、重装系统后执行 --rekey、回滚到上一代配置，以及扩容第 2+ 台节点与多节点金丝雀部署。
---

# baxian-ops —— 日常运维、排障与扩容

你正在协助用户排查节点问题、维护服务器安全更新、回滚故障版本，或从单节点平滑扩容到多节点。

## 沟通原则与安全护栏

1. **先只读诊断，再动手修改**：先跑本机只读探测、DNS 检查或只读 SSH 状态查询，定位根因后再给清晰方案。
2. **严禁输出任何敏感明文**：不要打印 `/run/baxian/config.json`、`secrets/*.sops.yaml` 解密值、私钥或客户端配置内容。
3. **远端写入一律走门禁 4**：凡涉及 `add-host.sh`、`deploy.sh`、`deploy-fleet.sh`、`patch-host.sh --apply/--reboot` 或在 VPS 上执行回滚/重启，必须先向用户说明目标节点、改动与影响，拿到明确同意再执行。

---

## 常见场景

### 场景 1：代理连不上 / 排障诊断

参考 [troubleshooting.md](../baxian-setup/references/troubleshooting.md) 与仓库根目录的 `docs/runbook.md`，按以下只读顺序快速定位：

1. **先跑端到端冒烟测试**：
   ```bash
   ./scripts/smoke-test.sh '<host>'
   ```
   - 若本机网络（公司网 / WARP）拦截非 443 UDP，先测 `./scripts/smoke-test.sh '<host>' --no-hy2` 判断 REALITY 是否正常；有第 2 台节点时可用 `--hy2-via '<other>'` 借机复测。
2. **核对 DNS 与端口**：
   ```bash
   dig +short A '<host>.<根域名>' @1.1.1.1
   dig +short CNAME '_acme-challenge.<host>.<根域名>' @1.1.1.1
   ```
   - 若 A 记录返回了 Cloudflare CDN IP（误开橙云），提醒用户去 DNS 控制台切回灰云（DNS Only）。
3. **只读查看节点服务与日志**（绝对不要 `cat /run/baxian/config.json`）：
   ```bash
   ssh '<host>' 'systemctl is-active sing-box baxian-firewall baxian-sysctl; sudo journalctl -u sing-box -n 40 --no-pager'
   ```
   - 重点排查：时钟偏差（REALITY 强校验时间）、ACME DNS-01 证书是否已签出、云安全组是否放行 `TCP 443` / `UDP 30000-30030`、SELinux 规则或小内存 OOM。

---

### 场景 2：宿主机系统安全补丁（只读检查 → 确认后打补丁）

1. **只读检查**（可自动执行，不会修改服务器）：
   ```bash
   ./scripts/patch-host.sh '<host>'
   ```
2. 向用户汇报：待更新安全包数量、当前内核 vs 基线、是否需要重启。
3. **拿到门禁 4 确认后**再按需执行：
   ```bash
   ./scripts/patch-host.sh '<host>' --apply
   # 如需内核生效且用户明确同意短暂断连：
   ./scripts/patch-host.sh '<host>' --reboot
   ```

---

### 场景 3：VPS 重装系统后恢复（`--rekey`）

VPS 重装系统后 SSH host key 会变化，导致节点无法解密自己的 `secrets/hosts/<host>.sops.yaml`：

1. 让用户清理本机旧指纹并手工确认新指纹：
   ```bash
   ssh-keygen -R '<真实IP或域名>'
   ssh '<host>' 'sudo -n true'
   ```
2. 拿到门禁 4 确认后运行：
   ```bash
   ./scripts/add-host.sh '<host>' --rekey
   ```
   脚本会自动更新 `.sops.yaml` 中该节点的 age 公钥、重加密 `secrets/hosts/<host>.sops.yaml`、更新 `fleet.yaml` / `fleet.json`。
3. 跑 `./scripts/check-all.sh` → 本地 `git commit` → 重新 `./scripts/deploy.sh '<host>'` → `./scripts/smoke-test.sh '<host>'`。

---

### 场景 4：回滚到上一版配置

如果新部署导致异常，按仓库根目录 `docs/runbook.md` 流程执行（需门禁 4 确认）：
- **方式 A（推荐，从本机 Git 回滚）**：`git revert <commit>` → `./scripts/check-all.sh` → `./scripts/deploy.sh '<host>'`。
- **方式 B（紧急在节点回切上一代 Nix profile）**：先只读查看目标机 `/nix/var/nix/profiles/system-manager-profiles/` 下历史 generation 指向的真实 `/nix/store/...` 路径，经用户确认后从本机执行：
  ```bash
  ./scripts/deploy.sh '<host>' --activate '<上一代 /nix/store/... 路径>'
  ./scripts/smoke-test.sh '<host>'
  ```
  > 不要绕过 `deploy.sh --activate` 直接手跑远端 `bin/activate`，否则会跳过 GC root 登记、SELinux `restorecon`、`baxian-render-config --check` 重启和 PID 稳定性自检。

---

### 场景 5：扩容第 2+ 台节点 / 多节点金丝雀部署

1. 用 `add-host.sh` 接入新节点（步骤与 `baxian-setup` Phase 3–6 一致）：
   ```bash
   ./scripts/add-host.sh '<host2>' --ssh '<user@ip>' [--port '<端口>'] --key '<私钥路径>' --tag '<展示名>'
   ```
2. 配好新节点的 DNS（A + `_acme-challenge` CNAME，灰云）和云安全组 → `git add` + `./scripts/check-all.sh` + `git commit`。
3. 拿到门禁 4 确认后，先单独部署并冒烟验证新节点：
   ```bash
   ./scripts/deploy.sh '<host2>' --build && ./scripts/deploy.sh '<host2>'
   ./scripts/smoke-test.sh '<host2>'
   ```
4. 将 `fleet.yaml` 中 `<host2>` 改为 `status: live` → `python3 scripts/fleet_yaml.py --write-json` → `git commit` → `./scripts/client-config.py`。
5. 以后多台节点统一升级时，直接用金丝雀部署脚本（自动挑大内存节点求值、先金丝雀冒烟再并行其余）：
   ```bash
   ./scripts/deploy-fleet.sh --all
   ```
   > 内存 `< 0.85 GB` 的微型实例不要本机构建，单台部署加 `--builder <同架构大内存节点>`，或直接走 `deploy-fleet.sh`。

---

### 场景 6：升级上游模板、`flake.lock` 或节点下线 / 灾备

详细命令见仓库根目录 `docs/runbook.md` 第 9–10 节：
- **拉取上游 `baxian` 更新**：`git fetch upstream && git merge upstream/main` → `./scripts/check-all.sh` → 门禁 4 确认后部署。
- **升级 `sing-box` / `nixpkgs`（更新 `flake.lock`）**：本机无 Nix 时可在目标 VPS 的 `~/baxian` 上跑 `nix flake update` 后将 `flake.lock` 拷回本机提交，再先 `--build` 确认预编译缓存与 `sing-box check` 通过后再激活。
- **节点下线或疑似泄露**：从 `.sops.yaml` 移除该节点锚点 → 先跑 `sops updatekeys -y secrets/secrets.sops.yaml`（移除收件人）→ 再跑 `sops rotate -i secrets/secrets.sops.yaml`（轮换数据密钥）→ 轮换共享用户凭据并部署其余节点。
