{ lib, ... }:

# ══ 代理用户清单 ══════════════════════════════════════
#
# 这里是「谁能用」的单一事实来源，全 fleet 生效。
# 注意：scripts/client-config.py 直接解析此字面量用户表（不要用 mkIf / let / 合并表达式）。
#
# 开通新用户：
#   1. 在下面加一个条目
#   2. ./scripts/keygen.sh --user <名字> --write-sops  静默生成凭据并直接加密写入 secrets/secrets.sops.yaml
#   3. ./scripts/deploy.sh <主机>          部署（多台用 ./scripts/deploy-fleet.sh --all）
#   4. ./scripts/client-config.py <名字>   生成给对方的配置
#
# 撤销用户：删掉条目 → 重新部署，凭据立即失效。
# 临时停用（保留凭据）：enable = false;

{
  baxian.proxy.users = {

    # ── 主用户（运行 ./scripts/init.sh 时可自动替换为你的用户名）──
    owner = {
      protocols = [ "reality" "hysteria2" ];
      dedicatedInbound = false;
      note = "主用户";
    };

    # ── 访客示例（取消注释并生成凭据即可启用；无域名纯 IP 节点须包含 "reality"）──
    # guest-alice = {
    #   protocols = [ "reality" "hysteria2" ];
    #   note = "Alice · 临时使用";
    #   expires = "2026-12-31";
    # };
  };
}
