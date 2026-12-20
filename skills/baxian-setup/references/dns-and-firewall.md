# DNS 与云厂商防火墙速查

> **无域名 · IP 直连模式**：只需看下面**第二节（云防火墙）**并放行 **`TCP 443`** 即可，**第一节（DNS）整节跳过**！
> 如果想要免费且支持自定义 CNAME 的域名来开启 Hysteria2，可考虑 [deSEC](https://desec.io/) 提供的免费 `*.dedyn.io` 子域。

使用**域名双协议模式**配置新节点前，必须在**域名 DNS 控制台**和**云厂商控制台安全组**两处放行，否则会出现“服务在跑但连不上”或“Hysteria2 证书签不出来”。

---

## 一、DNS 记录（每台节点 2 条）

假设你的根域名是 `yourdomain.com`，节点名是 `node1`，VPS 公网 IP 是 `203.0.113.10`，`add-host.sh` 输出的 acme-dns 子域是 `abcd1234-....auth.acme-dns.io`：

| 类型 | 名称（Name / Host） | 值（Content / Target） | 代理状态（Cloudflare） | 用途 |
|---|---|---|---|---|
| `A` | `node1`（即 `node1.yourdomain.com`） | `203.0.113.10` | **灰云（DNS Only）** | 客户端连接节点 IP |
| `CNAME` | `_acme-challenge.node1` | `<subdomain>.auth.acme-dns.io` | **灰云（DNS Only）** | Hysteria2 证书 DNS-01 自动签发与续期 |

### 为什么 Cloudflare 必须选「灰云（DNS Only）」？

- 开了橙云（Proxied）后，`node1.yourdomain.com` 解析出来的是 Cloudflare CDN IP，不是你的 VPS IP：REALITY 握手会直接失败，UDP（Hysteria2）更完全不通。
- `_acme-challenge` 开橙云会干扰 Let's Encrypt 验证 TXT 记录。

### 生效验证命令

```bash
dig +short A node1.yourdomain.com @1.1.1.1
# 应返回：203.0.113.10

dig +short CNAME _acme-challenge.node1.yourdomain.com @1.1.1.1
# 应返回：<subdomain>.auth.acme-dns.io.
```

---

## 二、云厂商控制台安全组 / 防火墙（入站放行）

按所选模式放行以下 **入站（Ingress / Inbound）** 端口（来源 `0.0.0.0/0` 和 `::/0`；**无域名纯 IP 模式只需放行 `TCP 443`，无需放行 UDP**）：

| 协议 | 端口 | 对应服务 |
|---|---|---|
| TCP | `443` | VLESS + REALITY（所有模式必填；如主机改了 `realityPort`，按实际端口放行） |
| UDP | `30000-30030` | Hysteria2 主端口 + 端口跳跃区间（**仅域名双协议模式；纯 IP 模式无需放行**） |
| TCP | `22` | SSH 管理（保持现有规则不变，别误删！） |

> 如果以后开启了可选协议：TUIC 需要 `30443/udp`；NaiveProxy 默认需要 `443/udp`；独立访客 inbound 需要 `31000+` UDP。

### 常见云厂商入口位置

- **Oracle Cloud (OCI)**：
  - 入口：Networking → Virtual Cloud Networks → 你的 VCN → Subnets → Public Subnet → Security Lists → Default Security List → **Add Ingress Rules**。
  - 加 2 条规则：Source CIDR `0.0.0.0/0`，IP Protocol `TCP` 目标端口 `443`；以及 `UDP` 目标端口 `30000-30030`。
  - *提示*：宿主机自带的 `firewalld`、`ufw`（启用态）或含 `REJECT` 的 `iptables`，`baxian-firewall` 部署时会自动放行上述端口；如仍连不上可用 `sudo ufw status` / `sudo nft list ruleset` 排查。
- **AWS EC2 / Lightsail**：
  - EC2：Instances → 选中实例 → Security → Security groups → Edit inbound rules，添加 Custom TCP `443` 和 Custom UDP `30000-30030`（Source `0.0.0.0/0`）。
  - Lightsail：实例页 → Networking → IPv4 Firewall → Add rule。
- **阿里云 ECS / 轻量应用服务器**：
  - ECS：安全组 → 入方向 → 手动添加 `TCP 443` 与 `UDP 30000/30030`（源 `0.0.0.0/0`）。
  - 轻量：防火墙 → 添加规则。
- **GCP Compute Engine**：
  - VPC network → Firewall → Create firewall rule：Direction `Ingress`，Targets 匹配实例标签，Protocols and ports 勾选 `tcp:443` 和 `udp:30000-30030`。
- **DigitalOcean / Vultr / Hetzner**：
  - 如启用了云面板 Cloud Firewall，在对应 Firewall 规则中放行 Inbound `TCP 443` 与 `UDP 30000-30030`。
