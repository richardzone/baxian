# 常见问题与排障速查

遇到报错先对照下面排查，大多数情况 2 分钟就能定位。

---

## 1. REALITY 连不上，但 Hysteria2 正常（或服务都在跑但握手失败）

- **最常见原因：VPS 时钟偏差超过 1 分钟。** REALITY 强校验时间戳且报错不会提时间。
  ```bash
  ssh <host> 'timedatectl status'
  # 若未同步：
  ssh <host> 'sudo timedatectl set-ntp true && sleep 5 && timedatectl status'
  ```
- 其次检查云控制台安全组是否放行了 `TCP 443`；如为**域名模式**，还需确认域名 A 记录在 Cloudflare 上没有误开**橙云（Proxied）**（必须是灰云 DNS Only）。

## 2. Hysteria2 连不上，日志报 ACME / TLS 证书错误

- 核对 `_acme-challenge.<域名>` CNAME 是否正确指向 `auth.acme-dns.io` 且为灰云：
  ```bash
  dig +short CNAME _acme-challenge.<域名> @1.1.1.1
  ```
- 查看 `sing-box` 日志中的具体 ACME 报错：
  ```bash
  ssh <host> 'sudo journalctl -u sing-box -n 50 --no-pager'
  ```
- 如果 CNAME 是部署后才补上的，补完等 1 分钟后重启一次 `sing-box` 触发签发：
  `ssh <host> 'sudo systemctl restart sing-box'`。

## 3. `smoke-test.sh` 里 REALITY 通过，但 Hysteria2 本机超时

- 常见于**公司办公网、Cloudflare WARP 或部分企业 VPN**：这些网络会拦截非 443 端口的 UDP 流量，或拦截 UDP 端口跳跃。
- 验证方法：
  1. 确认云安全组确实放行了 `UDP 30000-30030`；
  2. 先用 `./scripts/smoke-test.sh <host> --no-hy2` 确认 REALITY 正常；
  3. 切手机 4G/5G 热点测一次，或有第 2 台节点后用 `./scripts/smoke-test.sh <host> --hy2-via <另一台节点>` 验证。

## 4. `add-host.sh` 报错「连不上，或没有免密 sudo」

- **原因 1（最常见）**：首次连接新 VPS 时，`~/.ssh/known_hosts` 里还没有它的主机指纹，`BatchMode=yes` 会直接拒绝连接。
  - 解决：手工交互式 `ssh [-p 端口] -i <私钥> <user@ip>` 连一次，核对云控制台指纹并输入 `yes`，确认 `sudo -n true` 不要求输密码后再重跑 `add-host.sh`。
  - 如果重装了系统导致指纹变化：先跑 `ssh-keygen -R <真实IP或域名>` 再手工 `ssh <host>`。
- **原因 2（极简 Debian 镜像以 `root` 登录，缺 `sudo`）**：
  - 登录 VPS 后装一下 `sudo` 即可：`apt-get update && apt-get install -y sudo`。
- **原因 3（非 root 账号 `sudo` 要求输密码）**：
  - 在 VPS 上用 `sudo visudo -f /etc/sudoers.d/99-baxian-nopasswd` 写入一行：`<你的用户名> ALL=(ALL) NOPASSWD:ALL`。

## 4.5. 导入 `sing-box.json` 报 DNS 字段格式错误

- `client-config.py` 生成的 `sing-box.json` 使用 **`sing-box >= 1.12`** 的新 DNS 语法（`type: "https"` + `default_domain_resolver`）。
- 解决：把手机/电脑上的 `sing-box` 客户端升级到 `1.12+`（或改用 `clash.yaml` / `links.txt`）。

## 5. `deploy.sh` 报错「还没有被 git 跟踪」或「fleet.json 和 fleet.yaml 不一致」

- `deploy.sh` 只同步已 `git add` 的文件（防止未加密草稿被同步到远端），且 Nix 读取的是 `fleet.json`。
- 解决：
  ```bash
  python3 scripts/fleet_yaml.py --write-json
  git add fleet.yaml fleet.json .sops.yaml hosts-sm/ secrets/
  ```

## 6. `deploy.sh` 拒绝构建：「只有 0.67 GB 内存，不在它上面构建」

- 0.85 GB 以下的微型实例（如 512 MB / 682 MB 的 Oracle E2.1.Micro）在本机做 Nix 求值/构建容易 OOM 杀掉正在跑的服务（标称 1 GB 实测 ~0.95 GB 的常规 VPS 不会被拦）。
- 解决：
  - 已有同架构大内存节点时：`./scripts/deploy.sh <micro> --builder <big-host>`；
  - 只有这一台机器、且服务**尚未上线**时：先跑 `./scripts/deploy.sh <micro> --prepare` 补齐 swap，再用 `ALLOW_SMALL_BUILD=1 ./scripts/deploy.sh <micro>` 放行。

## 7. `sing-box` 起不来，日志提示「占位符未能解析（`@@...@@`）」

- 说明 `secrets/secrets.sops.yaml` 缺少某个用户的凭据字段，或 `secrets/hosts/<host>.sops.yaml` 缺主机字段。
- 日志会明确列出缺哪个占位符名称；补齐并加密后重新部署即可。

## 8. `secrets/hosts/<host>.sops.yaml` 构建报错「有 N 个收件人，应该只有 admin 和 `<host>`」

- 说明 `.sops.yaml` 里缺少该节点专属的 `path_regex: secrets/hosts/<host>\.sops\.ya?ml$` 规则（或顺序排在了通用规则后面），导致它被加密给了所有节点。
- 解决：重跑 `./scripts/add-host.sh <host>` 补齐规则，然后执行 `SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops rotate -i secrets/hosts/<host>.sops.yaml` 更换数据密钥（如果之前提交过被全 fleet 共享的旧密文，建议轮换该节点密钥）。

## 9. Oracle Linux 8 报错 `203/EXEC` 或 `238/STATE_DIRECTORY`

- `238`：旧版 `selinux-policy` 导致 systemd 无法读 `/var/lib` 符号链接。运行 `./scripts/deploy.sh <host> --prepare` 自动升级 `selinux-policy-targeted` 即可。
- `203/EXEC`：SELinux 上下文未打标签，或自定义脚本未用 `writeShellScriptBin`。`deploy.sh` 激活前会自动执行 `restorecon -R`。

## 10. 本机解密报错 `failed to get the data key` / `no age identity`

- 检查 `~/.config/sops/age/keys.txt` 是否存在且权限为 `600`，或 `SOPS_AGE_KEY_FILE` 是否指向正确路径。
- 用 `age-keygen -y ~/.config/sops/age/keys.txt` 核对公钥是否与 `.sops.yaml` 里的 `&admin` 一致。

## 11. `install-deps.sh` 安装后仍提示找不到命令，或纯 IP 模式无法探测公网 IP

- **Linux / WSL2 找不到 `sops` / `sing-box`**：`install-deps.sh` 默认装到 `~/.local/bin` 且不主动改 shell 配置，运行 `export PATH="$HOME/.local/bin:$PATH"` 即可（macOS Homebrew 不在 `PATH` 时运行 `eval "$(/opt/homebrew/bin/brew shellenv)"`）。
- **纯 IP 模式提示无法探测公网 IP**：若通过跳板机或域名 SSH 连接 VPS，在 `add-host.sh` 显式加 `--ip <VPS公网IP>` 即可。
- **`smoke-test.sh` 域名模式报 `198.18.x.x` Fake-IP**：说明本机当前开启了带 Fake-IP 接管的代理客户端，暂时关闭代理/Fake-IP、确保 `1.1.1.1` 可直连，或换网络再测。
