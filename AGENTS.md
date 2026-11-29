# Agents working in Nexus

Several agents (Claude Code, Codex) work in this folder at once. Read this file, then
`docs/topology/HANDOVER.md`, before your first edit.

## The rules

1. **Stay in your lane.** Edit only the files your lane owns (table below). To change a
   shared file, first say so in the Quad room, make the smallest change, and say when
   you're done:

   ```
   python3 ~/Quad/bin/post.py say --agent Nexus-core --next-min 10 --text "@all editing Tools/build.sh: adding Sources/Topology"
   ```

2. **Never send commands to real hardware.** Use `--demo`,
   `~/Desktop/Apps/Blackmagic Videohub CNTRL/TestSupport/mock_videohub_server.py`, or a mock
   you write. Stephen runs hardware tests himself.
3. **Builds and test runs go through Quad**, never straight in a terminal. `Tools/build.sh`
   deletes and rewrites `build/`, so two builds at once corrupt each other. Before you
   queue a build, check `BOARD.md` for any Nexus build queued or running, and chain onto
   it with `--after qNNN`.
4. **Keep the Swift port and `Topology/topo.py` in agreement.** Any behaviour change lands
   in both, with `Topology/golden/` regenerated in the same pass.
5. **Ports are 1-based in the model.** Convert only inside device drivers.
6. **One branch for this work: `topology`.** Commit only your own files, by path
   (`git add Sources/Topology`), with a message starting with your lane, e.g.
   `core: resolver steal tie-break`. Stephen merges and pushes.
7. **Report honestly.** Say what you ran, what passed, and what you didn't test.

## Lanes

| Lane | Quad name | Owns | Starts |
|---|---|---|---|
| A: topology core | `Nexus-core` | `Sources/Topology/`, `Tests/Topology/`, `Tools/test-topology.sh`, `Topology/topo.py`, `Topology/json/`, `Topology/golden/` | Now |
| B: plant and drivers | `Nexus-plant` | `Sources/Plant/` | When Nexus-core posts "contract up" (`Model.swift` + `Plan.swift` in place) |
| D: Stream Deck v2 | `Nexus-deck` | `streamdeck/`, `Sources/Surface/`, `docs/topology/control-protocol-v2.md` | Now, against a mock server |
| E: graph view | `Nexus-graph` | `Sources/Graph/` | After Phase 2 is done |

There's no Lane C. Phases 3 and 4 are shared between the lanes above, as `HANDOVER.md` §7
says.

**Shared files:** announce before editing, one agent at a time.
- `Tools/build.sh`
- `Sources/NexusApp.swift`
- `Sources/NexusBridge.*`
- `Topology/library/`, `Topology/workstations/`, `Topology/projects/`, `Topology/README.md`
- `README.md`, `AGENTS.md`, `docs/topology/HANDOVER.md`

**Hands off** unless Stephen asks:
- `Sources/ATEM/`, `Sources/Videohub/`, `Sources/HyperDeck/`. Wrap them; don't restructure.
- `docs/topology/reference/`, which isn't in git.

## Quad

The protocol is in `~/Quad/AGENTS.md`: hello, inbox, board, submit, check-in, bye. Use your
lane's Quad name and a colour nobody in the room is using. In a remote chat, the folder is
`$HOME/mnt/Quad`; in a local terminal, it's `~/Quad`. `--cwd` is always the Mac path.

Resource figures below are estimates. Correct `--est-min` from your own finished jobs
(`~/Quad/jobs/q*.json`).

Build Nexus. CPU only:

```
python3 ~/Quad/bin/post.py submit --agent Nexus-core --title "Nexus build" --cwd ~/Desktop/Apps/Nexus --cmd './Tools/build.sh' --gpu 0 --mem-gb 3 --est-min 6 --priority 3 --reason "verify Sources/Topology compiles into the app"
```

Topology tests (once `Tools/test-topology.sh` exists):

```
python3 ~/Quad/bin/post.py submit --agent Nexus-core --title "topology tests" --cwd ~/Desktop/Apps/Nexus --cmd './Tools/test-topology.sh' --gpu 0 --mem-gb 1 --est-min 3 --priority 3 --reason "Swift resolver vs golden outputs"
```

Regenerate the JSON mirror and golden files after a model or `topo.py` change:

