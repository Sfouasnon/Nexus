#!/usr/bin/env python3
"""End-to-end check of the v2 surface over Nexus's real Videohub client, no hardware.

Runs the Videohub CNTRL mock router (TestSupport/mock_videohub_server.py) on 127.0.0.1:10990,
launches build/Nexus.app NOT in demo mode with one Videohub tab pointed at it and no ATEM or
HyperDeck tabs, starts the surface with example-3cam, and drives it over protocol v2.

Every setting goes in as `-key value` launch arguments (NSUserDefaults' argument domain), so
Stephen's saved tabs and addresses are neither used nor changed. Nothing leaves loopback.

    python3 Tools/surface-mock-smoke.py
"""
import importlib.util
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(ROOT, "build/Nexus.app/Contents/MacOS/Nexus")
MOCK = os.path.expanduser("~/Desktop/Apps/Blackmagic Videohub CNTRL/TestSupport/mock_videohub_server.py")
SURFACE_PORT = 9995
VH_PORT = 9990 + 1000      # 9990 itself is often held by Blackmagic's Videohub server
LOG = os.path.expanduser("~/Library/Application Support/Nexus/route-log.jsonl")

failures = 0


def check(ok, what):
    global failures
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        failures += 1


def load_mock():
    spec = importlib.util.spec_from_file_location("mock_videohub_server", MOCK)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)

    class Router(mod.MockVideohubServer):
        """The stock mock, plus hooks: change a route by hand, and stop echoing an output."""

        def __init__(self):
            super().__init__("127.0.0.1", VH_PORT, 40, False)
            self.conn = None
            self.deaf = set()          # protocol output indices whose route change is never reported
            self.commands = []

        def push_external_update(self, connection):
            self.conn = connection
            super().push_external_update(connection)

        def handle_block(self, connection, block):
            lines = block.splitlines()
            if lines and lines[0] == "VIDEO OUTPUT ROUTING:" and len(lines) >= 2:
                out, src = (int(v) for v in lines[1].split())
                self.commands.append((out, src))
                if out in self.deaf:
                    self.send_text(connection, "ACK\n\n")      # parsed, never applied
                    return
            super().handle_block(connection, block)

        def by_hand(self, out, src):
            self.state.routes[out] = src
            self.send_text(self.conn, f"VIDEO OUTPUT ROUTING:\n{out} {src}\n\n")

    return Router()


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
        self.sock.settimeout(0.1)
        self.buf = b""
        self.snapshot = None
        self.hello = None
        self.acks = {}
        self.seq = 0

    def pump(self, seconds):
        end = time.time() + seconds
        while time.time() < end:
            try:
                data = self.sock.recv(65536)
                if not data:
                    raise SystemExit("Nexus closed the connection")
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
        msg = dict(msg, id=str(self.seq), surface="mock-smoke")
        self.sock.sendall((json.dumps(msg) + "\n").encode())
        end = time.time() + wait
        while time.time() < end and msg["id"] not in self.acks:
            self.pump(0.05)
        return self.acks.get(msg["id"], {})

    def dest(self, d):
        return next(x for x in self.snapshot["destinations"] if x["id"] == d)

    def wait(self, d, pred, seconds=4.0):
        end = time.time() + seconds
        while time.time() < end:
            self.pump(0.05)
            if self.snapshot and pred(self.dest(d)):
                break
        return self.dest(d)


def hop_ms(route_id):
    if not os.path.exists(LOG):
        return None
    for line in reversed(open(LOG).read().splitlines()[-200:]):
        e = json.loads(line)
        if e.get("routeID") == route_id:
            return [h["ms"] for h in e.get("hops", [])], e.get("ok")
    return None


