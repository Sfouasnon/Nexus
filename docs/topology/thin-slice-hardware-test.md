# Thin slice: Stream Deck → Nexus → real gear

Status 2026-11-29: built and tested against fakes and the `--demo` Videohub. **Never run
against hardware yet.** This is the checklist for the first hardware session.

## What's in it

| Piece | File | Does |
|---|---|---|
| Executor | `Sources/Topology/Executor.swift` | Runs a plan's commands in order, upstream first. Waits for matching readback per hop (500 ms default), then the next hop. One plan at a time. Stops at the first failed hop; **no compensation yet**. |
| Videohub driver | `Sources/Plant/Drivers/VideohubRouteDriver.swift` | Routes through the tab's `RouterStore.applyRemoteRoute` (keeps its lock checks). Readback = `store.routes`, only once the store has no pending route on that output. |
| ATEM aux driver | `Sources/Plant/Drivers/ATEMAuxDriver.swift` + `NexusBridge` | `setAuxOutput` on the tab's session-0 controller; readback = the aux's `sourceID` in published state. Refuses an aux beyond the switcher's count. Auxes only, no multiview windows. |
| Surface v2 server | `Sources/Surface/` | Protocol v2 on 127.0.0.1:9993, same contract as `streamdeck/mock/mock_server.py`. Drift and offline from readback, polled every 250 ms. Audit log `~/Library/Application Support/Nexus/route-log.jsonl`, favourites `…/favorites.json`. |

Not in it: HyperDeck record protection (only `protect: always` is enforced), restoring
upstream hops after a failure, multiview windows, telling what a drifted monitor really shows.

## Turning it on

It's **off** at launch. Start it from the **Surface** menu ("Start Stream Deck v2: <project>")
or launch with `--surface-v2 <project>`. The Surface menu shows the port, deck connections and
the **device mapping**. Read the mapping before pressing a key:

- A project device maps to the tab whose address equals its `host` in the project.
- Otherwise it maps **by order** (1st ATEM in the project → 1st ATEM tab). The menu says
  `BY ORDER` and shows both addresses. A by-order mapping can drive a different box than the
  project file means, so check it.

Settings (optional, `defaults write` or `-key value` on the command line):
`nexus.surface.port` (9993), `nexus.surface.hopTimeoutMs` (500), `nexus.topologyDir`
(default: `Topology/` next to `build/`).

**Companion:** while Companion still has route buttons for the same router, Nexus's
protection is advisory, and Videohub locks can't tell the two apart on one Mac (HANDOVER §9).

## Session plan

1. **Videohub only first.** Project `example-3cam` maps only the cart Videohub. Connect the
   Videohub tab, start the surface, and run the plugin (`streamdeck/README.md`).
   - A camera to a monitor: key goes green outline, then green. The route log shows the hop and its ms.
   - The same key again: re-sends, stays green. **Check: does the Videohub echo a route that
     didn't change?** If it doesn't, the hop times out and the key goes amber, while the
     picture is fine. That decides whether the driver should skip unchanged crosspoints.
   - Change that monitor from the Videohub tab or front panel: key goes amber (drifted) within ~250 ms.
   - Lock an output from another client: Nexus refuses, and the reason says "locked".
2. **ATEM aux.** `hercules-rebuild` (or a copy of it with your bench's addresses as `host`).
   - Route a camera to a monitor through an ATEM 1 aux and watch the ATEM aux follow.
   - **Check SDK source IDs:** physical input N = ID N; Program 10010, Preview 10011,
     Clean Feed 1 7001, Clean Feed 2 7002. A wrong ID shows as "still reports something else".
   - **Check aux numbering:** model Aux 1 = the switcher's Aux 1 (driver sends index 0).
   - Fill 8 returns, press a 9th: "Steal? 1", second press takes it, victim goes amber.
3. **Latency.** Read the `ms` per hop in `route-log.jsonl`. If ATEM hops run close to 500 ms,
   raise `nexus.surface.hopTimeoutMs` and say so; HANDOVER estimated 80–155 ms per 3 hops.

## Tests without hardware

- `Tools/test-topology.sh`: golden files plus executor/engine checks on a fake clock.
- `python3 Tools/surface-smoke.py`: launches `build/Nexus.app --demo --surface-v2 example-3cam`
  on port 9994 and drives it over the protocol. Demo only; it touches no device.
- `python3 Tools/surface-mock-smoke.py`: the real app (not demo) with one Videohub tab pointed
  at Videohub CNTRL's mock router on 127.0.0.1:10990, driven over protocol v2. Covers confirm
  from the router's report, re-send, drift, a locked output, an ACK with no report (500 ms
  timeout), and the router going away. Launch arguments only; your saved tabs aren't used.
  Port 9990 on this Mac is held by Blackmagic's own Videohub server, hence `videohub.port`.
- Queue them through Quad, after `Tools/build.sh`.

Known from the mock run: after a hop times out, RouterStore keeps its own 6 s pending-route
guard, so that router refuses new routes ("A route is already pending") for up to 6 s.
