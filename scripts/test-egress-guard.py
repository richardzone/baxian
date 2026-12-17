#!/usr/bin/env python3
"""回归：scripts/egress-guard.sh 生成的 nftables 出站防 SSRF 规则（离线，不碰本机防火墙）。"""
import os
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
GUARD = Path(os.environ.get("EGRESS_GUARD", REPO / "scripts/egress-guard.sh"))
BASH = "/bin/bash" if Path("/bin/bash").exists() else "bash"


def run(uid="61234", mainpid="4242", systemctl_pid="4242", nft_fail=False,
        late_uid=None, exe="sing-box", wait="2"):
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        (t / "bin").mkdir()
        (t / "proc/4242").mkdir(parents=True)
        status = t / "proc/4242/status"
        status.write_text(f"Name:\tsing-box\nUid:\t{uid}\t{uid}\t{uid}\t{uid}\n")
        (t / "store/bin").mkdir(parents=True)
        (t / "store/bin" / exe).write_text("")
        (t / "proc/4242/exe").symlink_to(t / "store/bin" / exe)
        if late_uid:
            def later():
                time.sleep(0.5)
                status.write_text(f"Name:\tsing-box\nUid:\t{late_uid}\t{late_uid}\t{late_uid}\t{late_uid}\n")
            threading.Thread(target=later, daemon=True).start()
        (t / "bin/nft").write_text(f'#!/bin/bash\n[ "$1" = -f ] && cp "$2" {t}/rules\nexit {1 if nft_fail else 0}\n')
        (t / "bin/systemctl").write_text(f'#!/bin/bash\necho "{systemctl_pid}"\n')
        for f in ("nft", "systemctl"):
            (t / "bin" / f).chmod(0o755)
        env = {k: v for k, v in os.environ.items() if k != "MAINPID"}
        env.update(PATH=f"{t}/bin:" + os.environ["PATH"], BAXIAN_PROC=str(t / "proc"), BAXIAN_WAIT=wait)
        if mainpid is not None:
            env["MAINPID"] = mainpid
        r = subprocess.run([BASH, str(GUARD)], env=env, capture_output=True, text=True, timeout=30)
        rules = (t / "rules").read_text() if (t / "rules").exists() else None
        return r.returncode, r.stdout + r.stderr, rules


class EgressGuard(unittest.TestCase):
    def test_dns_port_allowed_without_reading_resolv_conf(self):
        rc, out, rules = run()
        self.assertEqual(rc, 0, out)
        guard = rules[rules.index("chain guard"):rules.index("chain input")]
        self.assertIn("meta l4proto { tcp, udp } th dport 53 accept", guard)
        self.assertLess(guard.index("th dport 53 accept"), guard.index("10.0.0.0/8"))
        code = "\n".join(l for l in GUARD.read_text().splitlines() if not l.lstrip().startswith("#"))
        self.assertNotIn("resolv", code)

    def test_rules_for_sing_box_uid(self):
        rc, out, rules = run()
        self.assertEqual(rc, 0, out)
        self.assertIn("meta skuid 61234 jump guard", rules)
        self.assertNotIn("skuid !=", rules)
        output = rules[rules.index("chain output"):rules.index("chain guard")]
        self.assertNotIn("reject", output)
        self.assertNotIn("accept", output.replace("policy accept", ""))
        guard = rules[rules.index("chain guard"):]
        order = [guard.index(x) for x in ("ct state established,related accept", "th dport 53 accept",
                                          "10.0.0.0/8", "fc00::/7")]
        self.assertEqual(order, sorted(order))
        for net in ("0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
                    "172.16.0.0/12", "192.168.0.0/16", "::ffff:0:0/96", "fe80::/10", "::/127"):
            self.assertIn(net, rules)
        self.assertTrue(rules.startswith("table inet baxian-egress\ndelete table inet baxian-egress\n"))

    def test_udp_to_private_is_silently_dropped(self):
        rc, out, rules = run()
        self.assertEqual(rc, 0, out)
        nat = rules[rules.index("chain nat_guard"):rules.index("chain output")]
        self.assertLess(nat.index("udp dport 53 return"), nat.index("dnat ip to 127.0.0.1:9"))
        guard = rules[rules.index("chain guard"):rules.index("chain input")]
        self.assertLess(guard.index("ip daddr 127.0.0.1 udp dport 9 ct status dnat counter accept"),
                        guard.index("10.0.0.0/8"))
        inp = rules[rules.index("chain input"):]
        self.assertIn("ip daddr 127.0.0.1 udp dport 9 ct status dnat counter drop", inp)
        self.assertIn("type nat hook output priority -100", rules)

    def test_root_uid_refused(self):
        rc, _, rules = run(uid="0", wait="1")
        self.assertNotEqual(rc, 0)
        self.assertIsNone(rules)

    def test_waits_for_dynamic_user(self):
        rc, out, rules = run(uid="0", late_uid="61234")
        self.assertEqual(rc, 0, out)
        self.assertIn("meta skuid 61234 jump guard", rules)

    def test_not_yet_exec_sing_box(self):
        rc, _, rules = run(exe="systemd-executor", wait="1")
        self.assertNotEqual(rc, 0)
        self.assertIsNone(rules)

    def test_no_mainpid_asks_systemctl(self):
        rc, out, rules = run(mainpid=None)
        self.assertEqual(rc, 0, out)
        self.assertIn("meta skuid 61234 jump guard", rules)

    def test_no_pid_at_all_fails(self):
        rc, _, rules = run(mainpid=None, systemctl_pid="0")
        self.assertNotEqual(rc, 0)
        self.assertIsNone(rules)

    def test_nft_failure_is_reported(self):
        rc, _, _ = run(nft_fail=True)
        self.assertNotEqual(rc, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
