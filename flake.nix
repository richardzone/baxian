{
  description = "baxian-starter — Nix system-manager + sing-box 自建代理节点模板";

  inputs = {
    # 用 unstable 而非 stable：sing-box 迭代快，协议侧希望跟得上上游。
    # 若想更保守，换成 nixos-XX.YY 分支后运行 nix flake update 即可。
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # 在现有 Linux（Ubuntu / Debian / Oracle Linux 等）上用 Nix 声明式管服务，不动系统盘。
    system-manager = {
      url = "github:numtide/system-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # 注意：sops-nix 在 system-manager 下只是存根（不支持 activation script），
    # 因此密钥由 modules/proxy-sm.nix 的启动前脚本在 /run（tmpfs）里按主机 SSH host key 派生 age 密钥解密。
  };

  outputs = { self, nixpkgs, system-manager, ... }:
    let
      # ── fleet 定义 ──────────────────────────────────
      # 单一事实来源是根目录的 fleet.yaml（site 配置、机器列表、架构、域名、上线状态、host_key 等）。
      # Nix 读不了 YAML，这里读的是从它生成的 fleet.json：
      #   改了 fleet.yaml → python3 scripts/fleet_yaml.py --write-json → 一起提交
      fleetData = builtins.fromJSON (builtins.readFile ./fleet.json);
      site = fleetData.site or { };
      fleet = fleetData.hosts or { };   # name → { system, domain, status }

      mkHost = hname: hcfg: system-manager.lib.makeSystemConfig {
        modules = [
          ./modules/base-sm.nix
          ./modules/proxy-sm.nix
          ./modules/users.nix
          ./modules/fleet-report.nix    # 仅在 fleet.yaml 配了 site.fleet_ingest_domain 时启用
          ./modules/security-sm.nix     # 安全缓解（CVE modprobe 规则等）和内核补丁基线
          (./hosts-sm + "/${hname}.nix")
          { nixpkgs.hostPlatform = hcfg.system; }
        ];
        # fleetHost：这台机器在 fleet.yaml 里的条目（system / domain / status）
        # site：fleet.yaml 顶层 site 段（acme_email / fleet_ingest_domain 等，零硬编码）
        specialArgs = { name = hname; fleetHost = hcfg; inherit site; };
      };

      forAllSystems = nixpkgs.lib.genAttrs [
        "aarch64-darwin" "x86_64-darwin" "aarch64-linux" "x86_64-linux"
      ];
    in
    {
      # ── 部署 ────────────────────────────────────────
      #   ./scripts/deploy.sh <host>
      # 把 git 跟踪的文件同步到目标机（或 --builder），在远端构建并 switch。
      systemConfigs = nixpkgs.lib.mapAttrs mkHost fleet;

      # ── 开发 shell ─────────────────────────────────
      devShells = forAllSystems (system:
        let pkgs = nixpkgs.legacyPackages.${system};
        in {
          default = pkgs.mkShell {
            packages = with pkgs; [
              sops
              age
              ssh-to-age
              jq
              sing-box
              grpcurl
              python3
            ];
            shellHook = ''
              echo "baxian-starter devshell"
              echo "  初始化：./scripts/init.sh"
              echo "  加节点：./scripts/add-host.sh <host> --ssh user@ip --key ~/.ssh/id_ed25519"
              echo "  部署：  ./scripts/deploy.sh <host>（多台：./scripts/deploy-fleet.sh --all）"
              echo "  总检：  ./scripts/check-all.sh"
            '';
          };
        });
    };
}
