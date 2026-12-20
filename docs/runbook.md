# 运维手册（Runbook）

本手册面向日常运维：扩缩容节点、管理用户、版本回滚、宿主机安全补丁与可选 Cloudflare 扩展。所有脚本均设计为幂等——中途断网重跑同一条命令即可继续。

---

## 1. 接入新节点

支持「无域名纯 IP 模式（仅 VLESS + REALITY，零 DNS）」与「有域名双协议模式（REALITY + Hysteria2）」。

```bash
# 1) 接入：配置 SSH 别名、目标机装 Nix、推导 age 公钥并更新 .sops.yaml、
#    生成加密凭据、生成 hosts-sm/<host>.nix 与 fleet.yaml 条目（status: pending）
#    - 无域名纯 IP 模式（当 site.base_domain 为空时可省略 --ip-only；跳板/域名 SSH 可加 --ip <公网IP>）：
./scripts/add-host.sh node2 --ssh ubuntu@203.0.113.20 --key ~/.ssh/id_ed25519 --tag "JP Node 2" --ip-only
#    - 有域名双协议模式（额外生成 obfs + acme-dns 账号）：
# ./scripts/add-host.sh node2 --ssh ubuntu@203.0.113.20 --key ~/.ssh/id_ed25519 --tag "JP Node 2"

# 2) 云防火墙与 DNS：
#    - 纯 IP 模式：跳过 DNS，只需在云控制台放行 TCP 443
#    - 域名模式：放行 TCP 443 + UDP 30000-30030，并在 DNS 控制台配好两条灰云（DNS Only）记录：
#        A      node2.<base_domain>                 -> <VPS_IP>
#        CNAME  _acme-challenge.node2.<base_domain> -> <subdomain>.auth.acme-dns.io

# 3) 暂存、跑离线总检并提交
git add -A
./scripts/check-all.sh
git commit -m "feat: add node2"

# 4) 先构建不激活（微型实例加 --builder <同架构大内存节点>）
./scripts/deploy.sh node2 --build

# 5) 激活部署
./scripts/deploy.sh node2

# 6) 冒烟测试（纯 IP 模式自动只测 REALITY；域名模式测试 REALITY 和 Hysteria2）
./scripts/smoke-test.sh node2

# 7) 上线：把 fleet.yaml 里 node2 的 status: pending 改成 live，同步 fleet.json
python3 scripts/fleet_yaml.py --write-json
git add fleet.yaml fleet.json && git commit -m "chore: mark node2 live"

# 8) 重新生成客户端配置（如启用了 Cloudflare 订阅/仪表盘则同步发布）
./scripts/client-config.py
```

### 纯 IP 节点升级为域名 + Hysteria2

1. 若当初以 `--ip-only` 跳过了 `dig`，先运行 `./scripts/install-deps.sh --check`（缺失则补装）。
2. 更新站点根域名与邮箱：`./scripts/init.sh --domain <根域名> --email <邮箱> --non-interactive`
3. 补齐节点 `acme-dns` / `hysteria2_obfs` 并启用 Hysteria2：`./scripts/add-host.sh <host> --enable-domain`
4. 在 DNS 控制台添加 `A`/`AAAA` 与 `_acme-challenge.<域名>` CNAME（灰云），并在云安全组放行 `UDP 30000-30030`。
5. 跑 `./scripts/check-all.sh` 并提交 → `./scripts/deploy.sh <host> --build && ./scripts/deploy.sh <host>` → `./scripts/smoke-test.sh <host>` → `./scripts/client-config.py`。

### 节点重装系统后（SSH host key 变了）

1. 清理本机 `known_hosts` 中该节点旧指纹：`ssh-keygen -R <真实IP或域名>`
2. 手工 `ssh <host>` 连一次，核对云控制台指纹后接受。
3. 运行 `./scripts/add-host.sh <host> --rekey`（更新 `.sops.yaml` 公钥、重加密密钥收件人、更新 `fleet.yaml` 的 `host_key` 和 `fleet.json`）。
4. 提交后重新部署并跑 `smoke-test.sh`。

---

## 2. 日常部署与多节点金丝雀

