#!/usr/bin/env python3
"""Nexus topology prototype: load, validate, and resolve routes.

Reference implementation for the Swift engine. No hardware I/O: it plans
device commands against a simulated live state.

    python3 topo.py validate projects/hercules.yaml
    python3 topo.py validate projects/hercules.yaml --cameras 42
    python3 topo.py demo
    python3 topo.py loadtest projects/hercules-rebuild.yaml
    python3 topo.py state projects/hercules-rebuild.yaml
    python3 topo.py drift projects/hercules-rebuild.yaml snapshot.json
    python3 topo.py tojson      # YAML -> json/ for the Swift loader
    python3 topo.py golden      # reference outputs -> golden/ for Swift tests
"""
from __future__ import annotations

import argparse
import heapq
import itertools
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent
PORT_RE = re.compile(r"^(?P<dev>.+)\.(?P<kind>in|out|aux|mv|int)(?P<num>\d+)$")


# --------------------------------------------------------------------------- load

def load_yaml(path: Path) -> dict:
    with open(path) as f:
        return yaml.safe_load(f) or {}


def load_workstation(name: str) -> dict:
    """Load a workstation, merging its `extends` chain (child wins per port)."""
    data = load_yaml(ROOT / "workstations" / f"{name}.yaml")
    base_name = data.get("extends")
    if not base_name:
        return data
    base = load_workstation(base_name)
    merged = dict(base)
    for key in ("devices", "inputs", "destinations", "inserts", "look_modes"):
        merged[key] = {**base.get(key, {}), **data.get(key, {})}
    merged["wires"] = base.get("wires", []) + data.get("wires", [])
    for key in ("uncabled_inputs", "spare_inputs", "spare_outputs"):
        if key in data:
            merged[key] = data[key]
    merged["workstation"] = data["workstation"]
    return merged


