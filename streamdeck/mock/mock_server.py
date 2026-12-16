#!/usr/bin/env python3
"""Mock Nexus surface server, protocol v2 (docs/topology/control-protocol-v2.md).

Serves a project from Topology/json to the Stream Deck plugin with no hardware.
Routing decisions come from Topology/topo.py itself, the reference resolver, so the
deck sees the same plans, shares, steals and refusals the Swift engine will produce.
Execution is simulated: a route goes `pending` for HOP_MS per command, then `ok`.

    python3 mock/mock_server.py                          # hercules-rebuild on :9993
    python3 mock/mock_server.py --project example-3cam
    python3 mock/mock_server.py --topology ~/Desktop/Apps/Nexus/Topology --port 9993

Type `help` at the prompt for the mock controls (switch project, record, drift, offline).
Stdlib only. PyYAML is not needed: the project is read from the JSON mirror.
"""
from __future__ import annotations

import argparse
import asyncio
import hashlib
import importlib.util
import json
import sys
import time
import types
from pathlib import Path

PROTOCOL_VERSION = 2
DEFAULT_PORT = 9993
HERE = Path(__file__).resolve().parent
DEFAULT_TOPOLOGY = HERE.parent.parent / "Topology"


# ---------------------------------------------------------------- topo.py bridge

def load_topo(topology_dir: Path):
    """Import Topology/topo.py and point its loader at the JSON mirror."""
    if "yaml" not in sys.modules:
        try:
            import yaml  # noqa: F401
        except ImportError:  # topo.py imports yaml at top level; we never call it
            sys.modules["yaml"] = types.ModuleType("yaml")
    path = topology_dir / "topo.py"
    spec = importlib.util.spec_from_file_location("nexus_topo", path)
    if spec is None or spec.loader is None:
        raise SystemExit(f"can't load {path}")
    topo = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = topo       # dataclasses look the module up while decorating
    spec.loader.exec_module(topo)

    json_root = topology_dir / "json"
    topo.read_log = {}      # rel path -> bytes, for the show file's revision

    def load_json_mirror(p):
        rel = Path(p).resolve().relative_to(Path(topo.ROOT).resolve()).with_suffix(".json")
        data = (json_root / rel).read_bytes()
        topo.read_log[rel.as_posix()] = data
        return json.loads(data) or {}

    topo.load_yaml = load_json_mirror
    return topo


def file_revision(files: dict[str, bytes]) -> str:
    """Same rule as Swift's TopologyReadLog.revision: sha256 over path + bytes, in path order."""
    h = hashlib.sha256()
    for rel in sorted(files):
        h.update((rel + "\n").encode())
        h.update(files[rel])
        h.update(b"\n")
    return "sha256:" + h.hexdigest()[:16]


def iso_now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def device_of(resource: str) -> str:
    """'cart.vh.out9' -> 'cart.vh', 'atem1.aux3' -> 'atem1'."""
    return resource.rsplit(".", 1)[0]


# ---------------------------------------------------------------------- plant

