# Surface control protocol v2

Status: draft, Lane D (`Nexus-deck`). Implemented by `streamdeck/mock/mock_server.py`
(reference mock) and `streamdeck/src/protocol.ts` (plugin). The Swift server in
`Sources/Surface/` implements the same contract once the Phase 3 executor exists.

v2 replaces the v1 surface API (`ControlProtocol`/`ControlServer`/`ControlBridge`: one
port per router, raw 0-based crosspoints). In v2 a surface never names a device port. It
asks for **a source, optionally with looks, at a destination**, and Nexus's resolver
decides every hop.

## 1. Transport

- TCP on loopback only (`127.0.0.1`). Nexus refuses non-loopback peers.
- **One plant-wide port**, default **9993**. v1 used 9992 per router; using a different
  default lets a v1 and a v2 plugin run side by side during the cut-over.
- Newline-delimited JSON, UTF-8. One object per line, each with a `type`.
- Any number of clients. Every client gets every snapshot.
- Unknown `type`s are ignored by both sides, unknown fields too. Anything that changes
  the meaning of an existing field bumps `protocolVersion`.

## 2. Session

1. Client connects.
2. Server sends `hello`, then a full `snapshot`.
3. Server sends a new full `snapshot` whenever anything a surface shows changes
   (route confirmed, drift, recording starts, device offline, project switched).
   Snapshots are whole, not deltas: they're small (Hercules at 42 cameras is ~25 KB)
   and a client that misses one recovers on the next.
4. Client sends commands. Every command carries a client-chosen string `id`; the server
   answers each with exactly one `ack` carrying the same `id`. A `route` sent with
   `await:"confirmed"` also gets one `routed` message later, after its `ack`.

A client that sees `protocolVersion` other than 2 disconnects and stays disconnected.
Guessing at a changed wire format risks routing the wrong picture.

## 3. Server → client

### `hello`

```json
{"type":"hello","protocolVersion":2,"app":"Nexus","appVersion":"0.4.0"}
```

### `snapshot`

```json
{"type":"snapshot","snapshot":{
  "revision": 17,
  "project": {"id":"hercules-rebuild","label":"Hercules 4D ...","fileRevision":"sha256:3f9c0a1b7e2d4c55"},
  "online": true,
  "live": false,
  "liveSince": null,
  "sources": [
    {"id":"kx01","name":"AA Cam","group":"array"},
    {"id":"atem1.mv1","name":"ATEM1 Multi 1","group":"multiviews"}
  ],
  "groups": ["array","witcams","multiviews"],
  "destinations": [
    {"id":"cart.vh.out9","label":"Addl 2","kind":"monitor",
     "source":"kx23","sourceName":"FC Cam","looks":[],
     "state":"ok","routeID":"r-12","reason":null}
  ],
  "views": [
    {"id":"addl_2","label":"Add'l 2","destination":"cart.vh.out9",
     "groups":["array","multiviews","witcams"],"looks":["cam"]}
  ],
  "favorites": [
    {"slot":0,"label":"FC Cam > Addl 2",
     "route":{"source":"kx23","looks":[],"destination":"cart.vh.out9"}}
  ],
  "salvos": [
    {"id":"all-multis","name":"All multis","routes":[{"source":"atem1.mv1","looks":[],"destination":"cart.vh.out1"}]}
  ]
}}
```

Field rules:

