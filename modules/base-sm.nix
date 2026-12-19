{ config, lib, pkgs, name, ... }:

# ══ 系统基础（system-manager 版）══════════════════════════
#
# 在现有 Linux 上用 Nix 声明式管理通用基础项，不动系统盘。
# sysctl、防火墙、端口跳跃、Nix GC 在 modules/proxy-sm.nix 里（从同一份 inbounds 推导端口）。

let
  cfg = config.baxian.base;
  inherit (lib) mkOption mkIf types;
in
{
  options.baxian.base = {
    requireTimeSync = mkOption {
      type = types.bool;
      default = true;
      description = ''
        部署前断言系统时钟已同步。

        REALITY 握手会校验时间戳（max_time_difference 默认 1 分钟），时钟漂移会让客户端连不上，
        且报错不会提到时间 —— 表现为"服务在跑、端口在听、就是连不上"。宁可在部署前挡住。
      '';
    };

    installVnstat = mkOption {
      type = types.bool;
      default = true;
      description = "安装 vnstat 统计出站流量（适合监控月度出站配额）";
    };

    disableRpcbind = mkOption {
      type = types.bool;
      default = true;
      description = ''
        关闭宿主的 rpcbind（111/tcp+udp）。部分云镜像默认开着它，对公网暴露可能被利用做 UDP 反射放大。
        有 NFS 挂载的机器会自动跳过。
      '';
    };
  };

  config = {
    # system-manager 默认开启 userborn，会按 NixOS 方式重写宿主的 /etc/passwd 与 /etc/shadow，
    # 在部分发行版（如 Oracle Linux 8）上可能破坏 root shell 或 SELinux 标签。
    # sing-box 使用 systemd DynamicUser，不需要 userborn，一律关闭。
    services.userborn.enable = lib.mkForce false;

    # SELinux：selinux-policy 太旧（< 3.14.3-111，RHBZ#2118784）时 init_t 读不了
    # /var/lib 下的符号链接，DynamicUser + StateDirectory 的服务一启动就报 238。
    # 注意：name 不能含空格（上游 system-manager 的 preActivationAssertionScript 未给 failed_assertions+=${name} 加引号）。
    system-manager.preActivationAssertions.selinux-var-lib-symlink = {
      enable = true;
      name = "selinux-var-lib-symlink";
      script = ''
        if [ -x /usr/sbin/getenforce ] && [ "$(/usr/sbin/getenforce)" = Enforcing ] && [ -x /usr/bin/sesearch ]; then
          if ! /usr/bin/sesearch -A -s init_t -t var_lib_t -c lnk_file -p read 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q read; then
            echo "selinux-policy 太旧（RHBZ#2118784）：DynamicUser + StateDirectory 会报 238。" >&2
            echo "修复：./scripts/deploy.sh <host> --prepare（会升级 selinux-policy-targeted）" >&2
            exit 1
          fi
        fi
      '';
    };

    # ── 部署前时钟同步检查 ──────────────────────────────
    system-manager.preActivationAssertions = {
      clock-synced = {
        enable = cfg.requireTimeSync;
        name = "系统时钟已同步";
        script = ''
          # 优先问 chrony（不走 dbus），再用宿主 timedatectl 兜底，避免老版本 systemd 的 dbus 兼容问题
          if command -v chronyc >/dev/null 2>&1 \
             && chronyc tracking 2>/dev/null | ${pkgs.gnugrep}/bin/grep -Eq '^Leap status +: Normal'; then
            exit 0
          fi
          tdc=/usr/bin/timedatectl
          [ -x "$tdc" ] || tdc=${pkgs.systemd}/bin/timedatectl
          if ${pkgs.coreutils}/bin/timeout 5 "$tdc" show -p NTPSynchronized --value 2>/dev/null \
             | ${pkgs.gnugrep}/bin/grep -q yes; then
            exit 0
          fi
          echo "系统时钟未同步 —— REALITY 握手会因时间戳偏差失败，且报错不会提到时间。" >&2
          echo "修复：sudo timedatectl set-ntp true && sleep 5 && timedatectl status" >&2
          echo "确认无误后重试部署；或临时设 baxian.base.requireTimeSync = false 跳过。" >&2
          exit 1
        '';
      };
    };

    environment.systemPackages = with pkgs; [
      jq
      dig
    ] ++ lib.optional cfg.installVnstat vnstat;

    # ── 关闭无用的 rpcbind ──────────────────────────────
    systemd.services.baxian-disable-rpcbind = mkIf cfg.disableRpcbind {
      description = "关闭无用的 rpcbind（baxian）";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Environment = "PATH=/usr/sbin:/usr/bin:/sbin:/bin";
        # writeShellScriptBin：SELinux 下 store 根目录脚本为 default_t，放 bin/ 下才是 bin_t
        ExecStart = "${pkgs.writeShellScriptBin "baxian-disable-rpcbind" ''
          sc=/usr/bin/systemctl; [ -x "$sc" ] || sc=/bin/systemctl
          if ${pkgs.gnugrep}/bin/grep -qE ' nfs4? ' /proc/mounts; then
            echo "有 NFS 挂载，保留 rpcbind"; exit 0
          fi
          for u in rpcbind.socket rpcbind.service; do
            if "$sc" is-enabled --quiet "$u" 2>/dev/null || "$sc" is-active --quiet "$u" 2>/dev/null; then
              "$sc" disable --now "$u" && echo "已关闭 $u"
            fi
          done
        ''}/bin/baxian-disable-rpcbind";
      };
    };

    # ── 流量统计（独立于宿主 apt/dnf 的 vnstat）─────────
    systemd.services.baxian-vnstat = mkIf cfg.installVnstat {
      description = "vnstat 流量统计（baxian）";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.vnstat}/bin/vnstatd -n --config /etc/vnstat-baxian.conf";
        Restart = "on-failure";
        RestartSec = "10s";
        StateDirectory = "vnstat-baxian";
        DynamicUser = true;
      };
    };

    environment.etc."vnstat-baxian.conf" = mkIf cfg.installVnstat {
      text = ''
        DatabaseDir "/var/lib/private/vnstat-baxian"
        # 留空表示自动选择默认路由所在网卡
        Interface ""
        UnitMode 1
      '';
    };
  };
}