| 场景 | 命令 | 说明 |
|---|---|---|
| 单台先构建确认 | `./scripts/deploy.sh <host> --build` | 只构建不激活，不中断线上服务 |
| 单台部署激活 | `./scripts/deploy.sh <host>` | 自动检查 `fleet.json` 同步、git 跟踪、GC root；配置真变化才重启 `sing-box` |
| 小内存节点构建 | `./scripts/deploy.sh <micro> --builder <big>` | 在同架构大内存节点构建，经本机流式拷闭包到目标机 |
| 多台全量部署 | `./scripts/deploy-fleet.sh --all` | 自动在最大内存节点求值，跳过已是最新节点；超过 1 台时先跑金丝雀，冒烟通过再并行其余 |
| 多台只构建 | `./scripts/deploy-fleet.sh --all --build-only` | 附带构建机 PSI/内存保护，内存吃紧自动停构建 |
| 断线重接构建日志 | `./scripts/deploy.sh <host> --status` 或 `--follow` | 构建跑在远端 transient unit 里，SSH 断了不中断 |
| 单独验证节点 | `./scripts/smoke-test.sh <host>` | 支持 `--hy2-via <node>`、`--reality-via <node>`、`--no-hy2` |

### 什么时候会重启 `sing-box`？

- `sing-box` 的 unit 本身变了（修改了模块、配置骨架模板或升级了 `flake.lock`）→ `system-manager` 激活时重启。
- 只改了 `secrets/*.sops.yaml`（如新增节点收件人、修改其他用户密码）→ unit 不变；`deploy.sh` 调用 `baxian-render-config --check`，只有本机渲染结果真的变化且通过 `sing-box check` 时才重启。

---

## 3. 多用户管理（开通 / 停用 / 撤销）

用户清单在 [modules/users.nix](../modules/users.nix)（字面量 Nix 属性集）：

- **开通新用户**：
  1. 在 `modules/users.nix` 加一条用户定义（可指定 `protocols`、`note`、`expires`；注意 `expires` 仅作提醒，不会自动失效）。
  2. `./scripts/keygen.sh --user guest-alice --write-sops` 静默生成独立随机凭据并直接加密写入 `secrets/secrets.sops.yaml`（零明文输出；如需手工编辑也可用 `SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops secrets/secrets.sops.yaml`）。
  3. 跑 `./scripts/check-all.sh` 并提交 → 部署到节点（单节点 `./scripts/deploy.sh <host>`，多节点 `./scripts/deploy-fleet.sh --all`）。
  4. `./scripts/client-config.py guest-alice` 生成配置在 `build/guest-alice/`，用端到端加密渠道发给对方。
- **临时停用**：在 `modules/users.nix` 给该用户加 `enable = false;` → 重新部署。
- **彻底撤销**：删除 `modules/users.nix` 里该用户条目 → 重新部署，凭据立即失效。

> 审计不需要开 `dedicatedInbound`：`sing-box` 共享 inbound 的连接日志已自带用户名。只有需要给某人单独限速或独立封禁端口时才开 `dedicatedInbound = true`（**仅适用于启用了域名 + Hysteria2 的节点，纯 IP 节点不生效**）。

---

## 4. 访问审计与按用户流量报表

- **访问审计**：在目标节点的 `hosts-sm/<host>.nix` 开启 `baxian.proxy.auditLog = true;` 并部署后：
  ```bash
  ./scripts/audit-log.py                        # 全部在线节点最近 24 小时
  ./scripts/audit-log.py --user guest-alice     # 按用户过滤
  ./scripts/audit-log.py --since '7 days ago'
  ```
- **按用户流量统计**（可选）：需要目标机开启 `baxian.proxy.stats.enable = true;`（首次会从源码编译 `sing-box`，建议内存 + swap ≥ 3 GB）并部署后：
  ```bash
  ./scripts/traffic-report.py
  ./scripts/traffic-report.py --reset --json > reports/$(date +%Y-%m).json
  ```

---

## 5. 服务层回滚（system-manager 代际）

`deploy.sh` 每次激活前都会登记一代 profile 和 GC root（`/nix/var/nix/gcroots/system-manager-current`），因此可按代际回滚服务配置：

```bash
# 1. 列出节点上保留的历史代际（默认保留 14 天内的代）
ssh node1 '. /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh; sudo env PATH="$PATH" nix-env -p /nix/var/nix/profiles/system-manager-profiles/system-manager --list-generations'

# 2. 取目标代际的 store path
ssh node1 'readlink -f /nix/var/nix/profiles/system-manager-profiles/system-manager-<代号>-link'

# 3. 激活该代际
./scripts/deploy.sh node1 --activate <上一步输出的 /nix/store/...-system-manager>
```

---

## 6. 宿主机安全补丁（`patch-host.sh`）

