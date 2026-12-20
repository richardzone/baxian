{ lib, fleetHost ? { }, site ? { }, ... }:

# ══ baxian.proxy 选项定义 ═══════════════════════════════
#
# domain 默认取 fleet.yaml 里对应主机的 domain；
# acmeEmail 默认取 fleet.yaml 顶层 site.acme_email；
# stats.enable 默认 false，使用官方预编译 sing-box，避免首次部署在低配机器上耗时编译。

let
  inherit (lib) mkOption mkEnableOption types;
in
{
  options.baxian.proxy = {
    enable = mkEnableOption "baxian 代理节点";

    domain = mkOption {
      type = types.str;
      default = fleetHost.domain or "";
      description = "本机域名，用于 Hysteria2 / TUIC / Naive 的 ACME 证书（无域名 IP 直连模式为空字符串）。默认取 fleet.yaml 里的 domain";
    };

    tag = mkOption {
      type = types.str;
      description = "客户端订阅里显示的名称，如 SG Node 1";
    };

    acmeEmail = mkOption {
      type = types.str;
      default = if (site.acme_email or null) != null then site.acme_email else "";
      description = "ACME 证书通知邮箱，默认取 fleet.yaml 的 site.acme_email（仅开启需证书协议时必填）";
    };

    dnsServer = mkOption {
      type = types.str;
      default = site.dns_server or "1.1.1.1";
      description = ''
        sing-box 代理流量解析域名使用的公网 DNS 服务器（默认 1.1.1.1）。
        显式指定公网 DNS 可避免 hijack-dns / resolve 走宿主 /etc/resolv.conf（云 VPC 内网 DNS）。
      '';
    };

    acmeDataDir = mkOption {
      type = types.str;
      default = "/var/lib/private/sing-box/acme";
      description = ''
        ACME 证书持久化目录。必须持久，否则每次重启重新签发会撞 Let's Encrypt 限流。
        system-manager 下 sing-box 使用 systemd DynamicUser + StateDirectory，实际落在
        /var/lib/private/sing-box/acme。
      '';
    };

    # ── 端口 ──────────────────────────────────────────
    realityPort = mkOption {
      type = types.port;
      default = 443;
      description = "REALITY 监听端口。本机若另有 web 服务占 443，改成 8443 等其他端口。";
    };
    realityPublicPort = mkOption {
      type = types.nullOr types.port;
      default = null;
      description = ''
        订阅里给客户端的 REALITY 端口；留空则与 realityPort 一致。只给 scripts/client-config.py 用。
        适用于本机 443 端口前面有反代（如 Caddy L4）按 SNI 透传给 sing-box 的场景。
      '';
    };
    hysteria2Port = mkOption { type = types.port; default = 30000; };
    hysteria2HopStart = mkOption { type = types.port; default = 30000; };
    hysteria2HopEnd = mkOption { type = types.port; default = 30030; };
    tuicPort = mkOption { type = types.port; default = 30443; };

    naivePort = mkOption {
      type = types.nullOr types.port;
      default = null;
      description = ''
        NaiveProxy 监听端口（UDP，HTTP/3）。
        留空则跟随 realityPort —— naive 走 UDP、REALITY 走 TCP，同端口号互不冲突。
        若本机已有服务占了该 UDP 端口（如 Caddy HTTP/3），在此显式错开。
      '';
    };

    dedicatedPortBase = mkOption {
      type = types.port;
      default = 31000;
      description = "独立 inbound 访客的起始端口，按用户名排序依次递增";
    };

    # ── REALITY ───────────────────────────────────────
    realityHandshake = mkOption {
      type = types.str;
      default = "www.microsoft.com";
      description = ''
        REALITY 借用的握手目标。选择标准：支持 TLS 1.3 + H2、节点所在地域可达、
        非中国大陆站点、与本机地理接近。多台节点宜选不同目标。
      '';
    };
    realityShortId = mkOption {
      type = types.str;
      description = "REALITY short_id（16 位 hex）。非机密，可明文放在主机配置里。";
    };

    realityPublicKey = mkOption {
      type = types.str;
      default = "";
      description = ''
        REALITY 公钥。服务端不使用（服务端只需私钥），
        仅供 scripts/client-config.py 生成客户端配置时读取。非机密。
      '';
    };
    masqueradeTarget = mkOption {
      type = types.str;
      default = "www.bing.com";
      description = "Hysteria2 认证失败时反代的站点，宜选与 REALITY 握手目标不同的大站";
    };

    protocols = {
      reality = mkOption { type = types.bool; default = true; };
      hysteria2 = mkOption { type = types.bool; default = true; };
      tuic = mkOption { type = types.bool; default = true; };
      naive = mkOption {
        type = types.bool;
        default = true;
        description = ''
          NaiveProxy（HTTP/3）。与 REALITY 互补：REALITY 抗主动探测强，
          naive 抗被动流量分析强（客户端走 Chrome 网络栈）。
          代价是 SNI 暴露本机域名 —— 域名被封则该协议失效，但不影响 REALITY。
        '';
      };
    };

    # ── 出站限制（防 SSRF / 探测内网与元数据）─────────
    egressGuard.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        sing-box 启动后按它的 DynamicUser UID 加载 nftables 表（inet baxian-egress），
        限制它发往内网、回环、链路本地、CGNAT、组播、IPv4 映射地址的新连接：
        UDP 被 DNAT 到本机无人监听的 127.0.0.1:9 再静默丢弃（不返回 EPERM，避免打断 UDP 会话），
        TCP / ICMP 和 IPv6 直接 reject；放行已建立连接和 53 端口（DNS）。
        路由层的私网拒绝管 TCP 和 UDP 会话首包，这一层管住 UDP 会话的后续包。
      '';
    };

    # ── 审计与统计 ────────────────────────────────────
    auditLog = mkOption {
      type = types.bool;
      default = false;
      description = ''
        把日志级别提到 info，记录每条连接的用户与目标地址：
          [owner] inbound connection to example.com:443
        用 scripts/audit-log.py 检索。
        给别人开号并开启审计时应事先告知，并设定合理留存期限（auditRetentionDays）。
      '';
    };

    auditRetentionDays = mkOption {
      type = types.ints.positive;
      default = 30;
      description = "审计日志保留天数，超期由 journald 自动滚动删除。仅在 auditLog = true 时生效。";
    };

    stats = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          按用户流量统计（v2ray_api gRPC）。默认关闭：开启后需要带 with_v2ray_api 从源码重编
          sing-box，无法命中 nixpkgs 官方二进制缓存，在低配机器上首次构建可能耗时 15-30 分钟。
          不需要按人头统计流量时保持 false 即可秒级拉取预编译包。
        '';
      };
      listen = mkOption {
        type = types.str;
        default = "127.0.0.1:8080";
        description = "gRPC 监听地址。仅回环，不对外暴露。";
      };
    };

    clashApi = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          启用 clash_api，提供实时连接列表（/connections）与流量速率（仅监听回环）。
          开启且 exposeUser = true 时同样需要从源码重编 sing-box。
        '';
      };

      listen = mkOption {
        type = types.str;
        default = "127.0.0.1:9090";
      };

      exposeUser = mkOption {
        type = types.bool;
        default = true;
        description = "通过 substituteInPlace 让 /connections 的 JSON 返回带上代理用户名。";
      };
    };

    # ── 用户 ──────────────────────────────────────────
    users = mkOption {
      default = { };
      description = ''
        代理用户清单。删除条目并重新部署即撤销权限；
        git 历史天然记录谁在什么时候被开通或撤销。
      '';
      type = types.attrsOf (types.submodule {
        options = {
          enable = mkOption {
            type = types.bool;
            default = true;
            description = "设为 false 可临时停用而保留条目与凭据";
          };
          protocols = mkOption {
            type = types.listOf (types.enum [ "reality" "hysteria2" "tuic" "naive" ]);
            default = [ "reality" "hysteria2" "tuic" "naive" ];
          };
          dedicatedInbound = mkOption {
            type = types.bool;
            default = false;
            description = ''
              给该用户单独开一个 Hysteria2 inbound。
              审计不需要它（连接日志本来就带用户名）；仅在需要按端口限速或整段封禁时启用。
              代价：多占一个 UDP 端口，且该用户只能用 Hysteria2。
            '';
          };
          note = mkOption {
            type = types.str;
            default = "";
            description = "备注：给谁用、用途、开通时间";
          };
          expires = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "到期日期 YYYY-MM-DD（仅作提醒，不会自动失效）。";
          };
        };
      });
    };
  };
}
