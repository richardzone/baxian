{ config, lib, pkgs, name, ... }:

# ══ system-manager 版的代理服务 ══════════════════════════
#
# 配置生成逻辑在 proxy-lib.nix，选项定义在 proxy-options.nix；
# 本文件负责把配置安全地落到 Linux 宿主机上（不动系统盘）：
#   - 启动前用本机 SSH host key 派生 age 私钥，在 /run（tmpfs, 0600）里解密渲染配置
#   - 构建时用假凭据跑 sing-box check，且校验 secrets/hosts/<host>.sops.yaml 只有 2 个收件人
#   - 独立 nftables 表（inet baxian）开放端口与 Hysteria2 端口跳跃，同时兼容宿主 firewalld / iptables
#   - 按 sing-box DynamicUser UID 加载出站防护表（inet baxian-egress）防 SSRF
#   - 每周自动 GC 回收 14 天前的 Nix store 旧代

let
  cfg = config.baxian.proxy;
  inherit (lib) mkIf;

  lib' = import ./proxy-lib.nix { inherit lib; };

  parts = lib'.mkParts {
    inherit cfg name;
    userSecret = uname: field: "@@user:${uname}:${field}@@";
    hostSecret = field: "@@host:${field}@@";
    globalSecret = key: "@@global:${key}@@";
  };

  inherit (parts) inbounds naivePort dedicatedList activeUsers;

  # system-manager 不像 NixOS 提供顶层 assertions 选项，这里显式求值 proxy-lib.nix 的断言；
  # 任一断言失败即在求值期抛出清晰中文错误，阻止生成非法配置或非法 nftables 端口区间。
  # 注意：必须通过派生属性（configTemplate / configCheck / nftRules）的 builtins.seq 触发，
  # 绝不能包在 mkIf cfg.enable (...) 顶层属性集外，否则 pushDownProperties 会无限递归。
  assertChecked = lib.foldl'
    (acc: a: if a.assertion then acc else throw "baxian.proxy 配置断言失败：${a.message}")
    true
    (lib'.mkAssertions { inherit cfg activeUsers naivePort inbounds; });

  singboxPkg = lib'.mkPackage { inherit pkgs lib cfg; };

  # 配置骨架：结构完整，密钥位置是占位符，可以安全进 world-readable 的 nix store。
  configTemplate = builtins.seq assertChecked (pkgs.writeText "sing-box-template.json"
    (builtins.toJSON (lib'.mkSettings { inherit cfg inbounds activeUsers; })));

  # 构建时校验：检查本机专属密钥是否加密且仅有 2 个收件人（admin + 本机），并用假凭据跑 sing-box check。
  configCheck = builtins.seq assertChecked (pkgs.runCommand "baxian-sing-box-config-check" { nativeBuildInputs = [ pkgs.jq ]; } ''
    ${if hasHostSecrets then ''
      grep -q 'ENC\[' ${hostSecretsFile} || { echo "secrets/hosts/${name}.sops.yaml 没有加密" >&2; exit 1; }
      n=$(grep -c 'recipient: age1' ${hostSecretsFile} || true)
      if [ "$n" != 2 ]; then
        echo "secrets/hosts/${name}.sops.yaml 有 $n 个收件人，应该只有 admin 和 ${name}：检查 .sops.yaml 里这台的规则，" >&2
        echo "再 sops rotate（updatekeys 不换数据密钥）；如果加密给全 fleet 的版本进过 git，这台的密钥也要轮换" >&2
        exit 1
      fi
    '' else ''
      echo "缺 secrets/hosts/${name}.sops.yaml（或没有 git add）：这台的 REALITY 私钥（及域名模式下的 obfs / acme-dns 凭据）都在里面，先跑 add-host.sh" >&2
      exit 1
    ''}
    jq 'def fake:
          if type == "string" and startswith("@@") and endswith("@@") then
            (.[2:-2] | split(":") | last) as $f
            | if ($f | test("uuid")) then "00000000-0000-4000-8000-000000000000"
              elif $f == "reality_private_key" then "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
              else "baxian-build-check" end
          elif type == "object" then map_values(fake)
          elif type == "array" then map(fake)
          else . end;
        fake' ${configTemplate} > config.json
    if grep -q '@@' config.json; then echo "配置骨架里有替换不了的占位符" >&2; exit 1; fi
    HOME=$TMPDIR ${singboxPkg}/bin/sing-box check -c config.json
    ${lib.optionalString cfg.stats.enable ''
      if ! ${singboxPkg}/bin/sing-box version | grep -q with_v2ray_api; then
        echo "开了 stats，但 sing-box 没编进 with_v2ray_api" >&2; exit 1
      fi
    ''}
    ${singboxPkg}/bin/sing-box version | head -1 > $out
  '');

  secretsFile = ../secrets/secrets.sops.yaml;
  # 运行时从固定 /etc 路径读密文，不把密文 store path 写进 unit：避免改别的机器的密钥导致全 fleet 重启。
  secretsPath = "/etc/baxian/secrets.sops.yaml";
  hostSecretsFile = ../secrets/hosts + "/${name}.sops.yaml";
  hasHostSecrets = builtins.pathExists hostSecretsFile;
  hostSecretsPath = "/etc/baxian/host-secrets.sops.yaml";

  # 启动前：解密 → 填充占位符 → 写入 /run（tmpfs, 0600）
  renderConfig = pkgs.writeShellApplication {
    name = "baxian-render-config";
    runtimeInputs = with pkgs; [ sops ssh-to-age jq coreutils gnugrep diffutils ];
    # 1 GB VPS 上运行 Haskell shellcheck 容易 OOM；完整 shellcheck 由本机 scripts/check-all.sh 把关，构建期仅跑 bash -n
    checkPhase = ''
      runHook preCheck
      ${pkgs.stdenv.shellDryRun} "$target"
      runHook postCheck
    '';
    text = ''
      set -euo pipefail
      umask 077

      run_dir=/run/baxian
      # --check：渲染到临时目录，与正在使用的 /run/baxian/config.json 比较。
      #   退出码 0 = 无变化（不用重启），3 = 有变化（需要重启 sing-box），4 = 新配置未通过 sing-box check
      check=0
      if [ "''${1:-}" = --check ]; then
        check=1
        live="$run_dir/config.json"
        if [ -n "''${RENDER_TMP_BASE:-}" ]; then
          tmp_base="$RENDER_TMP_BASE"
        elif [ -d /run ] && [ -w /run ]; then
          tmp_base=/run
        else
          tmp_base="''${TMPDIR:-/tmp}"
        fi
        run_dir=$(mktemp -d "''${tmp_base%/}/baxian-check.XXXXXX")
        trap 'rm -rf "$run_dir"' EXIT
      else
        mkdir -p "$run_dir"
        trap 'rm -f "$run_dir/age.key" "$run_dir/shared.json" "$run_dir/host.json" "$run_dir/secrets.json" "$run_dir/config.json.new" "$run_dir/config.json.tmp"' EXIT
      fi
      mkdir -p "$run_dir"

      # 用机器自己的 SSH host key 派生 age 私钥
      ssh-to-age -private-key -i /etc/ssh/ssh_host_ed25519_key \
        > "$run_dir/age.key"
      chmod 600 "$run_dir/age.key"

      export SOPS_AGE_KEY_FILE="$run_dir/age.key"
      # 共享的用户凭据 + 本机专属凭据合成 {users, hosts: {<本机>: ...}}
      sops -d --output-type json ${secretsPath} > "$run_dir/shared.json"
      if [ -e ${hostSecretsPath} ]; then
        sops -d --output-type json ${hostSecretsPath} > "$run_dir/host.json"
      else
        echo '{}' > "$run_dir/host.json"
      fi
      jq -s --arg host ${lib.escapeShellArg name} '.[0] + {hosts: {($host): .[1]}}' "$run_dir/shared.json" "$run_dir/host.json" > "$run_dir/secrets.json"
      rm -f "$run_dir/shared.json" "$run_dir/host.json"

      jq --arg host ${lib.escapeShellArg name} --slurpfile s "$run_dir/secrets.json" '
        def resolve:
          if type == "string" and startswith("@@") and endswith("@@") then
            . as $orig
            | ( .[2:-2] | split(":") ) as $p
            | ( if   $p[0] == "user"   then $s[0].users[$p[1]][$p[2]]?
                elif $p[0] == "host"   then $s[0].hosts[$host][$p[1]]?
                elif $p[0] == "global" then $s[0][$p[1]]?
                else null end ) as $v
            | if $v == null then $orig else $v end
          elif type == "object" then map_values(resolve)
          elif type == "array"  then map(resolve)
          else . end;
        resolve
      ' ${configTemplate} > "$run_dir/config.json.new"

      if grep -q '@@' "$run_dir/config.json.new"; then
        echo "错误：以下占位符未能解析，secrets.sops.yaml 或 secrets/hosts/${name}.sops.yaml 缺少对应字段：" >&2
        grep -o '@@[^@]*@@' "$run_dir/config.json.new" | sort -u >&2
        exit 1
      fi

      rm -f "$run_dir/secrets.json" "$run_dir/age.key"
      if [ "$check" = 1 ]; then
        if ! ${singboxPkg}/bin/sing-box check -c "$run_dir/config.json.new" >&2; then
          echo "新渲染的 sing-box 配置没通过 sing-box check，不要重启" >&2; exit 4
        fi
        if cmp -s "$run_dir/config.json.new" "$live"; then
          echo "sing-box 配置没有变化"; exit 0
        fi
        echo "sing-box 配置有变化，需要重启"; exit 3
      fi
      mv "$run_dir/config.json.new" "$run_dir/config.json"

      chown --reference="$run_dir" "$run_dir/config.json"

      ${singboxPkg}/bin/sing-box check -c "$run_dir/config.json"
    '';
  };

  # ── 防火墙与端口跳跃 ────────────────────────────────
  fw = lib'.firewallPorts { inherit cfg inbounds dedicatedList; };

  nftRules = builtins.seq assertChecked (pkgs.writeText "baxian.nft" ''
    table inet baxian
    delete table inet baxian
    table inet baxian {
      chain input {
        type filter hook input priority 0; policy accept;
        ${lib.concatMapStringsSep "\n        "
          (p: "tcp dport ${toString p} accept") fw.tcp}
        ${lib.concatMapStringsSep "\n        "
          (p: "udp dport ${toString p} accept") fw.udp}
        ${lib.concatMapStringsSep "\n        "
          (r: "udp dport ${toString r.from}-${toString r.to} accept") fw.udpRanges}
      }
      ${lib.optionalString (cfg.protocols.hysteria2 && cfg.hysteria2HopEnd > cfg.hysteria2HopStart) ''
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        udp dport ${toString (cfg.hysteria2HopStart + 1)}-${toString cfg.hysteria2HopEnd} redirect to :${toString cfg.hysteria2Port}
      }
      ''}
    }
  '');

  hostPorts = {
    tcp = map toString fw.tcp;
    udp = map toString fw.udp
      ++ map (r: if r.from == r.to then toString r.from else "${toString r.from}-${toString r.to}") fw.udpRanges;
  };

  egressGuard = pkgs.writeShellApplication {
    name = "baxian-egress-guard";
    runtimeInputs = with pkgs; [ nftables gawk coreutils ];
    # 完整 shellcheck -s bash 由本机 scripts/check-all.sh 把关，避免 1 GB VPS 构建期拉取 Haskell shellcheck
    checkPhase = ''
      runHook preCheck
      ${pkgs.stdenv.shellDryRun} "$target"
      runHook postCheck
    '';
    text = builtins.readFile ../scripts/egress-guard.sh;
  };

  hostFirewallOpen = pkgs.writeShellScriptBin "baxian-host-firewall-open" ''
    export LC_ALL=C
    tcp="${lib.concatStringsSep " " hostPorts.tcp}"
    udp="${lib.concatStringsSep " " hostPorts.udp}"

    fc=/usr/bin/firewall-cmd
    sc=/usr/bin/systemctl; [ -x "$sc" ] || sc=/bin/systemctl; [ -x "$sc" ] || sc=${pkgs.systemd}/bin/systemctl
    if [ -x "$fc" ] && "$sc" is-active --quiet firewalld; then
      for p in $(for x in $tcp; do echo "$x/tcp"; done) $(for x in $udp; do echo "$x/udp"; done); do
        "$fc" --query-port="$p" >/dev/null 2>&1 || "$fc" --add-port="$p" >/dev/null
        "$fc" --permanent --query-port="$p" >/dev/null 2>&1 || "$fc" --permanent --add-port="$p" >/dev/null
      done
      echo "firewalld 已放行 tcp: $tcp  udp: $udp"
    fi

    ufw_bin=/usr/sbin/ufw; [ -x "$ufw_bin" ] || ufw_bin=$(command -v ufw 2>/dev/null || true)
    if [ -n "$ufw_bin" ] && "$ufw_bin" status 2>/dev/null | ${pkgs.gnugrep}/bin/grep -qi '^Status: active'; then
      ufw_rc=0
      for p in $tcp; do
        "$ufw_bin" allow "$p/tcp" >/dev/null || ufw_rc=1
      done
      for p in $udp; do
        p=''${p/-/:}
        "$ufw_bin" allow "$p/udp" >/dev/null || ufw_rc=1
      done
      if [ "$ufw_rc" = 0 ]; then
        echo "ufw 已放行 tcp: $tcp  udp: $udp"
      else
        echo "警告：部分 ufw 规则放行失败，请人工检查 ufw status（tcp: $tcp  udp: $udp）" >&2
      fi
    fi

    for ipt in /usr/sbin/iptables /usr/sbin/ip6tables; do
      [ -x "$ipt" ] || continue
      "$ipt" -S INPUT 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q -- '-j REJECT' || continue
      for p in $tcp; do
        "$ipt" -C INPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null || "$ipt" -I INPUT -p tcp --dport "$p" -j ACCEPT
      done
      for p in $udp; do
        p=''${p/-/:}
        "$ipt" -C INPUT -p udp --dport "$p" -j ACCEPT 2>/dev/null || "$ipt" -I INPUT -p udp --dport "$p" -j ACCEPT
      done
      echo "$(basename "$ipt") 的 INPUT 有 REJECT，已在前面放行 tcp: $tcp  udp: $udp"
    done
  '';

in
{
  imports = [ ./proxy-options.nix ];

  config = mkIf cfg.enable {

    environment.systemPackages = [ singboxPkg renderConfig ]
      ++ lib.optional cfg.stats.enable pkgs.grpcurl;
    environment.etc."baxian/secrets.sops.yaml".source = secretsFile;
    environment.etc."baxian/host-secrets.sops.yaml" = mkIf hasHostSecrets { source = hostSecretsFile; };
    environment.etc."baxian/config-check".source = configCheck;

    # ── 内核参数 ────────────────────────────────────
    # 放在 /etc/baxian/ 而非 /etc/sysctl.d/，避免 SELinux 环境下宿主 systemd-sysctl 读 store 符号链接报错
    environment.etc."baxian/sysctl.conf".text = ''
      # BBR
      net.core.default_qdisc = fq
      net.ipv4.tcp_congestion_control = bbr
      net.ipv4.tcp_slow_start_after_idle = 0

      # QUIC（Hysteria2 / TUIC / naive-h3）缓冲区
      net.core.rmem_max = 16777216
      net.core.wmem_max = 16777216
    '';

    systemd.services.baxian-sysctl = {
      description = "应用 baxian 内核网络参数";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = "-${pkgs.kmod}/bin/modprobe tcp_bbr";
        ExecStart = "${pkgs.procps}/bin/sysctl -p -e /etc/baxian/sysctl.conf";
      };
    };

    # ── 防火墙 + 端口跳跃 ───────────────────────────
    systemd.services.baxian-firewall = {
      description = "baxian 防火墙与 Hysteria2 端口跳跃";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-pre.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.nftables}/bin/nft -f ${nftRules}";
        ExecStartPost = "${hostFirewallOpen}/bin/baxian-host-firewall-open";
        # 只删自己的 table，不动宿主机既有的 iptables / ufw / docker 规则
        ExecStop = "-${pkgs.nftables}/bin/nft delete table inet baxian";
      };
    };

    # ── sing-box ────────────────────────────────────
    systemd.services.sing-box = {
      description = "sing-box proxy";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" "baxian-firewall.service" ];
      wants = [ "network-online.target" ];

      serviceConfig = {
        Type = "simple";
        DynamicUser = true;
        StateDirectory = "sing-box";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "baxian";
        RuntimeDirectoryMode = "0700";

        ExecStartPre = "+${renderConfig}/bin/baxian-render-config";
        ExecStart = "${singboxPkg}/bin/sing-box run -c /run/baxian/config.json";
      } // lib.optionalAttrs cfg.egressGuard.enable {
        ExecStartPost = "-+${egressGuard}/bin/baxian-egress-guard";
      } // {
        ExecStopPost = "-+${pkgs.nftables}/bin/nft delete table inet baxian-egress";

        Restart = "on-failure";
        RestartSec = "5s";
        # 远端 Nix 构建偶发内存吃紧时优先保住线上代理进程不被 OOM killer 杀掉
        OOMScoreAdjust = -500;

        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];

        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX" ];
        RestrictNamespaces = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" "~@privileged" ];
        # 返回 ENOSYS 而非直接 SIGSYS，兼容老版本 systemd（如 OL8 systemd 239）
        SystemCallErrorNumber = "ENOSYS";
      };
    };

    # ── Nix store 垃圾回收 ──────────────────────────
    systemd.services.baxian-nix-gc = {
      description = "回收 Nix store 旧代际";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.nix}/bin/nix-collect-garbage --delete-older-than 14d";
        Nice = 19;
        IOSchedulingClass = "idle";
      };
    };

    systemd.timers.baxian-nix-gc = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "weekly";
        Persistent = true;
        RandomizedDelaySec = "1h";
      };
    };

    # 审计日志留存期（仅 auditLog = true 时生效）
    environment.etc."systemd/journald.conf.d/60-baxian.conf" = mkIf cfg.auditLog {
      text = ''
        [Journal]
        MaxRetentionSec=${toString cfg.auditRetentionDays}day
      '';
    };
  };
}
