{ lib }:

# ══ 配置生成逻辑（纯函数，无副作用）═══════════════════════
#
# 只负责"生成什么配置"，不碰"如何落到系统上"（那在 proxy-sm.nix）。
# 密钥引用方式作为参数传入（userSecret / hostSecret / globalSecret），
# 运行时由 proxy-sm.nix 的渲染脚本把占位符替换成真实凭据。

let
  inherit (lib) filterAttrs mapAttrsToList;
in
rec {

  isIpLiteral = s:
    builtins.match "[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+" s != null
    || builtins.match ".*:.*" s != null;

  hasRealDomain = domain:
    domain != "" && !(isIpLiteral domain);

  # ── 用户筛选与端口分配 ────────────────────────────────
  mkParts =
    { cfg
    , name
    , userSecret
    , hostSecret
    , globalSecret
    }:
    let
      activeUsers = filterAttrs (_: u: u.enable) cfg.users;

      # 共享 inbound：主用户及不需要端口级隔离的访客
      sharedUsers = filterAttrs (_: u: !u.dedicatedInbound) activeUsers;

      # 独立 inbound：每人一个 Hysteria2 端口，仅用于端口级隔离；
      # 纯 IP（无域名）或未启用 Hysteria2 的节点跳过独立 inbound，避免混合 fleet 里触发 ACME/obfs 占位符错误
      allDedicated = lib.sort (a: b: a < b)
        (lib.attrNames (filterAttrs (_: u: u.dedicatedInbound) activeUsers));
      dedicatedList =
        if (hasRealDomain cfg.domain) && cfg.protocols.hysteria2
        then allDedicated
        else [ ];

      # 按用户名排序依次递增，结果稳定可预期。
      # ⚠️ scripts/client-config.py 算独立端口的逻辑必须与此保持一致
      dedicatedPorts = lib.listToAttrs (lib.imap0
        (i: uname: lib.nameValuePair uname (cfg.dedicatedPortBase + i))
        dedicatedList);

      hasProto = u: p: builtins.elem p u.protocols;

      # naive 走 UDP、REALITY 走 TCP，同端口号互不冲突。
      naivePort =
        if cfg.naivePort != null then cfg.naivePort else cfg.realityPort;

      # ── TLS ─────────────────────────────────────────
      realityTls = {
        enabled = true;
        server_name = cfg.realityHandshake;
        reality = {
          enabled = true;
          handshake = { server = cfg.realityHandshake; server_port = 443; };
          private_key = hostSecret "reality_private_key";
          short_id = [ cfg.realityShortId ];
        };
      };

      # hy2 / tuic / naive 需要真证书。走 ACME DNS-01 + acme-dns 委派：
      # 不占用 80/443，且每台机器只有自己专属的 acme-dns 凭据（只能改自己那条 TXT），
      # 无需在服务器上存放云厂商或 Cloudflare 的全局 DNS token。
      acmeTls = {
        enabled = true;
        server_name = cfg.domain;
        alpn = [ "h3" ];
        acme = {
          domain = [ cfg.domain ];
          email = cfg.acmeEmail;
          data_directory = cfg.acmeDataDir;
          disable_http_challenge = true;
          disable_tls_alpn_challenge = true;
          dns01_challenge = {
            provider = "acmedns";
            username = hostSecret "acmedns_username";
            password = hostSecret "acmedns_password";
            subdomain = hostSecret "acmedns_subdomain";
            server_url = "https://auth.acme-dns.io";
          };
        };
      };

      obfsBlock = {
        type = "salamander";
        password = hostSecret "hysteria2_obfs";
      };

      realityUsers = filterAttrs (_: u: hasProto u "reality") sharedUsers;
      hy2Users = filterAttrs (_: u: hasProto u "hysteria2") sharedUsers;
      tuicUsers = filterAttrs (_: u: hasProto u "tuic") sharedUsers;
      naiveUsers = filterAttrs (_: u: hasProto u "naive") sharedUsers;

      inbounds =
        # ── VLESS + REALITY ─────────────────────────
        lib.optional (cfg.protocols.reality && realityUsers != { }) {
          type = "vless";
          tag = "vless-reality";
          listen = "::";
          listen_port = cfg.realityPort;
          users = mapAttrsToList
            (uname: _: {
              name = uname;
              uuid = userSecret uname "vless_uuid";
              flow = "xtls-rprx-vision";
            })
            realityUsers;
          tls = realityTls;
        }

        # ── Hysteria2（共享，带端口跳跃）─────────────
        ++ lib.optional (cfg.protocols.hysteria2 && hy2Users != { }) {
          type = "hysteria2";
          tag = "hysteria2";
          listen = "::";
          listen_port = cfg.hysteria2Port;
          up_mbps = 0;
          down_mbps = 0;
          users = mapAttrsToList
            (uname: _: {
              name = uname;
              password = userSecret uname "hysteria2_password";
            })
            hy2Users;
          obfs = obfsBlock;
          # 认证失败时反代真实网站，主动探测只会看到正常的 HTTP/3 站点
          masquerade = "https://${cfg.masqueradeTarget}";
          tls = acmeTls;
        }

        # ── TUIC v5 ─────────────────────────────────
        ++ lib.optional (cfg.protocols.tuic && tuicUsers != { }) {
          type = "tuic";
          tag = "tuic";
          listen = "::";
          listen_port = cfg.tuicPort;
          users = mapAttrsToList
            (uname: _: {
              name = uname;
              uuid = userSecret uname "tuic_uuid";
              password = userSecret uname "tuic_password";
            })
            tuicUsers;
          congestion_control = "bbr";
          auth_timeout = "3s";
          zero_rtt_handshake = false;  # 0-RTT 牺牲抗重放换握手速度，不划算
          heartbeat = "10s";
          tls = acmeTls;
        }

        # ── NaiveProxy（HTTP/3）─────────────────────
        ++ lib.optional (cfg.protocols.naive && naiveUsers != { }) {
          type = "naive";
          tag = "naive";
          listen = "::";
          listen_port = naivePort;
          network = "udp";
          users = mapAttrsToList
            (uname: _: {
              username = uname;
              password = userSecret uname "naive_password";
            })
            naiveUsers;
          tls = acmeTls;
        }

        # ── 每访客独立 inbound ──────────────────────
        ++ map
          (uname: {
            type = "hysteria2";
            # ⚠️ 改前缀需同步更新 scripts/traffic-report.py
            tag = "dedicated-${uname}";
            listen = "::";
            listen_port = dedicatedPorts.${uname};
            up_mbps = 0;
            down_mbps = 0;
            users = [{
              name = uname;
              password = userSecret uname "hysteria2_password";
            }];
            obfs = obfsBlock;
            masquerade = "https://${cfg.masqueradeTarget}";
            tls = acmeTls;
          })
          dedicatedList;
    in
    {
      inherit activeUsers sharedUsers dedicatedList dedicatedPorts
        naivePort inbounds hasProto;
    };

  # ── 每个用户按其协议需要哪些 secret 字段 ──────────────
  userSecretFields = hasProto: u:
    lib.optional (hasProto u "reality") "vless_uuid"
    ++ lib.optional (hasProto u "hysteria2") "hysteria2_password"
    ++ lib.optionals (hasProto u "tuic") [ "tuic_uuid" "tuic_password" ]
    ++ lib.optional (hasProto u "naive") "naive_password";

  # ── sing-box settings ─────────────────────────────────
  mkSettings = { cfg, inbounds, activeUsers }:
    {
      log = {
        level = if cfg.auditLog then "info" else "warn";
        timestamp = true;
      };

      # 代理流量显式走公网 DNS，避免 hijack-dns / resolve 探测宿主的云 VPC 内网 DNS
      dns = {
        servers = [{
          tag = "public-dns";
          type = "udp";
          server = cfg.dnsServer;
        }];
        final = "public-dns";
      };

      inherit inbounds;

      outbounds = [{ type = "direct"; tag = "direct"; }];

      route = {
        rules = [
          { action = "sniff"; }
          { protocol = "dns"; action = "hijack-dns"; }
          # 先把域名目标解析成 IP，防止通过解析到 127.0.0.1 / 169.254.169.254 的域名绕过私网拒绝规则
          { action = "resolve"; }
          # 拒绝转发到私有地址，防止节点被当作探测内网的跳板
          { ip_is_private = true; action = "reject"; }
          # ip_is_private 管不到的几段，单独拒绝：
          #   100.64.0.0/10  CGNAT（含云元数据地址 100.100.100.200）
          #   0.0.0.0/8      0.0.0.0 在 Linux 上等于连本机
          #   ::ffff:0:0/96  整段 IPv4 映射地址（防止通过 AAAA 返回 ::ffff:a.b.c.d 绕过）
          { ip_cidr = [ "100.64.0.0/10" "0.0.0.0/8" "::ffff:0:0/96" ]; action = "reject"; }
        ];
        final = "direct";
        default_domain_resolver = "public-dns";
      };
    }
    // lib.optionalAttrs (cfg.stats.enable || cfg.clashApi.enable) {
      experimental =
        lib.optionalAttrs cfg.stats.enable {
          v2ray_api = {
            listen = cfg.stats.listen;
            stats = {
              enabled = true;
              inbounds = map (i: i.tag) inbounds;
              users = lib.attrNames activeUsers;
            };
          };
        }
        // lib.optionalAttrs cfg.clashApi.enable {
          clash_api.external_controller = cfg.clashApi.listen;
        };
    };

  # ── 防火墙端口（直接从实际生成的 inbounds 推导）────────
  firewallPorts = { cfg, inbounds, dedicatedList }:
    let
      portsOf = types: map (i: i.listen_port)
        (lib.filter (i: builtins.elem i.type types) inbounds);
      hasHy2Shared = lib.any (i: i.tag == "hysteria2") inbounds;
    in
    {
      tcp = portsOf [ "vless" ];
      udp = portsOf [ "tuic" "naive" ];
      udpRanges =
        lib.optional hasHy2Shared {
          from = cfg.hysteria2HopStart;
          to = cfg.hysteria2HopEnd;
        }
        ++ lib.optional (dedicatedList != [ ]) {
          from = cfg.dedicatedPortBase;
          to = cfg.dedicatedPortBase + (builtins.length dedicatedList) - 1;
        };
    };

  # ── 断言 ──────────────────────────────────────────────
  mkAssertions = { cfg, activeUsers, naivePort, inbounds ? [ ] }:
    let
      needsAcme =
        if inbounds != [ ]
        then lib.any (i: builtins.elem i.type [ "hysteria2" "tuic" "naive" ]) inbounds
        else (cfg.protocols.hysteria2 || cfg.protocols.tuic || cfg.protocols.naive);
    in [
    {
      assertion = activeUsers != { };
      message = "baxian.proxy 已启用但没有任何启用的用户";
    }
    {
      assertion = inbounds != [ ];
      message = "baxian.proxy 已启用但没有任何有效的协议 inbound（请检查主机 protocols 与 users.nix 协议交集）";
    }
    {
      assertion = needsAcme ->
        (hasRealDomain cfg.domain
          && cfg.domain != "example.com"
          && cfg.domain != "example.invalid");
      message = ''
        启用 Hysteria2 / TUIC / Naive 需要真实域名（当前 domain="${cfg.domain}"）。
        若无域名请保持纯 IP 的 VLESS+REALITY 模式（hysteria2 = false; tuic = false; naive = false;），
        或先运行 ./scripts/init.sh --domain <根域名> --email <邮箱> 与 ./scripts/add-host.sh <host> --enable-domain。
      '';
    }
    {
      assertion = needsAcme ->
        (cfg.acmeEmail != "" && cfg.acmeEmail != "you@example.com");
      message = "启用 Hysteria2 / TUIC / Naive 需要有效的 ACME 邮箱（请配置 fleet.yaml 的 site.acme_email）";
    }
    {
      assertion = cfg.protocols.hysteria2 -> (cfg.dedicatedPortBase > cfg.hysteria2HopEnd);
      message = ''
        dedicatedPortBase (${toString cfg.dedicatedPortBase}) 必须大于
        hysteria2HopEnd (${toString cfg.hysteria2HopEnd})，否则访客端口会落进
        端口跳跃区间，被 NAT 规则重定向到主 inbound。
      '';
    }
    {
      assertion = cfg.protocols.hysteria2 ->
        (cfg.hysteria2HopEnd >= cfg.hysteria2HopStart
          && cfg.hysteria2Port == cfg.hysteria2HopStart);
      message = ''
        Hysteria2 端口配置不合法：需要 hysteria2HopEnd (${toString cfg.hysteria2HopEnd}) >= hysteria2HopStart (${toString cfg.hysteria2HopStart})，
        且 hysteria2Port (${toString cfg.hysteria2Port}) == hysteria2HopStart (${toString cfg.hysteria2HopStart})。
      '';
    }
    {
      assertion = (cfg.protocols.tuic && cfg.protocols.hysteria2)
        -> !(cfg.tuicPort >= cfg.hysteria2HopStart
          && cfg.tuicPort <= cfg.hysteria2HopEnd);
      message = ''
        TUIC 端口 (${toString cfg.tuicPort}) 不能落在 Hysteria2 端口跳跃区间
        (${toString cfg.hysteria2HopStart}-${toString cfg.hysteria2HopEnd}) 内，两者都基于 QUIC/UDP 会冲突。
      '';
    }
    {
      assertion = (cfg.protocols.reality && cfg.protocols.hysteria2)
        -> !(cfg.realityPort >= cfg.hysteria2HopStart
          && cfg.realityPort <= cfg.hysteria2HopEnd);
      message = "REALITY 端口不应落在 Hysteria2 端口跳跃区间内";
    }
    {
      assertion = cfg.protocols.naive ->
        !((cfg.protocols.tuic && naivePort == cfg.tuicPort)
          || (cfg.protocols.hysteria2
              && naivePort >= cfg.hysteria2HopStart
              && naivePort <= cfg.hysteria2HopEnd));
      message = ''
        naive 端口 (${toString naivePort}) 与其他已启用的 UDP 协议冲突：
        TUIC 用 ${toString cfg.tuicPort}，Hysteria2 占用
        ${toString cfg.hysteria2HopStart}-${toString cfg.hysteria2HopEnd}。
        用 baxian.proxy.naivePort 显式错开。
      '';
    }
  ];

  # ── sing-box 包 ───────────────────────────────────────
  # stats.enable = false（默认）且不开 clashApi.exposeUser 时直接使用官方预编译包 pkgs.sing-box；
  # 开启 stats 或 exposeUser 时通过 overrideAttrs 追加 with_v2ray_api / patch 从源码构建。
  mkPackage = { pkgs, lib, cfg }:
    let
      needsPatch = cfg.clashApi.enable && cfg.clashApi.exposeUser;
      needsRebuild = cfg.stats.enable || needsPatch;
    in
    if !needsRebuild then pkgs.sing-box
    else pkgs.sing-box.overrideAttrs (old: {
      tags = (old.tags or [ ]) ++ lib.optional cfg.stats.enable "with_v2ray_api";

      postPatch = (old.postPatch or "") + lib.optionalString needsPatch ''
        substituteInPlace experimental/clashapi/trafficontrol/tracker.go \
          --replace-fail \
            '"processPath":     processPath,' \
            '"processPath":     processPath,
			"user":            t.Metadata.User,'
      '';
    });
}
