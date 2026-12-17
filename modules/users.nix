{ lib, ... }:

# ══ 代理用户清单 ══════════════════════════════════════
#
# 这里是「谁能用」的单一事实来源，全 fleet 生效。
# 注意：scripts/client-config.py 直接解析此字面量用户表（不要用 mkIf / let / 合并表达式）。
#
# 开通新用户：
#   1. 在下面加一个条目
#   2. ./scripts/keygen.sh --user <名字>   生成凭据
#   3. SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops secrets/secrets.sops.yaml  粘进 users 段并保存
#   4. ./scripts/deploy.sh <主机>          部署（多台用 ./scripts/deploy-fleet.sh --all）
#   5. ./scripts/client-config.py <名字>   生成给对方的配置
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

    # ── 访客示例（取消注释并生成凭据即可启用）──
    # guest-alice = {
    #   protocols = [ "hysteria2" ];
    #   note = "Alice · 临时使用";
    #   expires = "2026-12-31";
    # };
  };
}
