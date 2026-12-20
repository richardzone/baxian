#!/usr/bin/env python3
"""读 fleet.yaml。有 PyYAML 就用它，没有就用内置子集解析器。

子集规则写在 fleet.yaml 文件头：两空格缩进的映射 / "- " 列表、标量、行内列表、# 注释。
日期一律按字符串返回（PyYAML 会转成 date，这里统一转回字符串，保证两条路径结果一致）。

命令行见 python3 scripts/fleet_yaml.py --help。
"""

from __future__ import annotations

import datetime as _dt
import json
import os
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

# FLEET_YAML 环境变量可指向另一份清单（测试用）
DEFAULT_PATH = Path(os.environ.get("FLEET_YAML") or REPO / "fleet.yaml")
JSON_PATH = Path(os.environ.get("FLEET_JSON") or REPO / "fleet.json")


def _strip_comment(line: str) -> str:
    out, quote = [], None
    for i, ch in enumerate(line):
        if quote:
            if ch == quote:
                quote = None
        elif ch in "\"'":
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1] in " \t"):
            break
        out.append(ch)
    return "".join(out).rstrip()


def _split_inline_list(s: str) -> list[str]:
    items, cur, quote = [], [], None
    for ch in s:
        if quote:
            cur.append(ch)
            if ch == quote:
                quote = None
        elif ch in "\"'":
            quote = ch
            cur.append(ch)
        elif ch == ",":
            items.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
    last = "".join(cur).strip()
    if last:
        items.append(last)
    return items


def _scalar(s: str):
    s = s.strip()
    if s == "" or s in ("null", "~"):
        return None
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'":
        return s[1:-1]
    if s.startswith("[") and s.endswith("]"):
        return [_scalar(x) for x in _split_inline_list(s[1:-1])]
    if s in ("true", "false"):
        return s == "true"
    if re.fullmatch(r"-?\d+", s):
        return int(s)
    if re.fullmatch(r"-?\d+\.\d*", s):
        return float(s)
    return s


def _parse_subset(text: str):
    lines = []
    for raw in text.splitlines():
        if "\t" in raw[: len(raw) - len(raw.lstrip())]:
            raise ValueError(f"fleet.yaml 不允许用 tab 缩进：{raw!r}")
        line = _strip_comment(raw)
        if line.strip():
            lines.append((len(line) - len(line.lstrip(" ")), line.strip()))

    pos = 0

    def parse_block(indent: int):
        nonlocal pos
        if pos >= len(lines):
            return None
        if lines[pos][1].startswith("- ") or lines[pos][1] == "-":
            return parse_list(indent)
        return parse_map(indent)

    def parse_map(indent: int, first: tuple[str, str] | None = None):
        nonlocal pos
        result: dict = {}
        pending = first
        while True:
            if pending is not None:
                key, rest = pending
                pending = None
            else:
                if pos >= len(lines) or lines[pos][0] != indent or lines[pos][1].startswith("- "):
                    if pos < len(lines) and lines[pos][0] > indent:
                        raise ValueError(f"缩进不对：{lines[pos][1]!r}")
                    return result
                text_ = lines[pos][1]
                m = re.match(r"^([^:]+?):(\s+(.*))?$", text_)
                if not m:
                    raise ValueError(f"无法解析的行：{text_!r}")
                key, rest = m.group(1).strip(), (m.group(3) or "")
                pos += 1
            key = _scalar(key) if key[:1] in "\"'" else key
            if rest.strip() == "":
                if pos < len(lines) and lines[pos][0] > indent:
                    result[key] = parse_block(lines[pos][0])
                elif pos < len(lines) and lines[pos][0] == indent and lines[pos][1].startswith("- "):
                    result[key] = parse_list(indent)
                else:
                    result[key] = None
            else:
                result[key] = _scalar(rest)

    def parse_list(indent: int):
        nonlocal pos
        result = []
        while pos < len(lines) and lines[pos][0] == indent and lines[pos][1].startswith("-"):
            item = lines[pos][1][1:].strip()
            pos += 1
            if item == "":
                result.append(parse_block(lines[pos][0]) if pos < len(lines) and lines[pos][0] > indent else None)
                continue
            m = re.match(r"^([^:\[\]\"']+?):(\s+(.*))?$", item)
            if m:
                result.append(parse_map(indent + 2, (m.group(1).strip(), m.group(3) or "")))
            else:
                result.append(_scalar(item))
        return result

    data = parse_block(lines[0][0]) if lines else {}
    if pos != len(lines):
        raise ValueError(f"第 {pos + 1} 个有效行之后无法解析：{lines[pos][1]!r}")
    return data


