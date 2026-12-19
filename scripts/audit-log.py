#!/usr/bin/env python3
"""按用户检索代理访问记录。

    ./scripts/audit-log.py                          全部在线节点，最近 24 小时
    ./scripts/audit-log.py --user guest-alice       只看某人
    ./scripts/audit-log.py --since '2 days ago'     指定时间范围
    ./scripts/audit-log.py --host node1 --top 20    某节点访问最多的域名
    ./scripts/audit-log.py --json                   输出 JSON 供归档

前提：目标机的 baxian.proxy.auditLog = true（把日志级别提到 info）。
SSH 目标从 fleet.yaml 的 ssh 字段读取（对应 ~/.ssh/config 别名）。

⚠️ 这些是他人的个人数据。留存期由 auditRetentionDays 控制（默认 30 天），
   journald 会自动滚动删除。导出的 JSON 不受该策略约束，注意自行清理。
"""

import argparse
import json
import re
import shlex
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "scripts"))
import fleet_yaml  # noqa: E402

# 例：[owner] inbound connection to example.com:443
# 或：[owner] inbound packet connection to 1.1.1.1:443（UDP / QUIC / Hysteria2）
LINE_RE = re.compile(
    r"\[(?P<user>[\w.\-]+)\]\s+inbound (?:packet )?connection to\s+(?P<dest>\S+)"
)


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


def fetch(ssh_target, since):
    """从目标机拉取 sing-box 日志（支持非 root 免密 sudo）。"""
    q_since = shlex.quote(since)
    remote = (
        "if [ \"$(id -u)\" = 0 ]; then "
        f"journalctl -u sing-box --since {q_since} --no-pager -o cat; "
        "else "
        f"sudo -n journalctl -u sing-box --since {q_since} --no-pager -o cat; "
        "fi"
    )
    try:
        r = subprocess.run(
            ["ssh", "-o", "ConnectTimeout=8", "-o", "BatchMode=yes", "--", ssh_target, remote],
            capture_output=True, text=True, timeout=120,
        )
    except subprocess.TimeoutExpired:
        return None, "SSH 超时"
    if r.returncode != 0:
        msg = (r.stderr or "").strip().splitlines()
        return None, (msg[-1] if msg else f"退出码 {r.returncode}")
    return r.stdout, None


def parse(text):
    """→ {user: Counter({目标: 次数})}"""
    out = defaultdict(Counter)
    for line in text.splitlines():
        m = LINE_RE.search(line)
        if m:
            dest = m.group("dest").rstrip(",")
            host_only = dest.rsplit(":", 1)[0] if ":" in dest else dest
            out[m.group("user")][host_only] += 1
    return out


def main():
    ap = argparse.ArgumentParser(description="按用户检索代理访问记录")
    ap.add_argument("--host", action="append", help="限定节点，可重复")
    ap.add_argument("--user", help="限定用户")
    ap.add_argument("--since", default="24 hours ago",
                    help="journalctl 时间表达式，默认 '24 hours ago'")
    ap.add_argument("--top", type=int, default=15, help="每人显示的目标数")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    targets = load_host_targets(args.host)
    if not targets:
        sys.exit("fleet.yaml / hosts-sm/ 下没有找到节点配置")

    per_host, errors = {}, {}
    combined = defaultdict(Counter)

    for h, ssh_target in targets:
        text, err = fetch(ssh_target, args.since)
        if err:
            errors[h] = err
            continue
        data = parse(text)
        if args.user:
            data = {k: v for k, v in data.items() if k == args.user}
        per_host[h] = data
        for u, counter in data.items():
            combined[u].update(counter)

    if args.json:
        print(json.dumps({
            "since": args.since,
            "hosts": {h: {u: dict(c) for u, c in d.items()}
                      for h, d in per_host.items()},
            "combined": {u: dict(c) for u, c in combined.items()},
            "errors": errors,
        }, indent=2, ensure_ascii=False))
        return

    print("═" * 62)
    print(f" 访问记录  since {args.since}")
    print("═" * 62)

    for h, _ in targets:
        if h in errors:
            print(f"\n── {h} ──\n  ✗ {errors[h]}")
            continue
        data = per_host.get(h) or {}
        print(f"\n── {h} ──")
        if not data:
            print("  （无记录 —— 该时段无连接，或 auditLog 未启用）")
            continue
        for user in sorted(data):
            total = sum(data[user].values())
            print(f"  {user}  共 {total} 次连接，去重域名 {len(data[user])} 个")

    if combined:
        print("\n" + "═" * 62)
        print(f" 跨节点合并 · 各用户 Top {args.top} 访问目标")
        print("═" * 62)
        for user in sorted(combined):
            c = combined[user]
            print(f"\n▸ {user}   总连接 {sum(c.values())}，去重域名 {len(c)}")
            for dest, n in c.most_common(args.top):
                print(f"    {n:>7}  {dest}")
    elif not errors:
        print("\n（没有解析到任何记录）")
        print("检查：目标机是否设了 baxian.proxy.auditLog = true？")

    if errors:
        print(f"\n⚠️  {len(errors)} 个节点查询失败：{', '.join(errors)}")

    print("""
⚠️ 以上为他人的个人数据。仅用于排查滥用，不要另作他用；
   导出的 JSON 不受 auditRetentionDays 约束，用完请自行删除。""")


if __name__ == "__main__":
    main()
