#!/usr/bin/env python3
"""Smoke test for the v2 surface inside the real Nexus app, in --demo only.

Launches build/Nexus.app with --demo --surface-v2 example-3cam, talks protocol v2 to it on
127.0.0.1, checks hello/snapshot/route/readback/refusals, then quits the app. Demo mode
means the Videohub tab is the built-in 16x16 simulator (550 ms per route, output 10 locked)
and nothing on the network is touched. Queue it through Quad after Tools/build.sh.

    python3 Tools/surface-smoke.py [--port 9994]
"""
import argparse
import json
import os
import socket
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "build/Nexus.app/Contents/MacOS/Nexus")

failures = 0


def check(ok, what):
    global failures
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        failures += 1


class Client:
    def __init__(self, port):
        deadline = time.time() + 20
        while True:
            try:
                self.sock = socket.create_connection(("127.0.0.1", port), timeout=2)
                break
            except OSError:
                if time.time() > deadline:
                    raise
                time.sleep(0.25)
        self.sock.settimeout(0.2)
        self.buf = b""
        self.snapshot = None
        self.acks = {}
        self.hello = None
        self.seq = 0

    def pump(self, seconds):
        end = time.time() + seconds
        while time.time() < end:
            try:
                data = self.sock.recv(65536)
                if not data:
                    raise SystemExit("server closed the connection")
                self.buf += data
            except socket.timeout:
                pass
            while b"\n" in self.buf:
                line, self.buf = self.buf.split(b"\n", 1)
                msg = json.loads(line)
                if msg["type"] == "hello":
                    self.hello = msg
                elif msg["type"] == "snapshot":
                    self.snapshot = msg["snapshot"]
                elif msg["type"] == "ack":
                    self.acks[msg["id"]] = msg

    def send(self, msg, wait=3.0):
        self.seq += 1
        msg = dict(msg, id=str(self.seq))
        self.sock.sendall((json.dumps(msg) + "\n").encode())
        end = time.time() + wait
        while time.time() < end and msg["id"] not in self.acks:
            self.pump(0.1)
        return self.acks.get(msg["id"], {})

    def dest(self, d):
        return next(x for x in self.snapshot["destinations"] if x["id"] == d)

    def wait_state(self, d, states, seconds=4.0):
        end = time.time() + seconds
        while time.time() < end:
            self.pump(0.1)
            if self.snapshot and self.dest(d)["state"] in states:
                return self.dest(d)
        return self.dest(d)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=9994)
    args = ap.parse_args()
    if not os.path.exists(APP):
        sys.exit(f"no app at {APP}; run Tools/build.sh first")
    # -key value pairs land in NSUserDefaults' argument domain: this run only, nothing persisted.
    proc = subprocess.Popen([APP, "--demo", "--surface-v2", "example-3cam",
                             "-nexus.surface.port", str(args.port),
                             "-nexus.surface.hopTimeoutMs", "1500"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        c = Client(args.port)
        end = time.time() + 15              # the app may still be finishing launch
        while time.time() < end and c.snapshot is None:
            c.pump(0.2)
        check(c.hello is not None and c.hello.get("protocolVersion") == 2, "hello protocolVersion 2")
        check(c.snapshot is not None and c.snapshot["project"]["id"] == "example-3cam", "snapshot for example-3cam")
        if c.snapshot is None:
            return
        check([v["label"] for v in c.snapshot["views"]] == ["TV Logic 1", "Top Left"], "views in project order")
        check(c.dest("cart.vh.out1")["state"] == "ok", "Top Left starts ok (demo Videohub online)")

        a = c.send({"type": "route", "source": "camB", "looks": [], "destination": "cart.vh.out1"})
        check(a.get("ok") is True and a.get("routeID", "").startswith("r-"), f"route B Cam -> Top Left acked {a}")
        d = c.wait_state("cart.vh.out1", {"pending"}, 0.5)
        d = c.wait_state("cart.vh.out1", {"ok", "broken"}, 4)
        check(d["state"] == "ok" and d["source"] == "camB", f"Top Left confirmed from readback: {d}")

        a = c.send({"type": "route", "source": "camC", "destination": "cart.vh.out2"})
        d = c.wait_state("cart.vh.out2", {"ok", "broken"}, 4)
        check(d["state"] == "ok" and d["source"] == "camC", "Top Right confirmed")

        again = c.send({"type": "route", "source": "camC", "destination": "cart.vh.out2"})
        d = c.wait_state("cart.vh.out2", {"ok", "broken"}, 4)
        check(again.get("ok") is True and d["state"] == "ok", "second press re-sends and stays ok")

        a = c.send({"type": "route", "source": "camA", "destination": "cart.vh.out10"})
        d = c.wait_state("cart.vh.out10", {"broken"}, 4)
        check(d["state"] == "broken" and "locked" in (d["reason"] or ""), f"locked output reported: {d['reason']}")

        a = c.send({"type": "route", "source": "camA", "looks": ["lut:cart"], "destination": "cart.vh.out3"})
        d = c.wait_state("cart.vh.out3", {"broken"}, 4)
        check(d["state"] == "broken", f"port beyond the 16x16 demo router refused: {d['reason']}")

        u = c.send({"type": "route", "source": "nope", "destination": "cart.vh.out4"})
        check(u.get("refusal", {}).get("code") == "unknown", "unknown source refused")
        check(c.send({"type": "ping"}).get("ok") is True, "ping")
        bad = c.send({"type": "route", "source": 5})
        check(bad.get("refusal", {}).get("code") == "invalid", "malformed route is invalid")

        log = os.path.expanduser("~/Library/Application Support/Nexus/route-log.jsonl")
        tail = open(log).read().splitlines()[-12:] if os.path.exists(log) else []
        check(any('"camB"' in l and '"ok":true' in l for l in tail), "route-log.jsonl has the confirmed route")
    finally:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()
    print(f"{'PASS' if failures == 0 else 'FAIL'}: {failures} failure(s)")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