def _normalize(obj):
    if isinstance(obj, dict):
        return {str(k): _normalize(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_normalize(v) for v in obj]
    if isinstance(obj, (_dt.date, _dt.datetime)):
        return obj.isoformat()
    return obj


def load(path: Path | str | None = None, force_subset: bool = False) -> dict:
    if path is None:
        path = Path(os.environ.get("FLEET_YAML") or DEFAULT_PATH)
    text = Path(path).read_text(encoding="utf-8")
    if not force_subset:
        try:
            import yaml  # type: ignore
        except ImportError:
            pass
        else:
            return _normalize(yaml.safe_load(text))
    return _normalize(_parse_subset(text))


PROBE_SKIP = {"retired", "planned"}
NIX_STATUSES = {"live", "pending"}   # 进 flake 的机器（对应 hosts-sm/<name>.nix；planned 尚未建文件）
SMALL_RAM_GB = 0.85                  # 低于此值视为微型实例（拦 512 MB / 682 MB，不误伤标称 1 GB 实测 ~0.95 GB）


def probe_targets(fleet: dict):
    for h in fleet.get("hosts") or []:
        if h.get("status") in PROBE_SKIP or not h.get("ssh"):
            continue
        yield h["name"], h["ssh"], h.get("domain") or "", h.get("stack") or ""


def nix_export(fleet: dict) -> dict:
    site = dict(fleet.get("site") or {})
    hosts = {}
    for h in fleet.get("hosts") or []:
        if h.get("stack") != "system-manager" or h.get("status") not in NIX_STATUSES:
            continue
        arch = (h.get("shape") or {}).get("arch")
        if arch not in ("x86_64", "aarch64"):
            raise ValueError(f"fleet.yaml 里 {h['name']} 的 shape.arch 应为 x86_64 或 aarch64，实际是 {arch!r}")
        domain = h.get("domain") or ""
        ip = h.get("ip") or ""
        if not domain and not ip:
            raise ValueError(f"fleet.yaml 里 {h['name']} 必须至少配置 domain 或 ip")
        entry = {"system": f"{arch}-linux", "domain": domain, "status": h["status"]}
        if ip:
            entry["ip"] = str(ip)
        hosts[h["name"]] = entry
    return {
        "_generated": "由 scripts/fleet_yaml.py --write-json 从 fleet.yaml 生成，不要手改",
        "site": site,
        "hosts": dict(sorted(hosts.items())),
    }


def render_json(fleet: dict) -> str:
    return json.dumps(nix_export(fleet), ensure_ascii=False, indent=2) + "\n"


def host(fleet: dict, name: str) -> dict:
    for h in fleet.get("hosts") or []:
        if h.get("name") == name:
            return h
    raise KeyError(f"fleet.yaml 里没有 {name}")


def _ram_gb(h: dict) -> float:
    val = (h.get("shape") or {}).get("ram_gb")
    try:
        return float(val) if val is not None else -1.0
    except (TypeError, ValueError):
        return -1.0


def auto_planner(fleet: dict) -> str:
    """选择内存最大的在跑 system-manager 节点作为 Nix 求值机（优先使用 site.planner）。"""
    site_val = (fleet.get("site") or {}).get("planner") or ""
    if site_val:
        return str(site_val)
    cands = [
        h for h in (fleet.get("hosts") or [])
        if h.get("stack") == "system-manager" and h.get("status") in ("live", "pending") and h.get("ssh")
    ]
    if not cands:
        return ""
    cands.sort(key=lambda h: (-_ram_gb(h), h["name"]))
    # 至少优先挑 >= 0.85 GB 的机器（不误伤标称 1 GB 实测 ~0.95 GB）；若均未填内存（-1）也允许，排除明确微型实例
    big = [h for h in cands if _ram_gb(h) >= SMALL_RAM_GB or _ram_gb(h) < 0]
    return big[0]["name"] if big else ""


def auto_builder(fleet: dict, arch: str) -> str:
    """按架构选择最适合的构建机（优先使用 site.builder_x86 / site.builder_arm）。"""
    key = "builder_x86" if arch == "x86_64" else "builder_arm" if arch == "aarch64" else ""
    site_val = (fleet.get("site") or {}).get(key) or "" if key else ""
    if site_val:
        return str(site_val)
    cands = [
        h for h in (fleet.get("hosts") or [])
        if h.get("stack") == "system-manager"
        and h.get("status") in ("live", "pending")
        and h.get("ssh")
        and (h.get("shape") or {}).get("arch") == arch
    ]
    if not cands:
        return ""
    cands.sort(key=lambda h: (-_ram_gb(h), h["name"]))
    big = [h for h in cands if _ram_gb(h) >= SMALL_RAM_GB or _ram_gb(h) < 0]
    return big[0]["name"] if big else ""


def main(argv: list[str]) -> int:
    import argparse
    ap = argparse.ArgumentParser(
        description="读 fleet.yaml",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""例：
  fleet_yaml.py                        打印整份 JSON
  fleet_yaml.py --probe-targets        name<TAB>ssh<TAB>domain<TAB>stack（在跑的机器）
  fleet_yaml.py --write-json           重新生成 fleet.json（flake.nix 读它）
  fleet_yaml.py --check-json           fleet.json 和 fleet.yaml 不一致就退出码 1
  fleet_yaml.py --names live           status 为 live 的机器名，一行一个（逗号可列多个状态）
  fleet_yaml.py --get node1 domain     取一个节点字段（点号取嵌套字段，如 shape.arch）
  fleet_yaml.py --site base_domain     取 site 顶层字段
  fleet_yaml.py --auto-planner         自动挑内存最大的求值机
  fleet_yaml.py --auto-builder x86_64  按架构自动挑构建机""",
    )
    ap.add_argument("path", nargs="?", default=str(DEFAULT_PATH))
    ap.add_argument("--subset", action="store_true", help="强制用内置解析器（测试用）")
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--probe-targets", action="store_true")
    g.add_argument("--write-json", action="store_true")
    g.add_argument("--check-json", action="store_true")
    g.add_argument("--names", metavar="STATUS")
    g.add_argument("--get", nargs=2, metavar=("HOST", "FIELD"))
    g.add_argument("--site", metavar="FIELD")
    g.add_argument("--auto-planner", action="store_true")
    g.add_argument("--auto-builder", metavar="ARCH")
    a = ap.parse_args(argv)
    fleet = load(a.path, force_subset=a.subset)

    if a.probe_targets:
        for row in probe_targets(fleet):
            print("\t".join(row))
    elif a.write_json:
        JSON_PATH.write_text(render_json(fleet), encoding="utf-8")
        print(f"已写入 {JSON_PATH}", file=sys.stderr)
    elif a.check_json:
        want = render_json(fleet)
        have = JSON_PATH.read_text(encoding="utf-8") if JSON_PATH.exists() else ""
        if have != want:
            print("fleet.json 和 fleet.yaml 不一致：先跑 python3 scripts/fleet_yaml.py --write-json 再提交", file=sys.stderr)
            return 1
    elif a.names:
        wanted = set(a.names.split(","))
        for h_name, h_info in nix_export(fleet)["hosts"].items():
            if h_info["status"] in wanted:
                print(h_name)
    elif a.get:
        try:
            v = host(fleet, a.get[0])
        except KeyError as e:
            print(str(e), file=sys.stderr)
            return 1
        for k in a.get[1].split("."):
            v = (v or {}).get(k) if isinstance(v, dict) else None
        if v is None:
            print(f"fleet.yaml 里 {a.get[0]} 没有 {a.get[1]}", file=sys.stderr)
            return 1
        print(v if not isinstance(v, (dict, list)) else json.dumps(v, ensure_ascii=False))
    elif a.site:
        v = fleet.get("site") or {}
        for k in a.site.split("."):
            v = (v or {}).get(k) if isinstance(v, dict) else None
        if v is None:
            return 1
        print(v if not isinstance(v, (dict, list)) else json.dumps(v, ensure_ascii=False))
    elif a.auto_planner:
        val = auto_planner(fleet)
        if val:
            print(val)
    elif a.auto_builder:
        val = auto_builder(fleet, a.auto_builder)
        if val:
            print(val)
    else:
        json.dump(fleet, sys.stdout, ensure_ascii=False, indent=2)
        print()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
