#!/usr/bin/env bash
#
# 从本机通过 SSH 只读采集 fleet 状态，写入 build/fleet-status.json。
#
#   ./scripts/fleet-status.sh                 探测 fleet.yaml 里所有在跑的机器
#   ./scripts/fleet-status.sh node1 node2     只探测指定几台
#
# 本地查看快照：./scripts/fleet-status.sh && python3 scripts/fleet-dashboard.py --local

set -uo pipefail

case "${1:-}" in
  -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
esac

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO" || exit 1
rawdir="build/fleet-raw"
mkdir -p "$rawdir"

ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3)

probe_one() {
  local name="$1" target="$2" domain="$3" raw q_domain
  if [[ ! "$name" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$name" == *".."* ]]; then
    echo "错误：非法的节点名「${name}」" >&2
    return 1
  fi
  raw="$rawdir/${name}.txt"
  printf -v q_domain '%q' "$domain"
  ssh "${ssh_opts[@]}" -- "$target" "DOMAIN=${q_domain} bash -s" <scripts/fleet-probe.sh >"$raw.tmp" 2>"$raw.err"
  mv "$raw.tmp" "$raw"
}

targets=$(python3 scripts/fleet_yaml.py --probe-targets) || { echo "读 fleet.yaml 失败" >&2; exit 1; }
only=("$@")
selected=()
while IFS= read -r line; do
  [ -n "$line" ] || continue
  IFS=$'\x1f' read -r name target domain _stack <<<"${line//$'\t'/$'\x1f'}"
  [ -n "$name" ] || continue
  if [ ${#only[@]} -gt 0 ] && [[ ! " ${only[*]} " == *" ${name} "* ]]; then continue; fi
  if [[ ! "$name" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$name" == *".."* ]]; then
    echo "跳过非法节点名：${name}" >&2
    continue
  fi
  selected+=("$name")
  echo "探测 ${name}（${target}）…" >&2
  probe_one "$name" "$target" "$domain" &
done <<<"$targets"
wait
[ ${#selected[@]} -gt 0 ] || { echo "没有可探测的机器（先用 add-host.sh 接入节点）" >&2; exit 1; }

python3 - "build/fleet-status.json" "$rawdir" "${selected[@]}" <<'PY'
import json, os, sys, time
from pathlib import Path

out_path, rawdir, names = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:]
hosts = {}
if out_path.exists():
    try:
        hosts = json.loads(out_path.read_text()).get("hosts", {})
        hosts = {k: v for k, v in hosts.items() if "raw" in v or "error" in v and "ok" not in v}
    except Exception:
        hosts = {}
now = int(time.time())
bad = []
for n in names:
    raw = (rawdir / f"{n}.txt").read_text(errors="replace") if (rawdir / f"{n}.txt").exists() else ""
    err = (rawdir / f"{n}.txt.err").read_text(errors="replace").strip() if (rawdir / f"{n}.txt.err").exists() else ""
    entry = {"raw": raw, "received_at": now, "source": "mac"}
    if "\n@end" not in "\n" + raw:
        entry["error"] = err.splitlines()[-1] if err else "探针没有跑完（输出被截断）"
        bad.append(n)
    hosts[n] = entry
tmp = out_path.with_suffix(".json.tmp")
tmp.write_text(json.dumps({"generated_at": now, "probed": names, "hosts": hosts}, ensure_ascii=False, indent=1))
os.replace(tmp, out_path)
print(f"已写入 {out_path}：{len(names) - len(bad)} 台成功" + (f"，失败：{' '.join(bad)}" if bad else ""), file=sys.stderr)
PY