| Field | Rule |
|---|---|
| `revision` | Increases by 1 per snapshot within one server run. |
| `project.fileRevision` | Opaque id of the loaded show file: `sha256:` + 16 hex digits over the project file and every workstation and library file it pulls in (the JSON mirror). Changes whenever any of those files changes and Nexus reloads; equal strings mean the same files. `null` with no project. Compare for equality only; never parse it. |
| `online` | `false` while the plant can't be driven at all (no project loaded, engine stopped). Every key draws offline. |
| `live` | "Show is live", set by the operator. While `true`, CompanionRouting must not regenerate or re-push buttons; it waits for `false`. Changes no routing in Nexus. Kept across a project switch and a Nexus relaunch. Clients that predate it treat a missing field as `false`. |
| `liveSince` | ISO 8601 UTC time the show went live, or `null` while not live. |
| `sources` | In **display order**. The server decides the order; clients never sort. |
| `sources[].cameraNumber` | Array cameras only: the camera number (1-based), the stable key ShowConsole uses (Nexus Space #3, #25). Absent on other sources. |
| `groups` | Every group used by `sources`, in display order. |
| `destinations[].source` | Logical source id currently on that destination, from readback. `null` if nothing known. |
| `destinations[].looks` | Looks of the current route, `[]` for a plain camera feed. |
| `destinations[].state` | One of `ok`, `pending`, `drifted`, `broken`, `offline`, `protected`. See §5. |
| `destinations[].routeID` | Opaque id of the route on that destination right now, or `null`. Used by `favorite.bind`. |
| `destinations[].reason` | Human text for `drifted`/`broken`/`offline`/`protected`, else `null`. |
| `views` | Operator pages from the project's `views:`. If a project declares none, the server synthesises one view per `kind: monitor` destination, with every group. |
| `views[].looks` | Look modes the view offers, in toggle order. `"cam"` means no transform. Defaults to `["cam"]`. |
| `favorites` | Bound favourite slots for this project. Slots without a binding are absent. |
| `salvos` | Named groups of route requests for this project. |

### `ack`

```json
{"type":"ack","id":"7","ok":true,"routeID":"r-13"}
{"type":"ack","id":"8","ok":false,"refusal":{
  "code":"occupied","reason":"all 8 ATEM 1 returns busy",
  "stealable":true,
  "steals":[{"resource":"atem1.aux3","destinations":["cart.vh.out2"],"labels":["Top Right"]}]}}
```

`ok:true` means the resolver found a plan and the executor **started** it. It does not
mean the picture is up: the destination goes `pending` and then `ok` when every hop is
confirmed from readback (HANDOVER §3.9). A surface shows confirmation from the snapshot,
never from the ack.

`refusal.code` is one of:

| Code | Meaning |
|---|---|
| `unknown` | Source, destination, salvo or favourite id doesn't exist in this project. |
| `protected` | The destination itself is protected right now (e.g. recording). |
| `occupied` | Every path is in use by other destinations. With `stealable:true`, re-sending with `steal:true` takes it. |
| `unreachable` | No path exists at all, or it needs an empty insert. Stealing won't help. |
| `offline` | A device on the only path is offline. |
| `invalid` | Malformed command. |

`refusal.reason` is the resolver's text and names the blocker where it can
("B Ext LUT insert is empty", "all 8 ATEM 1 returns busy"; HANDOVER §7 Phase 1). Show it
in the log, and on the key where it fits.

`steals` is present only when `stealable` is true: each resource the steal would take,
and the destinations that would lose their picture.

### `notice`

```json
{"type":"notice","kind":"project","message":"Loaded example-3cam"}
```

Informational, for the plugin log.

## 4. Client → server

Every command has `type` and `id`. `surface` is optional on all of them: a stable id for
the physical deck (the plugin sends the Stream Deck device id), so Nexus can tell decks
apart in its log and UI.

### `route`

```json
{"type":"route","id":"7","source":"kx23","looks":["lut:cart"],"destination":"cart.vh.out9","steal":false}
```

- `looks` is the ordered list of transforms, `[]` for the plain feed. The look mode
  `"cam"` is sent as `[]`.
- `steal` defaults to `false`. A surface sends `steal:true` only on a **second press**
  after an `occupied` refusal with `stealable:true` (HANDOVER §3.8).
- Re-sending a route that is already up re-sends every hop. That is deliberate: it is how
  an operator fixes a monitor that someone changed by hand.
- `camera` (integer) may replace `source`: the array camera with that camera number.
  `{"type":"route","id":"8","camera":35,"destination":"cart.vh.out1"}`. An unknown number
  is refused with code `unknown`.
- `await:"confirmed"` asks for a `routed` message once every hop is confirmed from
  readback, or the first one fails. Use it to chain steps ("route, then record") instead
  of a fixed delay. Without it no `routed` is sent.

### `routed` (server → client, only after `await:"confirmed"`)

```json
{"type":"routed","id":"8","routeID":"r-14","ok":true,
 "hops":[{"command":"ATEM 2: Aux 1 <- input 7","confirmed":true,"ms":41},
         {"command":"Smart Videohub 40x40: out 1 <- in 36","confirmed":true,"ms":63}]}
{"type":"routed","id":"9","routeID":"r-15","ok":false,
 "failure":"no readback from atem2 within 500 ms","hops":[...]}
```

Sent only to the client that asked, always after the route's `ack`. `ok:false` means the
destination did not change (the destination hop is last); upstream hops listed as
confirmed may have changed.

### `salvo`

```json
{"type":"salvo","id":"9","salvoID":"all-multis","steal":false}
```

All or nothing: if any route in the salvo is refused, nothing is sent and the ack carries
the first refusal.

### `view`

```json
{"type":"view","id":"10","surface":"A1B2C3","destination":"cart.vh.out9","page":2}
```

Tells Nexus which view (by its destination) and source page a deck is showing. Nexus may
show it in the UI and use it for suggestions. It never changes routing. `page` is 0-based.

### `favorite.bind`

```json
{"type":"favorite.bind","id":"11","slot":0,"routeID":"r-12"}
```

Copies the route currently identified by `routeID` (source, looks, destination) into
favourite `slot` for this project. The ack is `ok:false` with code `unknown` if the
`routeID` is no longer current. Firing a favourite is an ordinary `route` with the
favourite's fields.

### `favorite.clear`

```json
{"type":"favorite.clear","id":"12","slot":0}
```

### `show.live`

```json
{"type":"show.live","id":"14","on":true}
```

Sets or clears "show is live" (§3 `live`). Acked with `ok:true`, also with no project loaded;
`on` that isn't a boolean is `invalid`. Repeating the current value changes nothing. The
operator normally sets it from Nexus's Surface menu (**Show Is Live**); the command lets a
"go live" key do the same. CompanionRouting reads the flag and should not send it.

### `ping`

```json
{"type":"ping","id":"13"}
```

Acked with `ok:true`. Lets a client detect a hung server.

## 5. Destination state and key colours

| State | Meaning | Key colour |
|---|---|---|
| `ok` | Readback matches the route Nexus made. | green |
| `pending` | A route is executing; not every hop is confirmed yet. | green outline, dark fill |
| `drifted` | Readback differs from the last route Nexus made (changed on a panel, in Companion, in another app). `source` shows what's actually there. | amber |
| `broken` | A steal took a resource this destination depended on. | amber |
| `offline` | A device on this destination's path isn't connected. | red |
| `protected` | The destination can't be changed now (recording, `protect: always`). | grey |

A `protect: while_recording` destination is protected while its deck records. Nexus reads
that from the deck's HyperDeck tab (transport status), matched to the project device by
address, else by tab order. A deck with no tab counts as not recording; a deck that goes
offline keeps its last known state.

A key that was just refused flashes red for about 1.5 s, then returns to its state colour.
An `occupied` refusal with `stealable:true` instead arms the key for 4 s: it draws amber
with "Press to steal" and the count of affected destinations. A second press inside the
window sends `steal:true`.

## 6. Slots: how a deck shows any project

Elgato's SDK can't create profiles or place keys at runtime (HANDOVER §3.11), so the
plugin ships fixed profiles of generic **slot** actions and fills them from the snapshot.
Each deck keeps its own small state: active view, source page, look mode, armed steal.
It is not sent anywhere except through `view`.

| Action | Setting | Shows | Press |
|---|---|---|---|
| Destination | `slot` (view index) or none | View `slot`, or the deck's active view if none: label, live source, state colour | Make that view active. With no slot, step to the next view. |
| Source slot | `slot` (0-based) | Source number `page × slotsPerPage + slot` of the active view's sources | `route` that source with the deck's look to the active view's destination |
| Bank | `direction` (`-1` or `+1`) | Page `n / total` | Previous or next page, wrapping |
| Look | none | The deck's look mode | Next look in the active view's `looks` |
| Favourite | `slot` | The bound favourite | Short press fires it. Hold for 1 s binds the active view's current route. |
| Salvo | `slot` (salvo index) | Salvo name, green when every route is `ok` | `salvo` |

A view's sources are the snapshot's `sources` whose `group` is in the view's `groups`,
grouped in the view's group order and in snapshot order within a group.
`slotsPerPage` is the number of distinct source slots on that deck (highest `slot` + 1),
so the MK.2 and XL profiles page by 8 and 16 without configuration.

When the project changes, views, sources and favourites change with it, and every key
redraws. A deck's active view is kept by destination id when the new project has it, and
otherwise resets to the first view. Nothing on the deck needs setting up again.

## 7. Server obligations (Swift, `Sources/Surface/`)

- Run the resolver and executor from Lane A; never write crosspoints itself.
- Mark a destination `pending` for the duration of the executor's salvo and `ok` only on
  readback (500 ms per hop timeout, HANDOVER §7 Phase 3).
- Send a snapshot within 100 ms of any state change, coalescing bursts.
- Keep favourites per project in `~/Library/Application Support/Nexus/favorites.json`.
- Log every command and its ack to the route log (`route-log.jsonl`) with `surface`.

## 8. Mock-only commands

`streamdeck/mock/mock_server.py` also accepts these so tests and a person at a terminal
can drive the cases a real plant produces. Nexus ignores them.

| Command | Effect |
|---|---|
| `{"type":"mock.project","project":"example-3cam"}` | Switch project; a new snapshot follows. |
| `{"type":"mock.record","destination":"hd1.in1","on":true}` | Start or stop recording on a protected sink. |
| `{"type":"mock.drift","destination":"cart.vh.out3","source":"camB"}` | Pretend someone changed the destination by hand. |
| `{"type":"mock.offline","device":"atem1","on":true}` | Take a device offline or bring it back. |
| `{"type":"mock.reset"}` | Clear all routes and state. |
