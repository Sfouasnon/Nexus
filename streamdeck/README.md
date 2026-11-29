# Nexus — Stream Deck plugin (surface protocol v2)

Routes any Nexus project from a Stream Deck. Moved here from Videohub CNTRL (v1, one
router, hand-built crosspoint keys) and rebuilt around **slots**: generic keys that Nexus
fills from the loaded project, so a new project gives working pages with no key setup.

```
devices ──▶ Nexus (resolver + executor) ──TCP 9993 loopback, protocol v2──▶ this plugin
```

The plugin never names a device port. A key asks for *a source, with a look, at a
destination*; Nexus finds the path, sends it upstream-first and confirms it from readback.
The contract is [`docs/topology/control-protocol-v2.md`](../docs/topology/control-protocol-v2.md).

## Actions

| Action | Shows | Press |
|---|---|---|
| **Destination** | A view's destination and what's on it now | Make that view active. With no view number set: step to the next view. |
| **Source slot** | Source *n* of the active view, on the current page | Route it, with the deck's look, to the active view |
| **Bank ◀ / ▶** | Page *n / total* | Previous / next page of source slots |
| **Look** | Cam / Int LUT / Ext LUT | Next look the view offers |
| **Favourite** | A saved route | Press: fire it. Hold 1 s: save the active view's current route. |
| **Salvo** | One of the project's salvos | Fire it, all or nothing |

Colours: **green** confirmed, green outline pending, **amber** drifted or broken,
**red** refused or offline, **grey** protected (e.g. recording).

**Stealing is a second press.** If every path is in use, the key turns amber and reads
"Steal? N" (N destinations would lose their picture). Press again within 4 s to take it.

Each deck keeps its own active view, page and look, so two decks can work two monitors.

## Bundled profiles

Elgato's SDK can't build profiles at runtime, so the plugin ships two fixed layouts of
slot actions, generated from [`profiles/layouts.json`](profiles/layouts.json):

- **Nexus MK.2** (15 keys): active destination, look, bank ◀ ▶, 2 favourites, 1 salvo,
  8 source slots.
- **Nexus XL** (32 keys): active destination, 4 view keys, look, bank ◀ ▶, 16 source
  slots, 4 favourites, 4 salvos.

Slots per page is counted from the deck (highest source slot + 1), so you can move,
add or remove source slots in Stream Deck and paging follows.

Regenerate after editing the layouts: `npm run profiles`.

> **Unverified on a real Stream Deck.** The `.streamDeckProfile` files are written in the
> v1 export format (`<uuid>.sdProfile/manifest.json`, device models `20GBA9901` MK.2 and
> `20GAT9901` XL). If Stream Deck won't install them, lay the keys out once by hand from
> `layouts.json`, export the profile from Stream Deck, and drop it into
> `com.nexus.surface.sdPlugin/profiles/` under the same name.

## Develop against the mock (no hardware)

The mock serves a real project from `Topology/json` and plans every route with
`Topology/topo.py`, the reference resolver, so refusals and steals are the engine's own.

```bash
cd streamdeck
npm ci
python3 mock/mock_server.py                          # hercules-rebuild on 127.0.0.1:9993
python3 mock/mock_server.py --project example-3cam
```

At the mock's prompt, `help` lists the controls: switch project, start recording on a
HyperDeck, fake drift, take a device offline, route by hand, `status`.

```bash
npm run typecheck
npm test            # unit tests + end-to-end against the mock (needs ../Topology)
npm run build       # rollup → com.nexus.surface.sdPlugin/bin
npm run watch       # build, install into Stream Deck, restart on change (Stream Deck CLI)
```

`npm test` looks for the Topology folder at `../Topology`; set `NEXUS_TOPOLOGY` to point
elsewhere. Without it the end-to-end tests are skipped and say so.

## Layout

| Path | What |
|---|---|
| `src/protocol.ts` | v2 wire types. Moves with the spec. |
| `src/bridge.ts` | The one connection to Nexus: reconnect, framing, acks. No SDK import. |
| `src/model.ts`, `src/faces.ts` | Pure slot arithmetic and key faces. No SDK import; unit-tested. |
| `src/surface.ts` | Per-deck state (view, page, look) and short-lived key marks. |
| `src/actions/` | The six Stream Deck actions. |
| `mock/` | Python mock v2 server and demo salvos. |
| `tools/make_profiles.py` | Builds the bundled profiles. |
| `test/` | `node:test` unit and end-to-end tests. |

The plugin UUID is `com.nexus.surface`, different from v1's `com.videohubcntrl.control`,
so both can be installed during the cut-over.