`system-manager` 不接管宿主机内核与系统包。补丁基线定义在 `modules/security-sm.nix`（部署后写入 `/etc/baxian/security.json`），通过 `scripts/patch-host.sh` 统一巡检和更新：

```bash
./scripts/patch-host.sh node1              # 只读报告：内核基线对比、待装安全更新、是否需重启、CVE 缓解状态
./scripts/patch-host.sh node1 --apply      # 装更新（Ubuntu 走 unattended-upgrade 安全源；OL8 升小版本），不重启
./scripts/patch-host.sh node1 --status     # 断线重接查看进度（日志在 /root/baxian-patch.log）
./scripts/patch-host.sh node1 --reboot     # 先检查无包管理器锁/半成品事务，再安全重启并等待恢复
./scripts/smoke-test.sh node1              # 重启后验证代理正常
```

---

## 7. 出站防 SSRF 表（`egressGuard`）检查

节点启动 `sing-box` 后会自动按当前 UID 加载 `nftables` 表 `inet baxian-egress`：

```bash
ssh node1 'sudo nft list table inet baxian-egress'
ssh node1 'sudo journalctl -u sing-box -b | grep baxian-egress-guard'
```

如果表未加载或 UID 不一致，代理仍可用（路由层仍拦截 TCP 与 UDP 会话首包）；排查日志修好原因后重启 `sing-box` 即可重新加载。

---

## 8. 本地快照与可选 Cloudflare 扩展

- **本地只读状态仪表盘**（无需 Cloudflare）：
  ```bash
  ./scripts/fleet-status.sh
  python3 scripts/fleet-dashboard.py --local
  open build/fleet-dashboard.html
  ```
- **可选 Cloudflare 订阅与线上仪表盘**：见 [skills/baxian-setup/references/cloudflare-extensions.md](../skills/baxian-setup/references/cloudflare-extensions.md)。

---

## 9. 升级上游模板与 `flake.lock`（更新 `sing-box` / 安全基线）

- **拉取 `baxian` 上游更新**（前提是克隆后保留了只读 `upstream` 远端）：
  ```bash
  git fetch upstream
  git merge upstream/main
  ./scripts/check-all.sh
  ```
- **升级 `sing-box` 与 `nixpkgs`（更新 `flake.lock`）**：
  - 本机装了 Nix 时直接 `nix flake update`；
  - 本机没装 Nix 时，可借节点（已装 Nix）更新后拷回 `flake.lock`：
    ```bash
    ssh node1 'cd ~/baxian && . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh && nix flake update'
    scp node1:~/baxian/flake.lock ./flake.lock
    ./scripts/check-all.sh
    git add flake.lock && git commit -m "chore: update flake.lock"
    ./scripts/deploy.sh node1 --build && ./scripts/deploy.sh node1
    ```

---

## 10. 节点下线（含疑似入侵处理）与主钥匙灾备

- **节点退役或疑似被入侵**：
  1. 由于所有节点共享 `secrets/secrets.sops.yaml`，如果某台节点不再信任，必须先从 `.sops.yaml` 删掉该节点对应的 `age` 锚点和规则；
  2. 先同步移除收件人，再轮换数据密钥（缺第一步时 `sops rotate -i` 不会自动移除旧收件人！）：
     ```bash
     SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops updatekeys -y secrets/secrets.sops.yaml
     SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops rotate -i secrets/secrets.sops.yaml
     ```
  3. 轮换仍在使用的用户凭据（避免旧节点留存的 UUID/密码连向其他存活节点），删除 `hosts-sm/<host>.nix`、`secrets/hosts/<host>.sops.yaml` 与 `fleet.yaml` 中该节点条目，同步 `fleet.json` 后部署其余节点并重新生成客户端配置。
- **不慎丢失 `~/.config/sops/age/keys.txt`（但仍有 SSH 私钥可登录存活 VPS）**：
  - 只要至少还有一台线上节点可 SSH 登录，就能从该节点的 `/etc/ssh/ssh_host_ed25519_key` 派生节点自己的 age 私钥解开 `secrets/secrets.sops.yaml` 与该机 `secrets/hosts/<host>.sops.yaml`；
  - 生成新的本地 admin age 密钥（`age-keygen -o ~/.config/sops/age/keys.txt && chmod 600 ~/.config/sops/age/keys.txt`），更新 `.sops.yaml` 中的 `&admin` 公钥后对所有密文执行 `sops updatekeys -y` 与 `sops rotate -i` 并备份新钥匙。
