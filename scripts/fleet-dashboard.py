#!/usr/bin/env python3
"""打包 fleet 仪表盘：fleet.yaml → Worker 用的静态资源；或单文件本地离线 HTML。

    python3 scripts/fleet-dashboard.py            生成 build/fleet-site/（供 publish-fleet-dashboard.sh 上传）
    python3 scripts/fleet-dashboard.py --local    生成 build/fleet-dashboard.html：单文件，内嵌本地探针数据

页面含 IP 和台账信息，线上发布时务必放在 Cloudflare Access 后面，不可公开。
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fleet_yaml  # noqa: E402

REPO = fleet_yaml.REPO
CF = REPO / "cloudflare"


def subscription_status(fleet: dict) -> dict[str, str]:
    return {n: h["status"] for n, h in fleet_yaml.nix_export(fleet)["hosts"].items()
            if (REPO / "hosts-sm" / f"{n}.nix").exists()}


def load_targets(path: Path) -> dict | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    t = data.get("targets") if isinstance(data, dict) else None
    if not isinstance(t, dict) or not all(isinstance(v, str) and v.startswith("/nix/store/") for v in t.values()):
        print(f"⚠️  {path} 格式不对，忽略（部署状态显示「未知」）", file=sys.stderr)
        return None
    return {"ref": str(data.get("ref") or ""), "evaluated_at": int(data.get("evaluated_at") or 0), "targets": t}


def build_inventory(fleet: dict, targets: dict | None = None) -> dict:
    inv = dict(fleet)
    inv["subs"] = subscription_status(fleet)
    if targets:
        inv["targets"] = targets
    inv["published_at"] = int(time.time())
    return inv


def mac_reports(status_path: Path) -> dict:
    if not status_path.exists():
        return {}
    data = json.loads(status_path.read_text(encoding="utf-8"))
    return data.get("hosts") or {}


def script_json(obj) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).replace("<", "\\u003c")


SHELL = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<title>baxian fleet</title>
{style}
</head>
<body><main><p class="muted">加载中…</p></main>
<script type="application/json" id="inventory">{inventory}</script>
{extra}
{script}
</body></html>
"""


def inline_bundle() -> str:
    core = (CF / "fleet-core.js").read_text(encoding="utf-8")
    ui = (CF / "fleet-ui.js").read_text(encoding="utf-8")
    ui = re.sub(r"^import \{[^}]*\} from \"\./fleet-core\.js\";\n", "", ui, flags=re.M | re.S)
    js = re.sub(r"^export ", "", core + "\n" + ui, flags=re.M)
    return js.replace("</script", "<\\/script")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--local", action="store_true", help="生成单文件 build/fleet-dashboard.html")
    ap.add_argument("--status", default=str(REPO / "build" / "fleet-status.json"))
    ap.add_argument("--out", help="输出位置（默认 build/fleet-site/ 或 build/fleet-dashboard.html）")
    ap.add_argument("--targets", default=str(REPO / "build" / "fleet-targets.json"))
    args = ap.parse_args()

    fleet = fleet_yaml.load()
    inv = build_inventory(fleet, load_targets(Path(args.targets)))
    reports = mac_reports(Path(args.status))

    if args.local:
        out = Path(args.out or REPO / "build" / "fleet-dashboard.html")
        out.parent.mkdir(parents=True, exist_ok=True)
        html = SHELL.format(
            style=f"<style>{(CF / 'fleet.css').read_text(encoding='utf-8')}</style>",
            inventory=script_json(inv),
            extra=f'<script type="application/json" id="reports">{script_json(reports)}</script>',
            script=f'<script type="module">{inline_bundle()}</script>',
        )
        out.write_text(html, encoding="utf-8")
        print(f"已生成 {out}（本地快照，{len(reports)} 台机器数据）", file=sys.stderr)
        return 0

    site = Path(args.out or REPO / "build" / "fleet-site")
    site.mkdir(parents=True, exist_ok=True)
    (site / "inventory.json").write_text(json.dumps(inv, ensure_ascii=False), encoding="utf-8")
    (site / "mac-reports.json").write_text(json.dumps(reports, ensure_ascii=False), encoding="utf-8")
    (site / "index.html").write_text(SHELL.format(
        style='<link rel="stylesheet" href="/fleet.css">',
        inventory=script_json(inv),
        extra="",
        script='<script type="module" src="/fleet-ui.js"></script>',
    ), encoding="utf-8")
    print(f"已生成 {site}/（inventory、mac-reports、index.html；{len(reports)} 台机器有本地探针兜底）", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