def main():
    if not os.path.exists(APP):
        sys.exit(f"no app at {APP}; run Tools/build.sh first")
    probe = socket.socket()
    probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)   # TIME_WAIT from earlier runs is fine
    try:
        probe.bind(("127.0.0.1", VH_PORT))
    except OSError:
        sys.exit(f"127.0.0.1:{VH_PORT} is in use")
    finally:
        probe.close()

    router = load_mock()
    threading.Thread(target=router.serve, daemon=True).start()
    time.sleep(0.5)

    args = [APP, "--surface-v2", "example-3cam",
            "-nexus.atems", "()", "-nexus.hyperdecks", "()", "-nexus.routers", "(mocksmoke)",
            "-videohub.host", "127.0.0.1", "-videohub.port", str(VH_PORT), "-videohub.reconnectAutomatically", "YES",
            "-nexus.surface.port", str(SURFACE_PORT)]
    proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        c = Client(SURFACE_PORT)
        c.pump(1.0)
        check(c.hello is not None and c.hello.get("protocolVersion") == 2, "hello protocolVersion 2")
        check(router.conn is not None, "Nexus's Videohub client connected to the mock router")
        top = c.wait("cart.vh.out1", lambda d: d["state"] == "ok", 8)
        check(top["state"] == "ok", f"Top Left online once the router finished its sync: {top['state']} {top['reason']}")

        # 1. A route goes out over the Videohub protocol and is confirmed from the router's report.
        a = c.send({"type": "route", "source": "camB", "looks": [], "destination": "cart.vh.out1"})
        check(a.get("ok") is True, f"route B Cam -> Top Left acked: {a}")
        d = c.wait("cart.vh.out1", lambda d: d["state"] in ("ok", "broken") and d["routeID"] == a.get("routeID"), 4)
        check(d["state"] == "ok" and d["source"] == "camB", f"Top Left confirmed: {d['state']} {d['reason']}")
        check((0, 4) in router.commands, f"router received out 1 <- in 5 (0-based 0 4): {router.commands[-3:]}")
        time.sleep(0.3)
        ms = hop_ms(a.get("routeID"))
        check(ms is not None and ms[1] is True, f"route log entry, hop ms {ms}")

        # 2. Same key again: re-sent, and the mock echoes an unchanged route, so it stays ok.
        n = len(router.commands)
        b = c.send({"type": "route", "source": "camB", "destination": "cart.vh.out1"})
        d = c.wait("cart.vh.out1", lambda d: d["routeID"] == b.get("routeID") and d["state"] != "pending", 4)
        check(len(router.commands) > n and d["state"] == "ok", f"second press re-sent and confirmed: {d['state']}")

        # 3. Someone changes it on the router: drifted.
        router.by_hand(0, 9)
        d = c.wait("cart.vh.out1", lambda d: d["state"] == "drifted", 2)
        check(d["state"] == "drifted", f"change on the router shows drifted: {d['reason']}")

        # 4. A locked output is refused by the store's lock check.
        lk = c.send({"type": "route", "source": "camA", "destination": "cart.vh.out6"})
        d = c.wait("cart.vh.out6", lambda d: d["state"] == "broken", 3)
        check(d["state"] == "broken" and "locked" in (d["reason"] or ""), f"locked output: {d['state']} {d['reason']}")
        check((5, 0) not in router.commands, "nothing sent to the locked output")

        # 5. Router ACKs but never reports the route: times out at 500 ms, shows broken.
        router.deaf.add(1)
        t = c.send({"type": "route", "source": "camC", "destination": "cart.vh.out2"})
        d = c.wait("cart.vh.out2", lambda d: d["state"] == "broken", 8)
        check(d["state"] == "broken" and "500 ms" in (d["reason"] or ""), f"ACK without readback times out: {d['reason']}")
        router.deaf.clear()
        time.sleep(6.5)            # RouterStore keeps its own 6 s pending-route timer
        r = c.send({"type": "route", "source": "camC", "destination": "cart.vh.out2"})
        d = c.wait("cart.vh.out2", lambda d: d["routeID"] == r.get("routeID") and d["state"] in ("ok", "broken"), 4)
        check(d["state"] == "ok", f"recovers once the router reports again: {d['state']} {d['reason']}")

        # 6. Router goes away: offline, and routes are refused.
        router.stop()
        try:
            router.conn.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        d = c.wait("cart.vh.out1", lambda d: d["state"] == "offline", 6)
        check(d["state"] == "offline", f"router gone shows offline: {d['reason']}")
        o = c.send({"type": "route", "source": "camA", "destination": "cart.vh.out1"})
        check(o.get("refusal", {}).get("code") == "offline", f"route refused offline: {o.get('refusal')}")
    finally:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()
        router.stop()
    print(f"{'PASS' if failures == 0 else 'FAIL'}: {failures} failure(s)")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