class Plant:
    """One loaded project plus simulated live state."""

    def __init__(self, topo_mod, topology_dir: Path, project: str, hop_ms: int):
        self.t = topo_mod
        self.dir = topology_dir
        self.hop_ms = hop_ms
        self.favorites: dict[str, dict[int, dict]] = {}   # project -> slot -> favourite
        self.revision = 0
        self.route_seq = 0
        self.live = False            # "show is live" (Nexus-Space #8); survives project switches
        self.live_since = None
        self.on_change = lambda: None
        self.load(project)

    # -- project

    def available_projects(self) -> list[str]:
        return sorted(p.stem for p in (self.dir / "json" / "projects").glob("*.json"))

    def load(self, project: str):
        path = self.dir / "projects" / f"{project}.yaml"
        if not (self.dir / "json" / "projects" / f"{project}.json").exists():
            raise ValueError(f"no project {project} in {self.dir / 'json' / 'projects'}")
        self.t.read_log.clear()
        self.topo = self.t.load_project(path)
        with open(self.dir / "json" / "projects" / f"{project}.json", "rb") as f:
            data = f.read()
        self.raw = json.loads(data)
        self.t.read_log[f"projects/{project}.json"] = data
        self.file_revision = file_revision(self.t.read_log)
        self.project = project
        self.reset()

    def reset(self):
        self.state = self.t.State()
        self.pending: dict[str, int] = {}       # destination -> generation
        self.drift: dict[str, str] = {}         # destination -> source actually there
        self.offline: set[str] = set()          # device ids
        self.route_ids: dict[str, str] = {}     # destination -> routeID
        self.generation = 0

    # -- snapshot

    def sources(self) -> list[dict]:
        return [{"id": sid, "name": s["name"], "group": s["group"],
                 **({"cameraNumber": s["n"]} if s.get("n") is not None else {})}
                for sid, s in self.topo.sources.items()]

    def camera_source(self, n: int) -> str | None:
        """The source id of array camera number n (Nexus Space #25), or None."""
        return next((sid for sid, s in self.topo.sources.items() if s.get("n") == n), None)

    def views(self) -> list[dict]:
        groups = list(dict.fromkeys(s["group"] for s in self.topo.sources.values()))
        declared = self.topo.views or {}
        if not declared:
            return [{"id": dest, "label": meta["label"], "destination": dest, "groups": groups, "looks": ["cam"]}
                    for dest, meta in self.topo.destinations.items() if meta.get("kind") == "monitor"]
        return [{"id": vid, "label": v.get("label", vid), "destination": v["destination"],
                 "groups": v.get("groups") or groups, "looks": v.get("looks") or ["cam"]}
                for vid, v in declared.items()]

    def salvos(self) -> list[dict]:
        declared = self.raw.get("salvos")
        if declared is None:
            try:
                declared = json.loads((HERE / "salvos.json").read_text()).get(self.project, [])
            except FileNotFoundError:
                declared = []
        return [{"id": s["id"], "name": s["name"],
                 "routes": [{"source": r["source"], "looks": r.get("looks", []), "destination": r["destination"]}
                            for r in s["routes"]]} for s in declared]

    def touches_offline(self, resources) -> str | None:
        for res in resources:
            dev = device_of(res)
            if dev in self.offline:
                return dev
        return None

    def destination_state(self, dest: str, protected: set[str]) -> tuple[str, str | None]:
        route = self.state.routes.get(dest)
        label = self.topo.destinations[dest]["label"]
        if dest in protected:
            why = "recording" if dest in self.state.recording else "always protected"
            return "protected", f"{label} is {why}"
        dev = self.touches_offline(route["resources"] if route else [dest])
        if dev:
            return "offline", f"{self.topo.devices[dev].label if dev in self.topo.devices else dev} is offline"
        if dest in self.pending:
            return "pending", None
        if dest in self.drift:
            return "drifted", f"changed outside Nexus to {self.source_name(self.drift[dest])}"
        if route and route.get("broken"):
            return "broken", "a resource this route used was taken by another route"
        return "ok", None

    def source_name(self, sid: str | None) -> str | None:
        if sid is None:
            return None
        s = self.topo.sources.get(sid)
        return s["name"] if s else sid

    def snapshot(self) -> dict:
        protected = self.t.protected_destinations(self.topo, self.state)
        dests = []
        for dest, meta in self.topo.destinations.items():
            route = self.state.routes.get(dest)
            state, reason = self.destination_state(dest, protected)
            source = self.drift.get(dest) or (route["source"] if route else None)
            looks = [] if dest in self.drift else list(route["transforms"]) if route else []
            dests.append({"id": dest, "label": meta["label"], "kind": meta.get("kind", "other"),
                          "source": source, "sourceName": self.source_name(source), "looks": looks,
                          "state": state, "routeID": self.route_ids.get(dest) if route else None,
                          "reason": reason})
        favs = [{"slot": slot, **fav} for slot, fav in sorted(self.favorites.get(self.project, {}).items())]
        return {"revision": self.revision,
                "project": {"id": self.project, "label": self.raw.get("label", self.project),
                            "fileRevision": self.file_revision},
                "online": True,
                "live": self.live,
                "liveSince": self.live_since,
                "sources": self.sources(),
                "groups": list(dict.fromkeys(s["group"] for s in self.topo.sources.values())),
                "destinations": dests,
                "views": self.views(),
                "favorites": favs,
                "salvos": self.salvos()}

    # -- routing

    def plan(self, source: str, looks: list[str], dest: str, steal: bool, state=None):
        """Return (plan, refusal). Refusal is a protocol refusal dict or None."""
        state = state if state is not None else self.state
        if source not in self.topo.sources:
            return None, {"code": "unknown", "reason": f"unknown source {source}", "stealable": False}
        if dest not in self.topo.destinations:
            return None, {"code": "unknown", "reason": f"unknown destination {dest}", "stealable": False}
        if dest in self.t.protected_destinations(self.topo, state):
            label = self.topo.destinations[dest]["label"]
            return None, {"code": "protected", "reason": f"{label} is protected", "stealable": False}
        tf = tuple(looks)
        plan = self.t.resolve(self.topo, state, source, dest, tf, steal)
        if not plan.ok:
            stealable = None if steal else self.t.resolve(self.topo, state, source, dest, tf, True)
            if stealable is not None and stealable.ok and stealable.steals:
                return None, {"code": "occupied", "reason": plan.reason, "stealable": True,
                              "steals": self.describe_steals(stealable.steals)}
            return None, {"code": "unreachable", "reason": plan.reason, "stealable": False}
        dev = self.touches_offline(plan.resources)
        if dev:
            label = self.topo.devices[dev].label if dev in self.topo.devices else dev
            return None, {"code": "offline", "reason": f"{label} is offline", "stealable": False}
        return plan, None

    def describe_steals(self, steals: dict) -> list[dict]:
        return [{"resource": res, "destinations": ds,
                 "labels": [self.topo.destinations[d]["label"] for d in ds]} for res, ds in steals.items()]

    def execute(self, source: str, looks: list[str], dest: str, plan, done=None) -> str:
        """Reserve now, confirm after a simulated readback delay."""
        self.t.commit(self.topo, self.state, source, dest, plan, tuple(looks))
        self.drift.pop(dest, None)
        self.route_seq += 1
        route_id = f"r-{self.route_seq}"
        self.route_ids[dest] = route_id
        self.generation += 1
        gen = self.generation
        self.pending[dest] = gen
        delay = self.hop_ms * max(1, len(plan.commands)) / 1000

        def confirm():
            if self.pending.get(dest) == gen:
                del self.pending[dest]
                self.changed()
            if done:
                done(route_id, [{"command": c, "confirmed": True, "ms": self.hop_ms} for c in plan.commands])

        asyncio.get_running_loop().call_later(delay, confirm)
        return route_id

    def route(self, source, looks, dest, steal, done=None):
        plan, refusal = self.plan(source, looks, dest, steal)
        if refusal:
            return refusal, None
        route_id = self.execute(source, looks, dest, plan, done)
        self.changed()
        return None, route_id

    def salvo(self, salvo_id, steal):
        salvo = next((s for s in self.salvos() if s["id"] == salvo_id), None)
        if salvo is None:
            return {"code": "unknown", "reason": f"unknown salvo {salvo_id}", "stealable": False}
        # Plan every route against a scratch copy first: all or nothing.
        import copy
        scratch = copy.deepcopy(self.state)
        plans = []
        for r in salvo["routes"]:
            plan, refusal = self.plan(r["source"], r["looks"], r["destination"], steal, scratch)
            if refusal:
                label = self.topo.destinations.get(r["destination"], {}).get("label", r["destination"])
                refusal = {**refusal, "reason": f"{label}: {refusal['reason']}"}
                return refusal
            self.t.commit(self.topo, scratch, r["source"], r["destination"], plan, tuple(r["looks"]))
            plans.append((r, plan))
        # Same sequence on the live state, so the scratch plans are the live plans.
        for r, plan in plans:
            self.execute(r["source"], r["looks"], r["destination"], plan)
        self.changed()
        return None

    def bind_favorite(self, slot: int, route_id: str):
        dest = next((d for d, rid in self.route_ids.items() if rid == route_id and d in self.state.routes), None)
        if dest is None:
            return {"code": "unknown", "reason": f"route {route_id} is no longer current", "stealable": False}
        r = self.state.routes[dest]
        name = self.source_name(r["source"])
        self.favorites.setdefault(self.project, {})[slot] = {
            "label": f"{name} > {self.topo.destinations[dest]['label']}",
            "route": {"source": r["source"], "looks": list(r["transforms"]), "destination": dest}}
        self.changed()
        return None

    def set_live(self, on: bool):
        if on != self.live:
            self.live = on
            self.live_since = iso_now() if on else None
            self.changed()

    def changed(self):
        self.revision += 1
        self.on_change()


