{ config, lib, pkgs, name, site ? { }, ... }:

# ══ fleet 状态自报（可选扩展）══════════════════════════════
#
# 仅在 fleet.yaml 的 site.fleet_ingest_domain 非空（或显式开启 baxian.fleetReport.enable = true）时启用。
# 单节点起步未配仪表盘时自动保持关闭，不会产生无意义的定时失败日志。
#
# 开启后：每 5 分钟运行只读探针 scripts/fleet-probe.sh，用本机 SSH host key 签名，
# POST 到 https://<site.fleet_ingest_domain>/api/report。无需往节点下发任何额外密钥。

let
  cfg = config.baxian.fleetReport;
  ingestDomain = site.fleet_ingest_domain or "";
  inherit (lib) mkOption mkIf types;

  report = pkgs.writeShellScriptBin "baxian-fleet-report" ''
    set -uo pipefail
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT

    raw=$(DOMAIN=${lib.escapeShellArg cfg.domain} \
      ${pkgs.bash}/bin/bash ${../scripts/fleet-probe.sh})
    ${pkgs.jq}/bin/jq -n --arg host ${lib.escapeShellArg name} --arg ts "$(date +%s)" --arg raw "$raw" \
      '{host: $host, ts: ($ts | tonumber), raw: $raw}' > "$tmp/body.json"

    ${pkgs.openssh}/bin/ssh-keygen -q -Y sign -f /etc/ssh/ssh_host_ed25519_key \
      -n baxian-fleet-report "$tmp/body.json" || { echo "签名失败" >&2; exit 1; }
    sig=$(grep -v -- '-----' "$tmp/body.json.sig" | tr -d '\n')

    code=$(${pkgs.curl}/bin/curl -sS -o "$tmp/resp" -w '%{http_code}' --max-time 20 --retry 2 --retry-delay 5 \
      --cacert ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt \
      -H 'content-type: application/json' -H "x-fleet-signature: $sig" \
      --data-binary @"$tmp/body.json" ${lib.escapeShellArg cfg.url}) || { echo "上报失败（网络）" >&2; exit 1; }
    case "$code" in
      204) ;;
      *) echo "上报失败：HTTP $code $(head -c 200 "$tmp/resp")" >&2; exit 1 ;;
    esac
  '';
in
{
  options.baxian.fleetReport = {
    enable = mkOption {
      type = types.bool;
      default = ingestDomain != "";
      description = "每 5 分钟把只读探针结果签名后上报给 fleet 仪表盘。默认在 fleet.yaml 配了 site.fleet_ingest_domain 时自动开启。";
    };
    url = mkOption {
      type = types.str;
      default = if ingestDomain != "" then "https://${ingestDomain}/api/report" else "";
      description = "上报地址（cloudflare/fleet-worker.js），默认取 site.fleet_ingest_domain";
    };
    domain = mkOption {
      type = types.str;
      default = config.baxian.proxy.domain or "";
      defaultText = "config.baxian.proxy.domain";
      description = "本机域名，探针用它查找 ACME 证书文件";
    };
  };

  config = mkIf (cfg.enable && cfg.url != "") {
    systemd.services.baxian-fleet-report = {
      description = "fleet 状态上报（只读探针 + host key 签名）";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${report}/bin/baxian-fleet-report";
        TimeoutStartSec = "90s";
        Nice = 10;
        IOSchedulingClass = "idle";
        PrivateTmp = true;
        ProtectSystem = "full";
        ProtectHome = "read-only";
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
      };
    };

    systemd.timers.baxian-fleet-report = {
      description = "每 5 分钟上报 fleet 状态";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "5min";
        RandomizedDelaySec = "20s";
        AccuracySec = "10s";
      };
    };
  };
}
