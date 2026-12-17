{ config, lib, pkgs, ... }:

# ══ 安全缓解与补丁基线（system-manager 版）══════════════════
#
# 1. 配置型缓解：Nix 能声明的部分（modprobe 规则、去掉 pkexec setuid 位），随部署生效、可复现。
# 2. 补丁基线：每种内核至少应跑到的版本，写成 /etc/baxian/security.json，
#    由 scripts/patch-host.sh 读出来对比并按固定流程升级宿主机（见 docs/runbook.md）。

let
  cfg = config.baxian.security;
  inherit (lib) mkOption mkIf types;
in
{
  options.baxian.security = {
    blockAlgifAead = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Copy Fail（CVE-2026-31431）缓解：禁止加载 algif_aead 内核模块。
        sing-box 在用户态做加密，不依赖 AF_ALG AEAD 接口，屏蔽无代价。
        注意：若内核把 CONFIG_CRYPTO_USER_API_AEAD 编进了内核（=y，如 OL8 UEK6），需升级内核或加启动参数。
      '';
    };

    pkexecNoSetuid = mkOption {
      type = types.bool;
      default = false;
      description = ''
        PwnKit（CVE-2021-4034）缓解：去掉 /usr/bin/pkexec 的 setuid 位。
        仅在 polkit 仍未升级到修复版本的机器上打开（在 hosts-sm/<host>.nix 中设置）。
      '';
    };

    minKernel = mkOption {
      type = types.listOf (types.submodule {
        options = {
          match = mkOption {
            type = types.str;
            description = "匹配 uname -r 的扩展正则（grep -E），区分内核系列";
          };
          min = mkOption {
            type = types.str;
            description = "该系列最低要求版本，patch-host.sh 按数字部分做 sort -V 比较";
          };
          reason = mkOption {
            type = types.str;
            description = "CVE 与发行方公告说明";
          };
        };
      });
      default = [
        {
          match = "^5\\.15\\.0-[0-9]+-oracle$";
          min = "5.15.0-1106-oracle";
          reason = "CVE-2026-31431 Copy Fail；Ubuntu 20.04 linux-oracle-5.15，USN-8462-1";
        }
        {
          match = "^6\\.8\\.0-[0-9]+-generic$";
          min = "6.8.0-117-generic";
          reason = "CVE-2026-31431 Copy Fail；Ubuntu 24.04 linux";
        }
        {
          match = "^5\\.4\\.17-[0-9.]+\\.el8uek\\.";
          min = "5.4.17-2136.355.3.1.el8uek";
          reason = "CVE-2026-31431 Copy Fail + CVE-2026-43284 DirtyFrag；Oracle Linux 8 UEK6，ELSA-2026-50262";
        }
      ];
      description = "内核补丁基线，只写进 /etc/baxian/security.json 供 scripts/patch-host.sh 对比报告，不阻断部署。";
    };
  };

  config = {
    environment.etc."modprobe.d/baxian-cve-2026-31431.conf" = mkIf cfg.blockAlgifAead {
      text = ''
        # Copy Fail（CVE-2026-31431）缓解，由 modules/security-sm.nix 管理，手改会被下次部署覆盖。
        install algif_aead /bin/false
      '';
    };

    systemd.services.baxian-pkexec-nosetuid = mkIf cfg.pkexecNoSetuid {
      description = "去掉 pkexec 的 setuid 位：PwnKit（CVE-2021-4034）缓解（baxian）";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.writeShellScriptBin "baxian-pkexec-nosetuid" ''
          f=/usr/bin/pkexec
          if [ ! -e "$f" ]; then
            echo "没有 $f，跳过"; exit 0
          fi
          if [ -u "$f" ]; then
            ${pkgs.coreutils}/bin/chmod u-s "$f"
            echo "已去掉 $f 的 setuid 位"
          else
            echo "$f 没有 setuid 位"
          fi
        ''}/bin/baxian-pkexec-nosetuid";
      };
    };

    environment.etc."baxian/security.json".text = builtins.toJSON {
      baseline = "baxian-starter-security-v1";
      mitigations = {
        blockAlgifAead = cfg.blockAlgifAead;
        pkexecNoSetuid = cfg.pkexecNoSetuid;
      };
      minKernel = cfg.minKernel;
    };
  };
}
