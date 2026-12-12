# Nexus topology model (prototype)

A project-agnostic description of a video plant, plus a resolver that turns
"this source, this look, to that destination" into device commands.
`topo.py` is the reference for the Swift engine; it plans only, it never talks to hardware.

## Layers (each a separate file, each reusable)

| Layer | File | Changes when |
|---|---|---|
| Equipment library | `library/equipment.yaml` | you buy a new kind of device |
| Workstation standard | `workstations/smartcart-40.yaml` | the cart build changes |
| Workstation variant | `workstations/smartcart-40.<cart>.yaml` | one cart differs (ports 25-40) |
| Rig | `rigs/<rig>.yaml` | the stage is re-cabled (carts, ATEMs, decks it keeps), or its house `default:` changes |
| Show type | `showtypes/<type>.yaml` | what a kind of show (volumetric, ...) sets on the rig changes |
| Project / deployment | `projects/<show>.yaml` | every show |
| Live state | not a file -- Nexus device readback | every second |

A project may name a `rig:` and a `showtype:`. The rig's workstations, devices, wires,
destinations and pins load before the project's own. The **target state** -- what a
reset to the project sets: video standard, port names, multiviews, routes, deck
settings -- is the rig's `default:`, then the show type's `state:`, then the project's
`state:`, merged key by key. Videohub port names nobody sets are derived from the
cabling (source names, workstation labels, destination labels). ATEM input names are
never set: they stay generic on the switcher. `python3 topo.py state <project>` prints it.

Under all of that sits the **captured** layer: `rigs/<rig>.captured.yaml`, a
`rig-snapshot/1` document that Nexus writes from the live rig (Nexus menu > Rig State >
Capture as Rig Default). A snapshot lists, per device, what was read: `standard`,
`names`, `crosspoints` (aux or router output -> the 1-based port it selects, or
`sdk:<id>` for an ATEM source with no port), `multiviews` and deck `settings`. Names
derived from the cabling beat captured ones; routes and pins beat captured crosspoints.
`python3 topo.py drift <project> <snapshot>` compares a snapshot with the target; the
Rig State window shows the same comparison live. Saved snapshots go to
`~/Library/Application Support/Nexus/snapshots/`, never into git.

A project names the workstations it uses (`cart: {use: smartcart-40.dtsv2}`),
adds its own devices and cables, binds slots (cam.A, insert ext_lut_a) to real
things, and declares operator views. The engine and Stream Deck plugin never
change between Hercules and a 3-camera show.

## Rules the files follow

- Ports are 1-based everywhere (`vh.in7`, `atem1.aux3`, `atem1.mv2`). Drivers convert.
  A switcher's own sources (program, clean feed) are `atem1.int1`... in the order the
  library lists them; a project offers them with `internal_sources: {atem1: [program]}`.
- Every project wire carries `evidence: diagram | companion | planned | verified`.
  Only a commissioning check may write `verified`.
- A project wire that lands on a port the workstation already names must say
  `replaces: <label>`, so repurposing a cart port is deliberate, not silent.
- Looks are qualified transforms: `lut:cart` (sheet "Int Lut"), `lut:dit`
  (sheet "Ext Lut", an insert the project fills), `downconvert_1080`.
- Camera arrays are data: `cameras.count` + wiring rules. 36 -> 42 is a number.

## Run

```
python3 topo.py validate projects/hercules.yaml
```

```
python3 topo.py validate projects/hercules.yaml --cameras 42
```

```
python3 topo.py demo
```

```
python3 topo.py loadtest projects/hercules-rebuild.yaml
```

```
python3 topo.py state projects/hercules-rebuild.yaml
```

After changing any YAML or `topo.py`, regenerate the JSON mirror (what Nexus loads)
and the golden outputs (what the Swift tests compare against):

```
python3 topo.py tojson && python3 topo.py golden
```

Needs Python 3.10+ and PyYAML (`pip3 install pyyaml`).
