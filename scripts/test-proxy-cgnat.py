#!/usr/bin/env python3
"""Offline route regression test; requires local sing-box, never dials target IPs.

Extracts the literal route subset from modules/proxy-lib.nix and verifies CGNAT,
metadata, loopback, private IP, DNS-resolved private IP, and IPv4-mapped IPv6 blocking.
"""
import argparse
import ipaddress
import json
import re
import socket
import socketserver
import subprocess
import tempfile
import threading
import time
from pathlib import Path


def read_route(path):
    source = path.read_text(encoding="utf-8").split("mkSettings =", 1)[1]
    match = re.search(r'route = \{\s*rules = \[(.*?)\];\s*final = "(.*?)";', source, re.S)
    if not match:
        raise ValueError("literal route block not found")
    body = re.sub(r"#[^\n]*", "", match[1])
    rules = []
    for rule in re.findall(r"\{([^{}]*)\}", body):
        fields = {}
        for assignment in rule.split(";"):
            if not assignment.strip():
                continue
            key, value = map(str.strip, assignment.split("=", 1))
            if value.startswith("["):
                values = re.findall(r'"[^"\n]*"', value)
                if re.sub(r'"[^"\n]*"|\s|\[|\]', "", value):
                    raise ValueError("unsupported list expression")
                fields[key] = [json.loads(v) for v in values]
            else:
                fields[key] = json.loads(value)
        rules.append(fields)
    if re.sub(r"\{[^{}]*\}|\s", "", body):
        raise ValueError("unsupported rule expression")
    return {"rules": rules, "final": match[2]}


class Sink(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(2)
        self.request.recv(4096)
        self.request.sendall(b"LOCAL-SINK")


HOSTS = {
    "loop.baxian.test": ["127.0.0.1"],
    "meta.baxian.test": ["169.254.169.254"],
    "cgnat.baxian.test": ["100.100.100.200"],
    "ula.baxian.test": ["fd00::1"],
    "map4.baxian.test": ["::ffff:100.100.100.200"],
    "map4loop.baxian.test": ["::ffff:127.0.0.1"],
    "map4zero.baxian.test": ["::ffff:0.0.0.0"],
    "zero.baxian.test": ["0.0.0.0"],
    "map4pub.baxian.test": ["::ffff:1.1.1.1"],
    "mixedcg.baxian.test": ["1.1.1.1", "100.100.100.200"],
    "mixed.baxian.test": ["1.1.1.1", "10.0.0.1"],
    "pub.baxian.test": ["1.1.1.1"],
}


def exercise(route, address, sink_port):
    with socket.socket() as port_socket:
        port_socket.bind(("127.0.0.1", 0))
        port = port_socket.getsockname()[1]
    config = {
        "log": {"level": "debug"},
        "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": port}],
        "outbounds": [{"type": "direct", "tag": "direct"}],
        "route": {
            "rules": route["rules"] + [{
                "action": "route", "outbound": "direct",
                "override_address": "127.0.0.1", "override_port": sink_port,
            }],
            "final": route["final"],
        },
        "dns": {"servers": [{"type": "hosts", "tag": "fixed", "predefined": HOSTS}]},
    }
    with tempfile.TemporaryDirectory(prefix="baxian-cgnat-") as directory:
        path = Path(directory) / "config.json"
        path.write_text(json.dumps(config))
        subprocess.run(["sing-box", "check", "-c", str(path)], check=True, capture_output=True)
        with tempfile.TemporaryFile(mode="w+b") as log:
            proc = subprocess.Popen(["sing-box", "run", "-c", str(path)], stdout=log, stderr=log)
            reached = False
            try:
                deadline = time.monotonic() + 5
                while True:
                    try:
                        client = socket.create_connection(("127.0.0.1", port), timeout=0.3)
                        break
                    except OSError:
                        if proc.poll() is not None or time.monotonic() > deadline:
                            raise RuntimeError("sing-box did not start")
                        time.sleep(0.02)
                with client:
                    client.settimeout(2)
                    client.sendall(b"\x05\x01\x00")
                    assert client.recv(2) == b"\x05\x00"
                    if address in HOSTS:
                        name = address.encode()
                        target = b"\x03" + bytes([len(name)]) + name
                    else:
                        ip = ipaddress.ip_address(address)
                        target = (b"\x01" if ip.version == 4 else b"\x04") + ip.packed
                    client.sendall(b"\x05\x01\x00" + target + b"\x00\x50")
                    try:
                        reply = client.recv(64)
                        if len(reply) >= 2 and reply[1] == 0:
                            client.sendall(b"GET / HTTP/1.0\r\n\r\n")
                            reached = client.recv(64) == b"LOCAL-SINK"
                    except (ConnectionResetError, BrokenPipeError):
                        pass
            finally:
                proc.terminate()
                proc.wait(timeout=5)
            log.seek(0)
            output = log.read().decode()
            if not reached:
                assert "reject" in output, f"{address}: failed without route rejection"
            return reached


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[1] / "modules/proxy-lib.nix")
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    route = read_route(args.source)
    print(subprocess.run(["sing-box", "version"], capture_output=True, text=True).stdout.splitlines()[0])
    expected_route = {
        "rules": [
            {"action": "sniff"}, {"protocol": "dns", "action": "hijack-dns"},
            {"action": "resolve"},
            {"ip_is_private": True, "action": "reject"},
            {"ip_cidr": ["100.64.0.0/10", "0.0.0.0/8", "::ffff:0:0/96"], "action": "reject"},
        ],
        "final": "direct",
    }
    if args.check_only:
        config = {"route": route, "outbounds": [{"type": "direct", "tag": "direct"}]}
        subprocess.run(["sing-box", "check", "-c", "/dev/stdin"],
                       input=json.dumps(config), text=True, check=True)
        assert route == expected_route, "route order or independent rejection changed"
        print("route structure PASS; sing-box check exited 0")
        return
    cases = [
        ("100.64.0.0", False), ("100.127.255.255", False),
        ("100.100.100.200", False), ("100.100.2.136", False),
        ("::ffff:100.100.100.200", False),
        ("100.63.255.255", True), ("100.128.0.0", True), ("1.1.1.1", True),
        ("169.254.169.254", False), ("127.0.0.1", False),
        ("::ffff:127.0.0.1", False), ("fd00::1", False),
        ("loop.baxian.test", False), ("meta.baxian.test", False), ("cgnat.baxian.test", False),
        ("ula.baxian.test", False), ("mixed.baxian.test", False), ("pub.baxian.test", True),
        ("map4.baxian.test", False), ("map4loop.baxian.test", False),
        ("map4zero.baxian.test", False), ("zero.baxian.test", False),
        ("map4pub.baxian.test", False), ("mixedcg.baxian.test", False),
    ]
    failures = []
    with socketserver.ThreadingTCPServer(("127.0.0.1", 0), Sink) as sink:
        threading.Thread(target=sink.serve_forever, daemon=True).start()
        try:
            for address, expected in cases:
                actual = exercise(route, address, sink.server_address[1])
                print(f'{address}: {"local sink" if actual else "rejected"} '
                      f'{"PASS" if actual == expected else "FAIL"}')
                if actual != expected:
                    failures.append(address)
        finally:
            sink.shutdown()
    assert not failures, f"wrong route decisions: {failures}"
    assert route == expected_route, "route order or independent rejection changed"
    print(f"{len(cases)} cases and route structure PASS; {len(cases)} sing-box check calls exited 0")


if __name__ == "__main__":
    main()
