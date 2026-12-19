#!/usr/bin/env python3
"""按用户流量统计报表。

    ./scripts/traffic-report.py                 全部在线节点，按用户汇总
    ./scripts/traffic-report.py node1 node2     指定节点
    ./scripts/traffic-report.py --reset         读取后清零（月度结算用）
    ./scripts/traffic-report.py --json          输出 JSON，便于存档

前提：目标机已开启 baxian.proxy.stats.enable = true（会带 with_v2ray_api 从源码构建 sing-box），
且目标机 PATH 中有 grpcurl（或从本机通过 SSH 转发查询）。
SSH 目标从 fleet.yaml 的 ssh 字段读取（对应 ~/.ssh/config 别名）。

⚠️ 计数器在内存中，sing-box 重启即归零。需要严格月度账请定期 --json 落盘。
"""

import argparse
import json
import re
import shlex
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "scripts"))
import fleet_yaml  # noqa: E402

STAT_RE = re.compile(r"^(user|inbound|outbound)>>>(.+?)>>>traffic>>>(uplink|downlink)$")


def load_host_targets(selected=None):
    """返回 [(name, ssh_target), ...]，优先从 fleet.yaml 读取 SSH 别名。"""
    fleet = fleet_yaml.load()
    by_name = {h["name"]: h for h in (fleet.get("hosts") or []) if h.get("name")}
    if selected:
        return [(h, (by_name.get(h) or {}).get("ssh") or h) for h in selected]
    targets = []
    for h in fleet.get("hosts") or []:
        if h.get("stack") == "system-manager" and h.get("status") in ("live", "pending") and h.get("ssh"):
            targets.append((h["name"], h["ssh"]))
    if not targets:
        for p in sorted((REPO / "hosts-sm").glob("*.nix")):
            if not p.stem.startswith("_"):
                targets.append((p.stem, (by_name.get(p.stem) or {}).get("ssh") or p.stem))
    return targets


def human(n):
    for unit, size in (("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)):
        if n >= size:
            return f"{n / size:.2f} {unit}"
    return f"{n} B"


def query(ssh_target, reset):
    """在目标机上执行 grpcurl，返回 {(kind, name, direction): bytes}。"""
    payload = json.dumps({"patterns": [""], "reset": reset})
    remote = (
        "PATH=\"$PATH:/run/system-manager/sw/bin\" "
        f"grpcurl -plaintext -d {shlex.quote(payload)} 127.0.0.1:8080 "
        "experimental.v2rayapi.StatsService/QueryStats"
    )
    try:
        out = subprocess.run(
            ["ssh", "-o", "ConnectTimeout=8", "-o", "BatchMode=yes", "--", ssh_target, remote],
            capture_output=True, text=True, timeout=45,
        )
    except subprocess.TimeoutExpired:
        return None, "SSH 超时"

    if out.returncode != 0:
        msg = (out.stderr or "").strip().splitlines()
        return None, (msg[-1] if msg else f"退出码 {out.returncode}")

    try:
        data = json.loads(out.stdout or "{}")
    except json.JSONDecodeError:
        return None, "返回内容不是合法 JSON（v2ray_api 未启用？）"

    stats = {}
    for item in data.get("stat", []) or []:
        m = STAT_RE.match(item.get("name", ""))
        if m:
            stats[(m.group(1), m.group(2), m.group(3))] = int(item.get("value") or 0)
    return stats, None


def main():
    ap = argparse.ArgumentParser(description="sing-box 按用户流量统计")
    ap.add_argument("hosts", nargs="*", help="节点名，留空则全部")
    ap.add_argument("--reset", action="store_true", help="读取后清零计数器（月度结算用）")
    ap.add_argument("--json", action="store_true", help="输出 JSON")
    args = ap.parse_args()

    targets = load_host_targets(args.hosts)
    if not targets:
        sys.exit("fleet.yaml / hosts-sm/ 下没有找到任何节点配置")

    now = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    per_host, errors = {}, {}
    totals = defaultdict(lambda: {"uplink": 0, "downlink": 0})

    for h, ssh_target in targets:
        stats, err = query(ssh_target, args.reset)
        if err:
            errors[h] = err
            continue
        per_host[h] = stats
        for (kind, nm, direction), val in stats.items():
            if kind == "user":
                totals[nm][direction] += val

    if args.json:
        print(json.dumps({
            "timestamp": now,
            "reset": args.reset,
            "totals": {u: dict(v) for u, v in totals.items()},
            "per_host": {
                h: {f"{k}>>>{n}>>>{d}": v for (k, n, d), v in s.items()}
                for h, s in per_host.items()
            },
            "errors": errors,
        }, indent=2, ensure_ascii=False))
        return

    print("═" * 60)
    print(f" 流量统计  {now}")
    if args.reset:
        print(" ⚠️  --reset：计数器已清零")
    print("═" * 60)

    for h, _ in targets:
        if h in errors:
            print(f"\n── {h} ──\n  ✗ {errors[h]}")
            continue

        stats = per_host[h]
        print(f"\n── {h} ──")
        if not stats:
            print("  （无数据 —— 尚无流量，或 stats.enable 未开启）")
            continue

        users = sorted({n for (k, n, _) in stats if k == "user"})
        if users:
            print(f"  {'用户':<22}{'上行':>14}{'下行':>14}")
            print(f"  {'-' * 20:<22}{'-' * 12:>14}{'-' * 12:>14}")
            for u in users:
                up = stats.get(("user", u, "uplink"), 0)
                dn = stats.get(("user", u, "downlink"), 0)
                print(f"  {u:<22}{human(up):>14}{human(dn):>14}")

        guests = sorted({n for (k, n, _) in stats
                         if k == "inbound" and n.startswith("dedicated-")})
        if guests:
            print("  ── 独立 inbound（按人归因）──")
            for g in guests:
                up = stats.get(("inbound", g, "uplink"), 0)
                dn = stats.get(("inbound", g, "downlink"), 0)
                print(f"  {g:<22}{human(up):>14}{human(dn):>14}")

    if totals:
        print("\n" + "═" * 60)
        print(" 跨节点合计")
        print("═" * 60)
        print(f"  {'用户':<22}{'上行':>14}{'下行':>14}{'合计':>14}")
        print(f"  {'-' * 20:<22}{'-' * 12:>14}{'-' * 12:>14}{'-' * 12:>14}")
        for u in sorted(totals, key=lambda x: -(totals[x]["uplink"] + totals[x]["downlink"])):
            up, dn = totals[u]["uplink"], totals[u]["downlink"]
            print(f"  {u:<22}{human(up):>14}{human(dn):>14}{human(up + dn):>14}")

    if errors:
        print(f"\n⚠️  {len(errors)} 个节点查询失败：{', '.join(errors)}")

    print("""
月度结算：
  每月 1 号跑 --reset --json 并把输出存档，例如
    ./scripts/traffic-report.py --reset --json > reports/$(date +%Y-%m).json
  计数器不持久化，sing-box 重启会归零，所以要定期落盘而非依赖实时查询。""")


if __name__ == "__main__":
    main()