# --------------------------------------------------------------------- server

class Server:
    def __init__(self, plant: Plant, verbose: bool):
        self.plant = plant
        self.verbose = verbose
        self.clients: set[asyncio.StreamWriter] = set()
        self.flush_handle = None
        plant.on_change = self.schedule_snapshot

    def log(self, msg):
        if self.verbose:
            print(msg, file=sys.stderr, flush=True)

    def send(self, writer, obj):
        try:
            writer.write((json.dumps(obj, separators=(",", ":")) + "\n").encode())
        except Exception:  # noqa: BLE001 - a dead client is dropped on its own read loop
            pass

    def schedule_snapshot(self):
        # Coalesce bursts (a salvo changes many destinations at once).
        if self.flush_handle is None:
            self.flush_handle = asyncio.get_running_loop().call_later(0.02, self.broadcast)

    def broadcast(self):
        self.flush_handle = None
        snap = {"type": "snapshot", "snapshot": self.plant.snapshot()}
        for w in list(self.clients):
            self.send(w, snap)

    def notice(self, kind, message):
        for w in list(self.clients):
            self.send(w, {"type": "notice", "kind": kind, "message": message})

    async def handle(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        peer = writer.get_extra_info("peername")
        self.clients.add(writer)
        self.log(f"client {peer} connected")
        self.send(writer, {"type": "hello", "protocolVersion": PROTOCOL_VERSION, "app": "Nexus mock",
                           "appVersion": "0.1.0"})
        self.send(writer, {"type": "snapshot", "snapshot": self.plant.snapshot()})
        try:
            while line := await reader.readline():
                if not line.strip():
                    continue
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    self.log(f"discarded unparseable line from {peer}")
                    continue
                if not isinstance(msg, dict):
                    continue
                ack = self.dispatch(msg, writer)
                if ack is not None:
                    self.send(writer, ack)
                await writer.drain()
        except (ConnectionResetError, BrokenPipeError):
            pass
        finally:
            self.clients.discard(writer)
            writer.close()
            self.log(f"client {peer} disconnected")

    def dispatch(self, msg: dict, writer=None):
        kind, cid = msg.get("type"), msg.get("id")
        self.log(f"<- {json.dumps(msg)}")

        def ack(refusal=None, **extra):
            out = {"type": "ack", "id": cid, "ok": refusal is None, **extra}
            if refusal:
                out["refusal"] = refusal
            self.log(f"-> {json.dumps(out)}")
            return out if cid is not None else None

        def invalid(why):
            return ack({"code": "invalid", "reason": why, "stealable": False})

        p = self.plant
        if kind == "ping":
            return ack()
        if kind == "show.live":
            if not isinstance(msg.get("on"), bool):
                return invalid("show.live needs on: true or false")
            p.set_live(msg["on"])
            return ack()
        if kind == "route":
            source, dest, looks = msg.get("source"), msg.get("destination"), msg.get("looks", [])
            cam = msg.get("camera")
            if source is None and isinstance(cam, int) and not isinstance(cam, bool):
                source = p.camera_source(cam)
                if source is None:
                    return ack({"code": "unknown", "reason": f"no camera {cam} in this project", "stealable": False})
            if not isinstance(source, str) or not isinstance(dest, str) or not isinstance(looks, list):
                return invalid("route needs source, destination and looks[]")
            if msg.get("await") not in (None, "confirmed"):
                return invalid('await must be "confirmed" or absent')
            looks = [l for l in looks if l != "cam"]
            done = None
            if msg.get("await") == "confirmed" and writer is not None:
                def done(route_id, hops):
                    out = {"type": "routed", "id": cid, "routeID": route_id, "ok": True, "hops": hops}
                    self.log(f"-> {json.dumps(out)}")
                    self.send(writer, out)
            refusal, route_id = p.route(source, looks, dest, bool(msg.get("steal")), done)
            return ack(refusal, routeID=route_id) if route_id else ack(refusal)
        if kind == "salvo":
            if not isinstance(msg.get("salvoID"), str):
                return invalid("salvo needs salvoID")
            return ack(p.salvo(msg["salvoID"], bool(msg.get("steal"))))
        if kind == "view":
            self.log(f"surface {msg.get('surface')} shows {msg.get('destination')} page {msg.get('page')}")
            return ack()
        if kind == "favorite.bind":
            if not isinstance(msg.get("slot"), int) or not isinstance(msg.get("routeID"), str):
                return invalid("favorite.bind needs slot and routeID")
            return ack(p.bind_favorite(msg["slot"], msg["routeID"]))
        if kind == "favorite.clear":
            if not isinstance(msg.get("slot"), int):
                return invalid("favorite.clear needs slot")
            p.favorites.get(p.project, {}).pop(msg["slot"], None)
            p.changed()
            return ack()
        if kind and kind.startswith("mock."):
            try:
                self.mock(kind[5:], msg)
            except (KeyError, ValueError) as e:
                return invalid(str(e))
            return ack()
        return None   # unknown types are ignored (spec §1)

    def mock(self, cmd: str, msg: dict):
        p = self.plant
        if cmd == "project":
            p.load(msg["project"])
            self.notice("project", f"Loaded {p.project}")
        elif cmd == "record":
            dest = msg["destination"]
            if dest not in p.topo.destinations:
                raise ValueError(f"unknown destination {dest}")
            (p.state.recording.add if msg.get("on", True) else p.state.recording.discard)(dest)
        elif cmd == "drift":
            dest = msg["destination"]
            if dest not in p.topo.destinations:
                raise ValueError(f"unknown destination {dest}")
            p.drift[dest] = msg["source"]
        elif cmd == "offline":
            (p.offline.add if msg.get("on", True) else p.offline.discard)(msg["device"])
        elif cmd == "reset":
            p.reset()
        else:
            raise ValueError(f"unknown mock command {cmd}")
        p.changed()


# ------------------------------------------------------------------- terminal

HELP = """mock controls:
  project <name>              switch project ({projects})
  record <dest> on|off        e.g. record hd1.in1 on
  drift <dest> <source>       e.g. drift cart.vh.out3 camB
  offline <device> on|off     e.g. offline atem1 on
  live on|off                 show is live (CompanionRouting must not rebuild buttons)
  route <source> <dest> [look ...] [steal]
  reset                       clear all routes
  status                      list destinations with a route or a non-ok state
  quit"""


def terminal_command(server: Server, line: str):
    words = line.split()
    if not words:
        return
    p = server.plant
    cmd, args = words[0], words[1:]
    try:
        if cmd == "help":
            print(HELP.format(projects=", ".join(p.available_projects())))
        elif cmd == "project":
            server.mock("project", {"project": args[0]})
        elif cmd == "record":
            server.mock("record", {"destination": args[0], "on": (args[1:] or ["on"])[0] == "on"})
        elif cmd == "drift":
            server.mock("drift", {"destination": args[0], "source": args[1]})
        elif cmd == "offline":
            server.mock("offline", {"device": args[0], "on": (args[1:] or ["on"])[0] == "on"})
        elif cmd == "reset":
            server.mock("reset", {})
        elif cmd == "live":
            p.set_live((args or ["on"])[0] == "on")
            print(f"show is {'LIVE' if p.live else 'not live'}")
        elif cmd == "route":
            steal = "steal" in args[2:]
            looks = [a for a in args[2:] if a != "steal"]
            refusal, rid = p.route(args[0], looks, args[1], steal)
            print(f"routed ({rid})" if rid else f"refused: {refusal}")
        elif cmd == "status":
            for d in p.snapshot()["destinations"]:
                if d["source"] or d["state"] != "ok":
                    print(f"  {d['id']:<16} {d['label']:<22} {d['state']:<9} {d['sourceName'] or '-'}"
                          f"{' + ' + '+'.join(d['looks']) if d['looks'] else ''}")
        elif cmd in ("quit", "exit"):
            raise SystemExit(0)
        else:
            print(f"unknown command {cmd}; type help")
    except (IndexError, KeyError, ValueError) as e:
        print(f"error: {e}")


async def read_terminal(server: Server):
    loop = asyncio.get_running_loop()
    while True:
        line = await loop.run_in_executor(None, sys.stdin.readline)
        if not line:
            return
        terminal_command(server, line)


async def main_async(args):
    topo_mod = load_topo(args.topology)
    plant = Plant(topo_mod, args.topology, args.project, args.hop_ms)
    server = Server(plant, args.verbose)
    srv = await asyncio.start_server(server.handle, "127.0.0.1", args.port)
    print(f"Nexus mock v{PROTOCOL_VERSION} serving {plant.project} on 127.0.0.1:{args.port} "
          f"({len(plant.topo.sources)} sources, {len(plant.views())} views). Type help.", flush=True)
    async with srv:
        if sys.stdin.isatty() and not args.no_terminal:
            term = asyncio.create_task(read_terminal(server))
            serve = asyncio.create_task(srv.serve_forever())
            await asyncio.wait({term, serve}, return_when=asyncio.FIRST_COMPLETED)
        else:
            await srv.serve_forever()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--topology", type=Path, default=DEFAULT_TOPOLOGY, help="Nexus Topology/ folder")
    ap.add_argument("--project", default="hercules-rebuild")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT)
    ap.add_argument("--hop-ms", type=int, default=120, help="simulated readback time per command")
    ap.add_argument("--no-terminal", action="store_true", help="don't read commands from stdin")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()
    args.topology = args.topology.expanduser().resolve()
    try:
        asyncio.run(main_async(args))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