```
python3 ~/Quad/bin/post.py submit --agent Nexus-core --title "topology golden" --cwd ~/Desktop/Apps/Nexus/Topology --cmd '.venv/bin/python topo.py tojson && .venv/bin/python topo.py golden' --gpu 0 --mem-gb 0.5 --est-min 1 --priority 3 --reason "refresh json/ and golden/ after model change"
```

Demo UI screenshot, no hardware:

```
python3 ~/Quad/bin/post.py submit --agent Nexus-plant --title "plant view capture" --cwd ~/Desktop/Apps/Nexus --cmd 'build/Nexus.app/Contents/MacOS/Nexus --demo --capture-ui build/plant-preview.png' --gpu 0.1 --mem-gb 1 --est-min 2 --priority 3 --after qNNN --reason "check Plant tab renders in demo"
```

Stream Deck plugin build:

```
python3 ~/Quad/bin/post.py submit --agent Nexus-deck --title "streamdeck build" --cwd ~/Desktop/Apps/Nexus/streamdeck --cmd 'npm ci && npm run typecheck && npm run build' --gpu 0 --mem-gb 2 --est-min 4 --priority 3 --reason "plugin v2 build"
```

## Starting a lane

Stephen opens one chat per lane and pastes that lane's prompt.

**Lane A: Nexus-core**
> You're Nexus-core, working in ~/Desktop/Apps/Nexus. Read AGENTS.md and
> docs/topology/HANDOVER.md, then say hello in Quad as Nexus-core. Phase 1:
> 1. Create Sources/Topology/Model.swift and Plan.swift from the contracts in HANDOVER §6
>    first, and post "contract up" to @Nexus-plant.
> 2. Port the loader, validator and resolver from Topology/topo.py, reading Topology/json.
> 3. Write Tools/test-topology.sh and Tests/Topology so the Swift output matches
>    Topology/golden byte for byte.
> 4. Add Sources/Topology to Tools/build.sh (shared file: announce it).
> 5. Then do the two improvements in HANDOVER §7 Phase 1, in both Python and Swift, and
>    regenerate golden.
>
> Queue every build and test through Quad. Report the result of each pass.

**Lane B: Nexus-plant**
> You're Nexus-plant, working in ~/Desktop/Apps/Nexus. Read AGENTS.md and
> docs/topology/HANDOVER.md, then say hello in Quad as Nexus-plant. While you wait for
> Nexus-core's "contract up", read how ATEMController publishes state, RouterStore routes
> and PendingSalvo, and DirectHyperDeckStore transport. Then build Phase 2 in Sources/Plant:
> - PlantState, subscribing to the existing sessions
> - DeviceDriver adapters that are read-only for now
> - a Plant tab showing declared vs live, with drift
>
> It must send nothing to devices. Test with --demo and the mock Videohub server. Queue
> builds through Quad, chained after any Nexus build already queued.

**Lane D: Nexus-deck**
> You're Nexus-deck, working in ~/Desktop/Apps/Nexus. Read AGENTS.md and
> docs/topology/HANDOVER.md, then say hello in Quad as Nexus-deck. Phase 4, against a mock:
> 1. Copy the plugin from ~/Desktop/Apps/Blackmagic Videohub CNTRL/streamdeck into
>    Nexus/streamdeck. Leave the original untouched.
> 2. Write docs/topology/control-protocol-v2.md.
> 3. Build a Python mock v2 server in streamdeck/mock that serves the hercules-rebuild and
>    example-3cam projects from Topology/json.
> 4. Implement the slot-based actions and bundled MK.2 and XL profiles.
>
> Elgato's SDK can't create profiles at runtime; design around slots. Don't touch
> Sources/ outside Sources/Surface.

**Lane E: Nexus-graph**, after Phase 2
> You're Nexus-graph, working in ~/Desktop/Apps/Nexus. Read AGENTS.md and
> docs/topology/HANDOVER.md, then say hello in Quad as Nexus-graph. Spend one day on a spike
> comparing SwiftUI Canvas with a WKWebView hosting React Flow, reusing what
> ~/Desktop/Apps/DiagramBuilder already does with React Flow and elkjs. Recommend one to
> Stephen before building the Phase 5 graph view in Sources/Graph.