def bank_name(n: int, size: int) -> tuple[str, str]:
    return chr(ord("A") + (n - 1) // size), chr(ord("A") + (n - 1) % size)


@dataclass
class Device:
    id: str
    model: str
    spec: dict
    label: str
    host: str | None = None
    look: str | None = None      # e.g. cart / dit -- qualifies a transform tag

    @property
    def tag(self):
        t = self.spec.get("transform")
        return f"{t}:{self.look}" if t and self.look else t


@dataclass
class Wire:
    src: str      # an output-type port
    dst: str      # an input-type port
    evidence: str = "declared"
    replaces: str | None = None


@dataclass
class Topology:
    project: str
    devices: dict[str, Device] = field(default_factory=dict)
    wires: list[Wire] = field(default_factory=list)
    sources: dict[str, dict] = field(default_factory=dict)   # logical source id -> {port, name, group}
    destinations: dict[str, dict] = field(default_factory=dict)
    inputs_meta: dict[str, dict] = field(default_factory=dict)
    inserts: dict[str, dict] = field(default_factory=dict)
    views: dict[str, dict] = field(default_factory=dict)
    issues: list[tuple[str, str]] = field(default_factory=list)
    pinned: dict[str, str] = field(default_factory=dict)       # resource -> the only source allowed on it
    rig: str | None = None
    showtype: str | None = None
    target: "TargetState | None" = None                         # what a reset to this project sets

    def warn(self, msg): self.issues.append(("WARN", msg))
    def error(self, msg): self.issues.append(("ERROR", msg))


def load_project(path: Path, camera_count: int | None = None, captured: Path | None = None) -> Topology:
    lib = load_yaml(ROOT / "library" / "equipment.yaml")["models"]
    proj = load_yaml(path)
    topo = Topology(project=proj["project"])
    # A project may stand on a rig (permanent cabling + house default) and a show type
    # (what a kind of show changes). Rig parts load first, then the project's own.
    rig = load_yaml(ROOT / "rigs" / f"{proj['rig']}.yaml") if proj.get("rig") else {}
    showtype = load_yaml(ROOT / "showtypes" / f"{proj['showtype']}.yaml") if proj.get("showtype") else {}
    topo.rig, topo.showtype = proj.get("rig"), proj.get("showtype")
    workstations = {**(rig.get("workstations") or {}), **(proj.get("workstations") or {})}

    def add_device(dev_id, model, label=None, host=None, look=None):
        if model not in lib:
            topo.error(f"{dev_id}: unknown model {model}")
            spec = {}
        else:
            spec = lib[model]
        topo.devices[dev_id] = Device(dev_id, model, spec, label or dev_id, host, look)

    # Workstations are namespaced by their alias in the project: cart.vh, cart.lutbox_a ...
    for alias, ws_ref in workstations.items():
        ws = load_workstation(ws_ref["use"])
        pre = f"{alias}."
        for dev_id, d in ws.get("devices", {}).items():
            add_device(pre + dev_id, d["model"], d.get("label"),
                       ws_ref.get("host") if dev_id == "vh" else None, d.get("look"))
        for w in ws.get("wires", []):
            topo.wires.append(Wire(pre + w["from"], pre + w["to"], "workstation"))
        for port, meta in ws.get("inputs", {}).items():
            topo.inputs_meta[pre + port] = meta
        for port, meta in ws.get("destinations", {}).items():
            topo.destinations[pre + port] = {**meta, "label": meta["label"]}
        for ins_id, ins in ws.get("inserts", {}).items():
            topo.inserts[pre + ins_id] = {**ins, "send": pre + ins["send"],
                                         "return": pre + ins["return"], "filled_by": None}

    for dev_id, d in {**(rig.get("devices") or {}), **(proj.get("devices") or {})}.items():
        add_device(dev_id, d["model"], d.get("label"), d.get("host"), d.get("look"))

    cams = proj.get("cameras")
    if cams:
        count = camera_count or cams["count"]
        for n in range(1, count + 1):
            dev_id = cams["id"].format(n=n)
            bank, pos = bank_name(n, cams.get("bank_size", 4))
            name = cams["name"].format(bank=bank, pos=pos, n=n)
            add_device(dev_id, cams["model"], name)
            topo.sources[dev_id] = {"port": f"{dev_id}.out1", "name": name,
                                    "group": cams.get("group", "cameras"), "n": n}
            rule = next((r for r in cams.get("wiring", [])
                         if r["range"][0] <= n <= r["range"][1]), None)
            if rule is None:
                topo.error(f"{dev_id} ({name}): no wiring rule covers camera {n}")
                continue
            port = f"{rule['to']}.in{rule['first_input'] + n - rule['range'][0]}"
            topo.wires.append(Wire(f"{dev_id}.out1", port, rule.get("evidence", "declared")))

    for src_id, s in (proj.get("sources") or {}).items():
        add_device(src_id, s.get("model", "generic.witcam"), s.get("name"))
        topo.sources[src_id] = {"port": f"{src_id}.out1", "name": s.get("name", src_id),
                                "group": s.get("group", "sources")}
        if s.get("check"):
            topo.warn(f"{src_id}: {s['check']}")

    for port, c in (proj.get("composites") or {}).items():
        topo.sources[port] = {"port": port, "name": c["name"], "group": c.get("group", "composites")}

    # A switcher's own sources (program, clean feed ...) that its auxes can select.
    # Source id atem1.program, port atem1.int1 (the model's first internal source).
    for dev_id, keys in (proj.get("internal_sources") or {}).items():
        dev = topo.devices.get(dev_id)
        table = list(((dev.spec if dev else {}).get("internal_sources") or {}).items())
        for key in keys:
            n = next((i for i, (k, _) in enumerate(table, 1) if k == key), None)
            if n is None:
                topo.error(f"internal_sources: {dev_id} has no internal source {key}")
                continue
            topo.sources[f"{dev_id}.{key}"] = {"port": f"{dev_id}.int{n}",
                                               "name": f"{dev.label} {table[n - 1][1]['label']}",
                                               "group": "feeds"}

    for w in (rig.get("wires") or []) + (proj.get("wires") or []):
        topo.wires.append(Wire(w["from"], w["to"], w.get("evidence", "declared"), w.get("replaces")))

    for ins_id, dev_id in (proj.get("fill_inserts") or {}).items():
        if ins_id not in topo.inserts:
            topo.error(f"fill_inserts: no insert {ins_id}")
            continue
        ins = topo.inserts[ins_id]
        ins["filled_by"] = dev_id
        topo.wires.append(Wire(ins["send"], f"{dev_id}.in1", "insert"))
        topo.wires.append(Wire(f"{dev_id}.out1", ins["return"], "insert"))

    for port, meta in {**(rig.get("destinations") or {}), **(proj.get("destinations") or {})}.items():
        topo.destinations[port] = meta
    topo.views = proj.get("views") or {}
    topo.pinned = {**(rig.get("pinned") or {}), **(proj.get("pinned") or {})}
    for alias, ws_ref in workstations.items():
        if ws_ref.get("check"):
            topo.warn(f"workstation {alias}: {ws_ref['check']}")
    validate(topo)
    # What Capture Rig Default read from the live rig (a rig-snapshot/1 file), if any.
    # `captured` overrides the rig's own rigs/<rig>.captured.yaml (tests use it).
    if captured is None and proj.get("rig") and (ROOT / "rigs" / f"{proj['rig']}.captured.yaml").exists():
        captured = ROOT / "rigs" / f"{proj['rig']}.captured.yaml"
    captured_block = None
    if captured is not None:
        captured_block = snapshot_state(load_yaml(captured))
        if "standard" not in captured_block and captured_block.get("_standards"):
            topo.warn(f"captured: devices report different standards "
                      f"({', '.join(captured_block['_standards'])}); no captured standard")
    load_state(topo, [("captured", captured_block), ("default", rig.get("default")),
                      ("showtype", showtype.get("state")), ("project", proj.get("state"))])
    return topo


# ------------------------------------------------------------------ port algebra

def port_info(topo: Topology, port: str):
    """Return (device, kind, number) or None if the port can't exist on that model."""
    m = PORT_RE.match(port)
    if not m:
        return None
    dev = topo.devices.get(m["dev"])
    if dev is None:
        return None
    kind, num, s = m["kind"], int(m["num"]), dev.spec
    beh = s.get("behaviour")
    limits = {
        "in": s.get("inputs", 1 if beh in ("transform", "passthru", "sink") else 0),
        "out": s.get("outputs", 1 if beh in ("transform", "passthru", "source") else 0),
        "aux": (s.get("selectors") or {}).get("count", 0),
        "mv": (s.get("composites") or {}).get("count", 0),
        "int": len(s.get("internal_sources") or {}),
    }
    if beh == "passthru" and s.get("fanout"):
        limits["out"] = s["fanout"]
    if not 1 <= num <= limits[kind]:
        return None
    return dev, kind, num


def is_output(kind): return kind in ("out", "aux", "mv")


def validate(topo: Topology):
    fed_by: dict[str, Wire] = {}
    drives: dict[str, list[Wire]] = {}
    for w in topo.wires:
        si, di = port_info(topo, w.src), port_info(topo, w.dst)
        if si is None or not is_output(si[1]):
            topo.error(f"wire {w.src} -> {w.dst}: source port does not exist or is not an output")
            continue
        if di is None or di[1] != "in":
            topo.error(f"wire {w.src} -> {w.dst}: destination port does not exist or is not an input")
            continue
        if w.dst in fed_by:
            topo.error(f"{w.dst} is fed twice: {fed_by[w.dst].src} and {w.src}")
        fed_by[w.dst] = w
        drives.setdefault(w.src, []).append(w)
        meta = topo.inputs_meta.get(w.dst)
        if meta and w.evidence not in ("workstation", "insert"):
            if w.replaces is None:
                topo.warn(f"{w.dst} is labelled '{meta['label']}' by the workstation; "
                          f"{w.src} takes it over without saying so (add replaces:)")
            elif w.replaces != meta["label"]:
                topo.error(f"{w.dst}: replaces '{w.replaces}' but the workstation calls it '{meta['label']}'")
    for src, ws in drives.items():
        dev = port_info(topo, src)[0]
        if len(ws) > 1 and not dev.spec.get("fanout"):
            topo.error(f"{src} drives {len(ws)} inputs ({', '.join(w.dst for w in ws)}) "
                       f"-- one SDI output needs a DA to do that")
    for ins_id, ins in topo.inserts.items():
        if not ins["filled_by"]:
            topo.warn(f"insert {ins_id} ({ins['label']}) is empty -- routes needing it are unavailable")
    unverified = sum(1 for w in topo.wires if w.evidence in ("diagram", "companion", "planned"))
    topo.issues.append(("INFO", f"{len(topo.wires)} wires, {unverified} not cable-verified "
                                f"(diagram/companion/planned)"))
    topo._fed_by = fed_by


# --------------------------------------------------------------------- resolver

@dataclass
class State:
    """Live picture of the plant: what every selectable output carries, and why."""
    carries: dict[str, tuple] = field(default_factory=dict)       # resource -> signature
    routes: dict[str, dict] = field(default_factory=dict)         # destination -> route
    recording: set[str] = field(default_factory=set)              # protected sinks (hd1.in1 ...)
    clock: int = 0                                                # bumped by every commit


@dataclass
class Plan:
    ok: bool
    commands: list[str] = field(default_factory=list)
    resources: list[str] = field(default_factory=list)
    shared: list[str] = field(default_factory=list)
    steals: dict[str, list[str]] = field(default_factory=dict)    # resource -> impacted destinations
    reason: str = ""


def protected_destinations(topo: Topology, state: State) -> set[str]:
    out = set()
    for dest, meta in topo.destinations.items():
        if meta.get("protect") == "always" or (meta.get("protect") == "while_recording"
                                               and dest in state.recording):
            out.add(dest)
    return out


def neighbours(topo: Topology, port: str):
    """Yield (next_port, resource, transform_tag, command) for one hop."""
    info = port_info(topo, port)
    dev, kind, num = info
    if is_output(kind):                                   # follow the cable
        for w in topo.wires:
            if w.src == port:
                yield w.dst, None, None, None
        return
    beh = dev.spec.get("behaviour")
    if kind == "int":                                     # internal source -> any aux
        src = list(dev.spec["internal_sources"].values())[num - 1]
        for a in range(1, (dev.spec.get("selectors") or {}).get("count", 0) + 1):
            aux = f"{dev.id}.aux{a}"
            yield aux, aux, None, f"{dev.label}: Aux {a} <- {src['label']}"
        return
    if beh == "matrix":
        for o in range(1, dev.spec["outputs"] + 1):
            out = f"{dev.id}.out{o}"
            yield out, out, None, f"{dev.label}: out {o} <- in {num}"
    elif dev.spec.get("selectors"):                       # switcher: input -> any aux
        for a in range(1, dev.spec["selectors"]["count"] + 1):
            aux = f"{dev.id}.aux{a}"
            yield aux, aux, None, f"{dev.label}: Aux {a} <- input {num}"
    elif beh in ("transform", "passthru"):
        yield f"{dev.id}.out{num}", f"{dev.id}.out{num}", dev.tag, None


PENALTY = 1000   # a refused hop, in the relaxed search that explains a refusal


def _consumers(state: State, resource: str, dest: str) -> list[str]:
    """Destinations other than `dest` whose live route uses `resource`, in route order."""
    return [d for d, r in state.routes.items() if resource in r["resources"] and d != dest]


def _wants(tag: str, want: str | None) -> bool:
    return bool(want) and (tag == want or tag.split(":")[0] == want)


def _search(topo: Topology, state: State, source: str, dest: str, transforms: tuple,
            allow_steal: bool, relaxed: bool = False):
    """Cheapest path as a list of hops (from_port, resource, command, looks_done, steal, blocker).

    Cost is (hops + steal cost, recency) compared in that order. Among steals that cost
    the same, the resource whose pictures were used least recently loses.
    With relaxed=True every hop the real search refuses is allowed at PENALTY and keeps a
    `blocker`, and an empty insert counts as filled: the cheapest relaxed path names what
    blocks the request. Returns None if there is no path at all."""
    src = topo.sources[source]
    protected = protected_destinations(topo, state)
    empty = {ins["send"]: (ins_id, ins) for ins_id, ins in topo.inserts.items()
             if relaxed and not ins["filled_by"]}
    counter = itertools.count()
    start = (src["port"], 0)                              # (port, transforms satisfied)
    heap = [((0, 0), next(counter), start, [])]
    best = {start: (0, 0)}
    while heap:
        cost, _, (port, done), hops = heapq.heappop(heap)
        if port == dest and done == len(transforms):
            return hops
        want = transforms[done] if done < len(transforms) else None
        steps = [(nxt, res, tag, cmd, None) for nxt, res, tag, cmd in neighbours(topo, port)]
        if port in empty:                                 # relaxed: as if the insert were filled
            ins_id, ins = empty[port]
            if want and want.split(":")[0] == ins["transform"]:
                steps.append((ins["return"], None, want, None, ("empty", ins_id)))
        for nxt, res, tag, cmd, blocker in steps:
            ndone = done
            if tag:
                if _wants(tag, want):
                    ndone += 1
                else:
                    continue                              # never add a look nobody asked for
            step, recency, steal = 1, 0, False
            if res and res in topo.pinned and topo.pinned[res] != source:
                if not relaxed:
                    continue                              # pinned resource: fixed duty, never a hop
                blocker = ("pinned", res)
            elif res and res != dest:
                sig = (source, transforms[:ndone])
                current = state.carries.get(res)
                users = _consumers(state, res, dest)
                if current == sig:
                    step = 0                              # already carrying this exact signal: share it
                elif current is not None and users:
                    if any(c in protected for c in users):
                        if not relaxed:
                            continue                      # feeds a protected destination
                        blocker = ("protected", res)
                    elif not allow_steal:
                        if not relaxed:
                            continue                      # occupied by someone else
                        blocker = ("busy", res)
                    else:
                        step, steal = 50 * len(users), True
                        recency = 1 + max(state.routes[c].get("used", 0) for c in users)
            if blocker:
                step += PENALTY
            key = (nxt, ndone)
            ncost = (cost[0] + step, cost[1] + recency)
            if ncost < best.get(key, (1 << 30, 0)):
                best[key] = ncost
                heapq.heappush(heap, (ncost, next(counter), key,
                                      hops + [(port, res, cmd, ndone, steal, blocker)]))
    return None


def _blocked(topo: Topology, state: State, source: str, dest: str, res: str, sig: tuple) -> bool:
    """Would the strict search refuse `res` for this signal (without a steal)?"""
    if res in topo.pinned and topo.pinned[res] != source:
        return True
    current = state.carries.get(res)
    return current is not None and current != sig and bool(_consumers(state, res, dest))


def _cable_targets(topo: Topology, port: str) -> list[str]:
    return [port_info(topo, w.dst)[0].id for w in topo.wires
            if w.src == port and port_info(topo, w.dst) is not None]


def explain_refusal(topo: Topology, state: State, source: str, dest: str,
                    transforms: tuple, allow_steal: bool) -> str:
    """Name what blocks a request the strict search refused."""
    name, dlabel = topo.sources[source]["name"], topo.destinations[dest]["label"]
    hops = _search(topo, state, source, dest, transforms, allow_steal, relaxed=True)
    if hops is None:
        if transforms:
            return f"nothing between {name} and {dlabel} can add {'+'.join(transforms)}"
        return f"no cabled path from {name} to {dlabel}"

    def labels(res):
        return ", ".join(topo.destinations[d]["label"] for d in _consumers(state, res, dest))

    parts, kinds = [], []
    for port, res, _, done, _, blocker in hops:
        if not blocker:
            continue
        kind, what = blocker
        kinds.append(kind)
        if kind == "empty":
            parts.append(f"{topo.inserts[what]['label']} insert is empty")
        elif kind == "pinned":
            pin = topo.pinned[what]
            parts.append(f"{what} is pinned to {topo.sources.get(pin, {}).get('name', pin)}")
        elif kind == "protected":
            parts.append(f"{what} feeds protected {labels(what)}")
        else:
            # A pool: every sibling the same device could use to reach the same place is busy.
            dev = port_info(topo, port)[0]
            targets = _cable_targets(topo, what)
            sig = (source, transforms[:done])
            pool = [r for _, r, _, _ in neighbours(topo, port)
                    if r and targets and _cable_targets(topo, r) == targets]
            if len(pool) > 1 and all(_blocked(topo, state, source, dest, r, sig) for r in pool):
                kind_word = "auxes" if port_info(topo, what)[1] == "aux" else "outputs"
                target = topo.devices[targets[0]].label
                parts.append(f"all {len(pool)} {dev.label} {kind_word} feeding {target} are busy")
            else:
                parts.append(f"{what} is in use by {labels(what)}")
    reason = "no free path: " + "; ".join(parts)
    if kinds and all(k == "busy" for k in kinds) and not allow_steal:
        reason += " -- a second press steals"
    return reason


def resolve(topo: Topology, state: State, source: str, dest: str,
            transforms: tuple = (), allow_steal: bool = False) -> Plan:
    src = topo.sources.get(source)
    if src is None:
        return Plan(False, reason=f"unknown source {source}")
    if dest not in topo.destinations:
        return Plan(False, reason=f"unknown destination {dest}")
    protected = protected_destinations(topo, state)
    if dest in protected:
        return Plan(False, reason=f"{dest} is protected ({topo.destinations[dest]['label']})")
    hops = _search(topo, state, source, dest, transforms, allow_steal)
    if hops is None:
        return Plan(False, reason=explain_refusal(topo, state, source, dest, transforms, allow_steal))
    plan = Plan(True)
    for _, res, cmd, sig_done, steal, _ in hops:
        if res:
            plan.resources.append(res)
            if cmd:
                plan.commands.append(cmd)
            if steal:
                plan.steals[res] = _consumers(state, res, dest)
            elif state.carries.get(res) == (source, transforms[:sig_done]) and res != dest:
                plan.shared.append(res)
    return plan


def commit(topo: Topology, state: State, source: str, dest: str, plan: Plan, transforms=()):
    """What the engine does AFTER every hop is confirmed by device readback."""
    for res, impacted in plan.steals.items():
        for d in impacted:
            state.routes[d]["broken"] = True
    old = state.routes.get(dest)
    sig_by_res = {}
    done = 0
    # Re-walk to know which transforms each resource carries.
    for res in plan.resources:
        dev = port_info(topo, res)[0]
        if dev.spec.get("behaviour") == "transform" and res.endswith(".out1"):
            done += 1
        sig_by_res[res] = (source, tuple(transforms[:done]))
    for res, sig in sig_by_res.items():
        state.carries[res] = sig
    state.clock += 1
    state.routes[dest] = {"source": source, "transforms": transforms,
                          "resources": plan.resources, "broken": False, "used": state.clock}
    if old:   # release anything only the old route used
        for res in old["resources"]:
            if res not in plan.resources and not any(res in r["resources"]
                                                     for d, r in state.routes.items() if d != dest):
                state.carries.pop(res, None)


# ------------------------------------------------------------------ target state
#
# What a reset to this project sets on the rig: the rig's `default:`, then the show
# type's `state:`, then the project's `state:`, merged key by key. Each value remembers
# the layer it came from. Planning only: nothing here talks to hardware.

STANDARD_RE = re.compile(r"^(720p|1080[pi]|2160p|4320p)(23\.98|24|25|29\.97|30|47\.95|48|50|59\.94|60)$")
MV_LAYOUTS = ("programTop", "programBottom", "programLeft", "programRight")
DECK_SETTINGS = {                      # HyperDeck `configuration:` values (verify on hardware)
    "record_prefix": None,             # any text; {date} becomes YYYYMMDD when the reset runs
    "video_input": ("SDI", "HDMI", "optical"),
    "timecode_input": ("external", "embedded", "preset", "clip"),
}
ATEM_NAME_MAX = 20
PORT_KIND_ORDER = {"in": 0, "out": 1, "aux": 2, "mv": 3, "int": 4}


@dataclass
class TargetState:
    standard: tuple | None = None                                  # (value, layer)
    names: dict[str, tuple] = field(default_factory=dict)          # port -> (text, layer)
    crosspoints: dict[str, tuple] = field(default_factory=dict)    # aux / router out -> (port it selects, layer)
    routes: dict[str, tuple] = field(default_factory=dict)         # destination -> (source, layer)
    multiviews: dict[str, dict] = field(default_factory=dict)      # mv -> {layout: (v, layer), windows: {n: (src, layer)}}
    decks: dict[str, dict] = field(default_factory=dict)           # device -> {setting: (value, layer)}
    plans: dict[str, Plan] = field(default_factory=dict)           # destination -> resolved route


def merge_state(layers) -> TargetState:
    t = TargetState()
    for layer, block in layers:
        block = block or {}
        if block.get("standard") is not None:
            t.standard = (str(block["standard"]), layer)
        for port, text in (block.get("names") or {}).items():
            t.names[port] = (str(text), layer)
        for res, port in (block.get("crosspoints") or {}).items():
            t.crosspoints[res] = (str(port), layer)
        for dest, src in (block.get("routes") or {}).items():
            t.routes[dest] = (str(src), layer)
        for mv, spec in (block.get("multiviews") or {}).items():
            cur = t.multiviews.setdefault(mv, {"layout": None, "windows": {}})
            spec = spec or {}
            if spec.get("layout") is not None:
                cur["layout"] = (spec["layout"], layer)
            wins = spec.get("windows") or {}
            items = enumerate(wins, 1) if isinstance(wins, list) else ((int(k), v) for k, v in wins.items())
            for n, src in items:
                cur["windows"][n] = (str(src), layer)
        for dev, settings in (block.get("decks") or {}).items():
            cur = t.decks.setdefault(dev, {})
            for k, v in (settings or {}).items():
                cur[k] = (str(v), layer)
    return t


def snapshot_state(snap: dict) -> dict:
    """A rig-snapshot/1 document as a state block: every online device's readings merged.

    The standard is kept only when every online device reports the same one."""
    block = {"names": {}, "crosspoints": {}, "multiviews": {}, "decks": {}}
    standards = []
    for dev_id, d in (snap.get("devices") or {}).items():
        if not d.get("online"):
            continue
        if d.get("standard"):
            standards.append(str(d["standard"]))
        block["names"].update(d.get("names") or {})
        block["crosspoints"].update(d.get("crosspoints") or {})
        block["multiviews"].update(d.get("multiviews") or {})
        if d.get("settings"):
            block["decks"][dev_id] = d["settings"]
    if standards and all(x == standards[0] for x in standards):
        block["standard"] = standards[0]
    elif standards:
        block["_standards"] = list(dict.fromkeys(standards))
    return block


def _selectable(topo: Topology, port: str, dev: Device) -> bool:
    """True if `port` is something `dev` itself can select: one of its inputs or internal
    sources, or (on an ATEM) a raw Switcher SDK id written sdk:<n>."""
    if port.startswith("sdk:"):
        return dev.spec.get("driver") == "atem" and port[4:].isdigit()
    info = port_info(topo, port)
    return info is not None and info[0].id == dev.id and info[1] in ("in", "int")


def _entry(topo: Topology, port: str, dev: Device) -> str | None:
    """The port of `dev` through which `port` arrives: itself if it is one of dev's inputs or
    internal sources, else the end of the cable from it into dev."""
    info = port_info(topo, port)
    if info and info[0].id == dev.id and info[1] in ("in", "int"):
        return port
    return next((w.dst for w in topo.wires
                 if w.src == port and w.dst.rsplit(".", 1)[0] == dev.id), None)


def _feeds_switcher(topo: Topology, source: str, dev: Device) -> bool:
    """True if `source` can be picked on `dev`: cabled into one of its inputs, or its own."""
    port = topo.sources[source]["port"]
    if port.startswith(dev.id + ".int"):
        return True
    return any(w.src == port and w.dst.startswith(dev.id + ".in") for w in topo.wires)


def load_state(topo: Topology, layers):
    t = topo.target = merge_state(layers)
    if t.standard and not STANDARD_RE.match(t.standard[0]):
        topo.error(f"state ({t.standard[1]}): standard {t.standard[0]} is not a video standard "
                   f"Nexus knows (e.g. 2160p23.98)")
    for port, (text, layer) in t.names.items():
        info = port_info(topo, port)
        if info is None:
            topo.error(f"state ({layer}): names: no port {port}")
            continue
        dev, kind, _ = info
        driver = dev.spec.get("driver")
        if driver == "atem" and kind == "in":
            topo.error(f"state ({layer}): names: {port} is an ATEM input; ATEM input names stay "
                       f"generic on the switcher (Nexus Space #4)")
        elif driver not in ("atem", "videohub"):
            topo.error(f"state ({layer}): names: {dev.label} has no port names Nexus can set")
    for mv, spec in t.multiviews.items():
        info = port_info(topo, mv)
        if info is None or info[1] != "mv":
            topo.error(f"state: multiviews: no multiview {mv}")
            continue
        dev = info[0]
        if spec["layout"] is not None:
            v, layer = spec["layout"]
            ok = v in MV_LAYOUTS if isinstance(v, str) else (isinstance(v, int) and 0 <= v <= 15)
            if not ok:
                topo.error(f"state ({layer}): {mv}: layout {v} is not programTop, programBottom, "
                           f"programLeft, programRight or 0-15")
        count = (dev.spec.get("composites") or {}).get("windows", 16)
        for n, (src, layer) in spec["windows"].items():
            if not 1 <= n <= count:
                topo.error(f"state ({layer}): {mv}: no window {n} (1-{count})")
            elif src not in topo.sources:
                if not _selectable(topo, src, dev):
                    topo.error(f"state ({layer}): {mv} window {n}: unknown source {src}")
            elif not _feeds_switcher(topo, src, dev):
                topo.error(f"state ({layer}): {mv} window {n}: {topo.sources[src]['name']} "
                           f"is not an input of {dev.label}")
    for res, (port, layer) in t.crosspoints.items():
        info = port_info(topo, res)
        if info is None or not (info[1] == "aux" or (info[1] == "out" and info[0].spec.get("behaviour") == "matrix")):
            topo.error(f"state ({layer}): crosspoints: {res} is not a Videohub output or an ATEM aux")
        elif not _selectable(topo, port, info[0]):
            topo.error(f"state ({layer}): crosspoints: {res} can't select {port}")
    st = State()
    for dest, (src, layer) in t.routes.items():
        plan = resolve(topo, st, src, dest)
        if not plan.ok:
            topo.error(f"state ({layer}): route {src} -> {dest} refused: {plan.reason}")
            continue
        commit(topo, st, src, dest, plan)
        t.plans[dest] = plan
    for dev_id, settings in t.decks.items():
        dev = topo.devices.get(dev_id)
        if dev is None or dev.spec.get("driver") != "hyperdeck":
            topo.error(f"state: decks: {dev_id} is not a HyperDeck")
            continue
        for key, (v, layer) in settings.items():
            if key == "file_format":
                topo.error(f"state ({layer}): {dev_id}: file_format is set by deck setup, not by a "
                           f"reset (it can reboot the deck)")
            elif key not in DECK_SETTINGS:
                topo.error(f"state ({layer}): {dev_id}: unknown deck setting {key}")
            elif DECK_SETTINGS[key] and v not in DECK_SETTINGS[key]:
                topo.error(f"state ({layer}): {dev_id}: {key} {v} is not one of "
                           f"{', '.join(DECK_SETTINGS[key])}")
    for port, (text, origin) in target_names(topo):
        dev = port_info(topo, port)[0]
        if dev.spec.get("driver") == "atem" and (not 1 <= len(text) <= ATEM_NAME_MAX
                                                 or not all(" " <= c <= "~" for c in text)):
            topo.error(f"state ({origin}): name '{text}' for {port} must be 1-{ATEM_NAME_MAX} "
                       f"printable ASCII characters on an ATEM")


def _port_label(topo: Topology, port: str) -> str:
    """A device port as people say it: 'ATEM 1 Aux 1', or 'Cart LUT box A' when it has one."""
    dev, kind, num = port_info(topo, port)
    if kind in ("in", "out") and num == 1 and port_info(topo, f"{dev.id}.{kind}2") is None:
        return dev.label
    word = {"in": "In", "out": "Out", "aux": "Aux", "mv": "MV", "int": "Int"}[kind]
    return f"{dev.label} {word} {num}"


def _derived_name(topo: Topology, port: str):
    """The label a port gets when no layer names it, and why. None: Nexus leaves it alone."""
    dev, kind, _ = port_info(topo, port)
    if dev.spec.get("behaviour") == "matrix" and kind == "in":
        w = topo._fed_by.get(port)
        src = next((s for s in topo.sources.values() if w and s["port"] == w.src), None)
        if src and w.evidence not in ("workstation", "insert"):
            return src["name"], "source"
        if port in topo.inputs_meta:
            return topo.inputs_meta[port]["label"], "workstation"
        if src:
            return src["name"], "source"
        if w:
            return _port_label(topo, w.src), "wire"
        return None
    if dev.spec.get("behaviour") == "matrix" and kind == "out":
        if port in topo.destinations:
            return topo.destinations[port]["label"], "destination"
        w = next((w for w in topo.wires if w.src == port), None)
        return (_port_label(topo, w.dst), "wire") if w else None
    if kind == "aux":
        w = next((w for w in topo.wires if w.src == port), None)
        if w and w.dst in topo.destinations:
            return topo.destinations[w.dst]["label"], "destination"
    return None


def target_names(topo: Topology):
    """Every port name a reset sets, device by device, as (port, (text, origin))."""
    t = topo.target
    out = []
    for dev in topo.devices.values():
        ports = [p for p in t.names if p.rsplit(".", 1)[0] == dev.id and port_info(topo, p)]
        spec = dev.spec
        if spec.get("behaviour") == "matrix":
            ports += [f"{dev.id}.in{n}" for n in range(1, spec["inputs"] + 1)]
            ports += [f"{dev.id}.out{n}" for n in range(1, spec["outputs"] + 1)]
        if spec.get("driver") == "atem":
            ports += [f"{dev.id}.aux{n}" for n in range(1, (spec.get("selectors") or {}).get("count", 0) + 1)]
        seen = set()
        ordered = []
        for p in ports:
            if p not in seen:
                seen.add(p)
                ordered.append(p)
        ordered.sort(key=lambda p: (PORT_KIND_ORDER[port_info(topo, p)[1]], port_info(topo, p)[2]))
        for p in ordered:
            # Names a layer sets win; cabling-derived names beat what was captured live.
            if p in t.names and t.names[p][1] != "captured":
                out.append((p, t.names[p]))
                continue
            d = _derived_name(topo, p)
            if d:
                out.append((p, d))
            elif p in t.names:
                out.append((p, t.names[p]))
    return out


def plan_crosspoints(topo: Topology, source: str, plan: Plan) -> list[tuple[str, str]]:
    """Each selector a route plan uses (ATEM aux, router output) and the port it selects."""
    cur, out = topo.sources[source]["port"], []
    for res in plan.resources:
        dev, kind, _ = port_info(topo, res)
        if kind == "aux" or dev.spec.get("behaviour") == "matrix":
            entry = _entry(topo, cur, dev)
            if entry:
                out.append((res, entry))
        cur = res
    return out


def expectations(topo: Topology) -> dict[str, tuple]:
    """Everything a reset to this project sets, one key per readable value:
    '<device> standard', '<port> name', '<selector> source', '<mv> layout',
    '<mv> window <n>', '<deck> <setting>' -> (value, layer). Routes and pins beat
    plain crosspoints; later keys overwrite earlier ones in place."""
    t = topo.target
    exp: dict[str, tuple] = {}
    if t.standard:
        for dev in topo.devices.values():
            if dev.spec.get("driver") in ("atem", "hyperdeck"):
                exp[f"{dev.id} standard"] = t.standard
    for port, value in target_names(topo):
        exp[f"{port} name"] = value
    for res, value in t.crosspoints.items():
        exp[f"{res} source"] = value
    for res, src in topo.pinned.items():
        info = port_info(topo, res)
        entry = _entry(topo, topo.sources[src]["port"], info[0]) if info and src in topo.sources else None
        if entry:
            exp[f"{res} source"] = (entry, "pinned")
    for dest, (src, layer) in t.routes.items():
        if dest in t.plans:
            for res, entry in plan_crosspoints(topo, src, t.plans[dest]):
                exp[f"{res} source"] = (entry, layer)
    for mv, spec in t.multiviews.items():
        info = port_info(topo, mv)
        if info is None or info[1] != "mv":
            continue
        if spec["layout"] is not None:
            exp[f"{mv} layout"] = (str(spec["layout"][0]), spec["layout"][1])
        for n, (v, layer) in sorted(spec["windows"].items()):
            port = _entry(topo, topo.sources[v]["port"], info[0]) if v in topo.sources else v
            if port:
                exp[f"{mv} window {n}"] = (port, layer)
    for dev_id, settings in t.decks.items():
        for k, value in settings.items():
            exp[f"{dev_id} {k}"] = value
    return exp


def matches(want: str, live: str) -> bool:
    """Equal, except that each {date} in `want` stands for any 8 digits (YYYYMMDD)."""
    parts = want.split("{date}")
    i = 0
    for n, part in enumerate(parts):
        if n:
            if not (len(live) >= i + 8 and live[i:i + 8].isdigit() and live[i:i + 8].isascii()):
                return False
            i += 8
        if live[i:i + len(part)] != part:
            return False
        i += len(part)
    return i == len(live)


def _live(topo: Topology, d: dict, subject: str, what: str):
    if what == "standard":
        return d.get("standard")
    if what == "name":
        return (d.get("names") or {}).get(subject)
    if what == "source":
        return (d.get("crosspoints") or {}).get(subject)
    if what == "layout":
        v = ((d.get("multiviews") or {}).get(subject) or {}).get("layout")
        return None if v is None else str(v)
    if what.startswith("window "):
        return (((d.get("multiviews") or {}).get(subject) or {}).get("windows") or {}).get(what[7:])
    return (d.get("settings") or {}).get(what)


def drift_lines(topo: Topology, snap: dict) -> list[str]:
    """Live (a rig-snapshot/1 document) against what a reset to this project would set."""
    devices = snap.get("devices") or {}
    lines, skipped = [], set()
    same = differ = unchecked = 0
    for key, (want, layer) in expectations(topo).items():
        subject, what = key.split(" ", 1)
        dev_id = subject if subject in topo.devices else port_info(topo, subject)[0].id
        d = devices.get(dev_id)
        if not d or not d.get("online"):
            if dev_id not in skipped:
                skipped.add(dev_id)
                lines.append(f"  {dev_id}: {'offline' if d else 'not in the snapshot'}, not checked")
            unchecked += 1
            continue
        live = _live(topo, d, subject, what)
        if live is None:
            lines.append(f"  {key}: not reported -> {want} ({layer})")
            differ += 1
        elif not matches(want, str(live)):
            lines.append(f"  {key}: {live} -> {want} ({layer})")
            differ += 1
        else:
            same += 1
    head = (f"{topo.project} vs snapshot {snap.get('taken', '?')}: "
            f"{same} match, {differ} differ, {unchecked} not checked")
    return [head] + lines


def run_drift():
    """The fixture snapshot against hercules-rebuild."""
    snap = load_yaml(ROOT / "fixtures/snapshot-hercules.yaml")
    for line in drift_lines(load_project(ROOT / "projects/hercules-rebuild.yaml"), snap):
        print(line)


def run_state_errors():
    """One of each target-state mistake, so both engines word them the same way."""
    print_state(load_project(ROOT / "fixtures/state-errors.yaml"))


def print_state(topo: Topology):
    """The reset target, as the golden files and Swift print it."""
    t = topo.target
    print(f"{topo.project}: rig {topo.rig or '-'}, show type {topo.showtype or '-'}")
    if t.standard:
        print(f"standard: {t.standard[0]} ({t.standard[1]})")
    print("names:")
    for port, (text, origin) in target_names(topo):
        print(f"  {port}  {text} ({origin})")
    print("crosspoints:")
    for res, (port, layer) in t.crosspoints.items():
        print(f"  {res} <- {port} ({layer})")
    print("multiviews:")
    for mv, spec in t.multiviews.items():
        layout = f" layout {spec['layout'][0]} ({spec['layout'][1]})" if spec["layout"] else ""
        wins = ", ".join(f"{n} {topo.sources[s]['name'] if s in topo.sources else s}"
                         for n, (s, _) in sorted(spec["windows"].items()))
        print(f"  {mv}{layout}: {wins}")
    print("routes:")
    for dest, (src, layer) in t.routes.items():
        name = topo.sources[src]["name"] if src in topo.sources else src
        plan = t.plans.get(dest)
        via = f" via {', '.join(plan.resources)}" if plan else " REFUSED"
        print(f"  {dest} <- {name} ({layer}){via}")
    for res, src in topo.pinned.items():
        name = topo.sources[src]["name"] if src in topo.sources else src
        print(f"  {res} <- {name} (pinned)")
    print("decks:")
    for dev, settings in t.decks.items():
        print(f"  {dev}: " + ", ".join(f"{k} {v} ({layer})" for k, (v, layer) in settings.items()))
    print_issues(topo)


# ------------------------------------------------------------------------ CLI

def print_issues(topo: Topology):
    for level, msg in topo.issues:
        print(f"  [{level}] {msg}")


def describe(topo, source):
    return topo.sources[source]["name"]


def run_demo():
    print("=" * 78)
    print("HERCULES -- validate as documented (36 cameras)")
    topo = load_project(ROOT / "projects" / "hercules.yaml")
    print_issues(topo)

    print("\nHERCULES -- validate at 42 cameras (37-42 -> ATEM 2 inputs 9-14, planned)")
    t42 = load_project(ROOT / "projects" / "hercules.yaml", camera_count=42)
    for level, msg in t42.issues:
        if "kx3" in msg or "kx4" in msg or level == "INFO":
            print(f"  [{level}] {msg}")
    print(f"  cameras loaded: {sum(1 for s in t42.sources.values() if s['group'] == 'array')}")

    st = State()
    def route(topo, st, src, dst, tf=(), steal=False, quiet=False):
        p = resolve(topo, st, src, dst, tf, steal)
        dl = topo.destinations[dst]["label"]
        tag = f" + {'+'.join(tf)}" if tf else ""
        print(f"\n> {describe(topo, src)}{tag}  ->  {dl}")
        if not p.ok:
            print(f"  REFUSED: {p.reason}")
            return p
        for c in p.commands:
            print(f"  {c}")
        if p.shared:
            print(f"  shares already-live: {', '.join(p.shared)}")
        for res, imp in p.steals.items():
            print(f"  STEALS {res} from: {', '.join(topo.destinations[d]['label'] for d in imp)}")
        commit(topo, st, src, dst, p, tf)
        return p

    print("\n" + "=" * 78)
    print("SCENARIO 1 -- the Aux 3 clash in today's Companion pages")
    print("Companion pins BOTH 'Add'l 2 camera picks' and 'Smart Cart multiview cycle' to ATEM 1 Aux 3")
    print("(Videohub in 3). Start from the state the Smart Cart multiview button leaves behind:")
    st.carries["atem1.aux3"] = ("atem1.mv1", ())
    st.carries["cart.vh.out2"] = ("atem1.mv1", ())
    st.routes["cart.vh.out2"] = {"source": "atem1.mv1", "transforms": (),
                                 "resources": ["atem1.aux3", "cart.vh.out2"], "broken": False}
    print("  Smart Cart (Top Right) = ATEM1 Multi 1 via Aux 3 -> Videohub in 3")
    print("  Companion's 'FC Cam' key on Add'l 2 would now set Aux 3 to input 23 and silently")
    print("  replace the Smart Cart multiview. The engine instead:")
    route(topo, st, "kx23", "cart.vh.out9")             # Add'l 2 wants FC Cam
    route(topo, st, "kx10", "cart.vh.out8")             # Add'l 1 shows camera 10

    print("\nSCENARIO 2 -- same camera to a second destination reuses the live path")
    route(topo, st, "kx23", "cart.vh.out3")

    print("\nSCENARIO 3 -- recording protection")
    st.recording.add("hd1.in1")
    route(topo, st, "kx05", "hd1.in1")
    # Fill every free aux->Videohub return so the next request must contend.
    print("\nSCENARIO 4 -- the tie-line pool runs out (ATEM 1 has 4 returns into the cart)")
    route(topo, st, "kx30", "cart.vh.out4")
    print("  (Aux 1-4 now all carry a different picture)")
    route(topo, st, "kx01", "cart.vh.out6")
    print("\n  Same request with confirm-before-steal (second press):")
    route(topo, st, "kx01", "cart.vh.out6", steal=True)
    print("  (Aux 2, 3 and 4 each feed one picture; the least recently used one goes)")
    broken = [topo.destinations[d]["label"] for d, r in st.routes.items() if r.get("broken")]
    print(f"  now flagged broken (amber keys): {', '.join(broken)}")

    print("\n" + "=" * 78)
    print("EXAMPLE 3-CAM SHOW on the DTSv2 cart -- same engine, different project file")
    ex = load_project(ROOT / "projects" / "example-3cam.yaml")
    print_issues(ex)
    s2 = State()
    print("\n  The sheets' three look modes, as requests:")
    route(ex, s2, "camA", "cart.vh.out3", ("lut:cart",))                  # Internal LUT
    route(ex, s2, "camA", "cart.vh.out4", ("lut:dit",))                   # External LUT
    route(ex, s2, "camB", "cart.vh.out5", ("lut:dit",))                   # B has no DIT box
    route(ex, s2, "camA", "cart.vh.out1", ("lut:cart", "downconvert_1080"))

    print("\n" + "=" * 78)
    print("STREAM DECK PAGE MATH (Hercules views, MK.2 = 15 keys, 4 source keys per bank)")
    n_sources = {g: sum(1 for s in t42.sources.values() if s["group"] == g)
                 for g in ("array", "multiviews", "witcams", "feeds")}
    print(f"  sources at 42 cams: {n_sources}  total {sum(n_sources.values())}")
    print(f"  views: {len(topo.views)} template pages (one per destination), "
          f"vs 33 bank pages + 3 hubs in Companion at 36 cameras")


def run_load_test(path: Path):
    """Route a different array camera to every cart monitor at once; report steals."""
    topo = load_project(path)
    st = State()
    monitors = [d for d, m in topo.destinations.items() if m.get("kind") == "monitor"]
    cams = [s for s, m in topo.sources.items() if m["group"] == "array"]
    ok = refused = 0
    for i, dest in enumerate(monitors):
        p = resolve(topo, st, cams[(i * 5) % len(cams)], dest)
        if p.ok:
            commit(topo, st, cams[(i * 5) % len(cams)], dest, p)
            ok += 1
        else:
            refused += 1
    print(f"{topo.project}: {len(monitors)} cart monitors, distinct camera on each -> "
          f"{ok} routed, {refused} refused without stealing")


def run_refusals():
    """One request per kind of refusal, so both engines name blockers the same way."""
    def show(topo, st, src, dst, tf=(), steal=False):
        p = resolve(topo, st, src, dst, tf, steal)
        tag = f" + {'+'.join(tf)}" if tf else ""
        sname = topo.sources[src]["name"] if src in topo.sources else src
        dname = topo.destinations[dst]["label"] if dst in topo.destinations else dst
        print(f"> {sname}{tag}  ->  {dname}"
              + ("  (second press)" if steal else ""))
        if not p.ok:
            print(f"  REFUSED: {p.reason}")
            return p
        for res, imp in p.steals.items():
            print(f"  STEALS {res} from: {', '.join(topo.destinations[d]['label'] for d in imp)}")
        commit(topo, st, src, dst, p, tf)
        print(f"  ok via {', '.join(p.resources)}")
        return p

    rb = load_project(ROOT / "projects" / "hercules-rebuild.yaml")
    st = State()
    monitors = [d for d, m in rb.destinations.items() if m.get("kind") == "monitor"]
    print("hercules-rebuild: ATEM 1 cameras 1-8 on the first 8 cart monitors, then a 9th")
    for i, dest in enumerate(monitors[:8]):
        cam = f"kx{i + 1:02}"
        commit(rb, st, cam, dest, resolve(rb, st, cam, dest))
    show(rb, st, "kx09", monitors[8])
    show(rb, st, "kx09", monitors[8], steal=True)
    show(rb, st, "kx02", "hd2.in1")
    st.recording.add("hd2.in1")
    show(rb, st, "kx40", "hd2.in1")

    hz = load_project(ROOT / "projects" / "hercules.yaml")
    st = State()
    print("\nhercules (as documented)")
    show(hz, st, "clean1", "hd1.in1")
    show(hz, st, "kx01", "cart.vh.out1", ("denoise",))
    show(hz, st, "kx01", "cart.vh.out1", ("lut:dit",))
    show(hz, st, "kx01", "nowhere")
    show(hz, st, "kx99", "cart.vh.out1")


def run_ties():
    """52-camera recable: ATEM 2 cameras reach the cart through ties into ATEM 1."""
    t = load_project(ROOT / "projects" / "hercules-52.yaml")
    st = State()
    monitors = [d for d, m in t.destinations.items() if m.get("kind") == "monitor"]
    print("hercules-52: cameras 29-37 (all on ATEM 2) on the 9 cart monitors, then more screens")
    reqs = [(f"kx{29 + i:02}", d) for i, d in enumerate(monitors)]
    reqs += [("kx01", "cart.vh.out10"), ("kx40", "cart.vh.out11"), ("kx02", "cart.vh.out11")]
    for src, dst in reqs:
        p = resolve(t, st, src, dst)
        print(f"> {t.sources[src]['name']}  ->  {t.destinations[dst]['label']}")
        if not p.ok:
            print(f"  REFUSED: {p.reason}")
            continue
        commit(t, st, src, dst, p)
        print(f"  ok via {', '.join(p.resources)}")


def run_internal():
    """ATEM internal sources: program and clean feeds, selected on an aux like any input."""
    rb = load_project(ROOT / "projects" / "hercules-rebuild.yaml")
    st = State()
    feeds = [f"{s} = {m['port']} ({m['name']})" for s, m in rb.sources.items() if m["group"] == "feeds"]
    print("hercules-rebuild feeds: " + ", ".join(feeds))
    for src, dst in (("atem1.program", "cart.vh.out1"), ("atem1.clean1", "hd1.in1"),
                     ("atem2.program", "cart.vh.out2"), ("atem1.program", "cart.vh.out3")):
        p = resolve(rb, st, src, dst)
        print(f"\n> {rb.sources[src]['name']}  ->  {rb.destinations[dst]['label']}")
        if not p.ok:
            print(f"  REFUSED: {p.reason}")
            continue
        for c in p.commands:
            print(f"  {c}")
        if p.shared:
            print(f"  shares already-live: {', '.join(p.shared)}")
        commit(rb, st, src, dst, p)


def export_json(out_dir: Path):
    """Mirror every YAML file as JSON, same structure, for the Swift loader (no YAML lib in Nexus).

    Keys stay in YAML order: the resolver's tie-breaks and the validator's message order
    follow declaration order, and the Swift loader reads keys in file order."""
    import json
    count = 0
    for src in sorted(ROOT.rglob("*.yaml")):
        if out_dir in src.parents:
            continue
        rel = src.relative_to(ROOT).with_suffix(".json")
        dst = out_dir / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_text(json.dumps(load_yaml(src), indent=2, ensure_ascii=False) + "\n")
        count += 1
    print(f"wrote {count} JSON files to {out_dir}")


def write_golden(out_dir: Path):
    """Freeze reference outputs. The Swift port must reproduce these byte for byte."""
    import contextlib
    import io
    out_dir.mkdir(parents=True, exist_ok=True)
    jobs = {
        "validate-hercules.txt": lambda: print_issues(load_project(ROOT / "projects/hercules.yaml")),
        "validate-hercules-42.txt": lambda: print_issues(load_project(ROOT / "projects/hercules.yaml", 42)),
        "validate-hercules-rebuild.txt": lambda: print_issues(load_project(ROOT / "projects/hercules-rebuild.yaml")),
        "validate-example-3cam.txt": lambda: print_issues(load_project(ROOT / "projects/example-3cam.yaml")),
        "loadtest-hercules.txt": lambda: run_load_test(ROOT / "projects/hercules.yaml"),
        "loadtest-hercules-rebuild.txt": lambda: run_load_test(ROOT / "projects/hercules-rebuild.yaml"),
        "demo.txt": run_demo,
        "refusals.txt": run_refusals,
        "internal.txt": run_internal,
        "state-hercules-rebuild.txt": lambda: print_state(load_project(ROOT / "projects/hercules-rebuild.yaml")),
        "state-example-3cam.txt": lambda: print_state(load_project(ROOT / "projects/example-3cam.yaml")),
        "state-errors.txt": run_state_errors,
        "state-captured.txt": lambda: print_state(load_project(ROOT / "projects/hercules-rebuild.yaml",
                                                               captured=ROOT / "fixtures/snapshot-hercules.yaml")),
        "drift-hercules-rebuild.txt": run_drift,
        "validate-hercules-52.txt": lambda: print_issues(load_project(ROOT / "projects/hercules-52.yaml")),
        "loadtest-hercules-52.txt": lambda: run_load_test(ROOT / "projects/hercules-52.yaml"),
        "state-hercules-52.txt": lambda: print_state(load_project(ROOT / "projects/hercules-52.yaml")),
        "ties-hercules-52.txt": run_ties,
    }
    for name, fn in jobs.items():
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            fn()
        (out_dir / name).write_text(buf.getvalue())
    print(f"wrote {len(jobs)} golden files to {out_dir}")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    v = sub.add_parser("validate")
    v.add_argument("project")
    v.add_argument("--cameras", type=int)
    sub.add_parser("demo")
    sp = sub.add_parser("state", help="what a reset to this project sets on the rig")
    sp.add_argument("project")
    sp.add_argument("--captured", help="a rig-snapshot/1 file to use as the captured default")
    dp = sub.add_parser("drift", help="a rig-snapshot/1 file against what a reset would set")
    dp.add_argument("project")
    dp.add_argument("snapshot")
    lt = sub.add_parser("loadtest")
    lt.add_argument("project")
    sub.add_parser("tojson", help="mirror YAML as JSON into json/")
    sub.add_parser("golden", help="freeze reference outputs into golden/")
    args = ap.parse_args()
    if args.cmd == "tojson":
        export_json(ROOT / "json")
        return
    if args.cmd == "golden":
        write_golden(ROOT / "golden")
        return
    if args.cmd == "drift":
        for line in drift_lines(load_project(Path(args.project).resolve()), load_yaml(Path(args.snapshot))):
            print(line)
        return
    if args.cmd == "state":
        topo = load_project(Path(args.project).resolve(),
                            captured=Path(args.captured).resolve() if args.captured else None)
        print_state(topo)
        sys.exit(1 if any(l == "ERROR" for l, _ in topo.issues) else 0)
    if args.cmd == "loadtest":
        run_load_test(Path(args.project).resolve())
        return
    if args.cmd == "validate":
        topo = load_project(Path(args.project).resolve(), args.cameras)
        print_issues(topo)
        sys.exit(1 if any(l == "ERROR" for l, _ in topo.issues) else 0)
    run_demo()


if __name__ == "__main__":
    main()
