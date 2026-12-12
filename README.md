# Nexus

A native macOS working surface combining the ATEM CNTRL and Videohub CNTRL prototypes in one window. Requires macOS 14 or later and the Blackmagic ATEM Software Control runtime/Developer SDK installed at the original prototype's standard location.

## Use

Build with `./Tools/build.sh`, then open `build/Nexus.app`.

- **ATEM:** add as many independent switcher tabs as needed. Each tab has its own address, connection, editable name, and Switcher, Audio, Camera / Color, Labels, Media, and ATEM-managed HyperDeck pages.
- **Videohub:** add as many independent router tabs as needed. Each keeps its own address, discovery, connection, settings, and editable name while retaining the existing source → destination → TAKE workflow, routing, macros, and customizations.
- **HyperDeck:** add standalone recorders by IP address. Each tab is HyperDeck CNTRL's deck screen (`Sources/HyperDeck/Kit` is a copy of its HyperDeckKit, see `Sources/HyperDeck/Kit/SYNC.md`): live transport, timecode, slot, format, clips, play, stop, record, jog, shuttle, record lock and the deck's video standard.
- **Video Standard:** the button beside Add Hardware (or Nexus ▸ Video Standard…) sets one format and frame rate on every ATEM and HyperDeck tab. Pick a standard (only those every connected ATEM supports are offered), review each device's current → new standard, then confirm; Cancel is the default because outputs drop while devices re-sync. Nexus refuses while Show Is Live is on, any deck is recording or playing, or an ATEM doesn't support the standard. Offline tabs are skipped. ATEMs switch first and are confirmed by read-back, then each deck gets `configuration: default standard:` (confirmed by read-back) and loads that standard's clips. Recording always follows the ATEM feed. The Videohub is format-agnostic and isn't touched. A Stream Deck v2 project can name its standard with a top-level `standard: 2160p23.98` line; the sheet then starts on it and flags a mismatch.
- **CompanionRouting Projects:** the Projects button (or Nexus ▸ CompanionRouting Projects…) lists the projects CompanionRouting has saved (`GET /api/projects`) and links the open show (the Stream Deck v2 project, else `default`) to one. Nexus keeps only the path, in `~/Library/Application Support/Nexus/companion-links.json`, never a copy of the file. **Open in CompanionRouting** (the default) opens `http://127.0.0.1:8080/?open=<path>` so the tech checks the Layout page and presses Send everything there. **Load as is…** asks once, then calls `POST /api/nexus/load {path, host, port}`: CompanionRouting saves Companion's current setup and sends the whole project to Companion with no review (Put back what was there in CompanionRouting undoes it). Load as is is refused while Show Is Live is on, here and by CompanionRouting (409). Routers, ATEMs and HyperDecks aren't touched. Addresses default to CompanionRouting on `127.0.0.1:8080` and Companion on `127.0.0.1:8000` (the same Mac); change them under Addresses… in the sheet (`nexus.companionRouting.url`, `nexus.companion.address`). `Tools/mock-companionrouting.py` is a stand-in CompanionRouting for testing; `Tools/test-projects.sh` runs the tests against it.
- **Add Hardware:** use the menu at the right of the hardware tabs to add an ATEM, Videohub, or standalone HyperDeck. The complete device inventory and names persist across app launches.
- **Remove Hardware:** select a device, click the trash button beside Add Hardware, and confirm. Nexus disconnects it and deletes that device's saved connection settings.
- **Demo:** run `build/Nexus.app/Contents/MacOS/Nexus --demo` to explore synthetic ATEM and Videohub hardware without transmitting hardware commands.

The shared window does not disconnect hardware when navigating away. Closing the last window quits the app and disconnects sessions. Camera control retains the original isolated helper process and starts only when explicitly requested.

## Scope

Nexus does not impose a fixed device count. Practical limits depend on the Mac, network, and attached hardware. All existing limitations of the prototypes' hardware implementations still apply. Live hardware must be used to validate actual routing, switching, recording, and device-specific capabilities.

Nexus stores its own preferences and router customization/salvo data; it does not automatically migrate existing prototype settings. Multiple router tabs share the customization and salvo stores keyed by router identity, preventing concurrent file writers from overwriting each other. If enabling Stream Deck control on several routers, use a unique control API port for each (new slots default to separate ports).

## Implementation

`Sources/ATEM` and `Sources/Videohub` are local source snapshots of the working prototypes. The original project folders are unchanged. `NexusBridge` hosts the existing AppKit panels and directs them to the actual Nexus window; `NexusApp.swift` owns long-lived sessions and the SwiftUI tab shell. No child control applications are launched.

The build produces a signed app for the current Mac architecture. It bundles the camera helper and uses the installed Blackmagic SDK dispatch implementation. This is a development build, not a notarized distribution.

## Development checks

Capture a no-hardware preview with:

```
build/Nexus.app/Contents/MacOS/Nexus --demo --capture-ui build/atem-preview.png
build/Nexus.app/Contents/MacOS/Nexus --demo --preview-tab primary --capture-ui build/videohub-preview.png
build/Nexus.app/Contents/MacOS/Nexus --demo --preview-tab hyperdeck --capture-ui build/hyperdeck-preview.png
build/Nexus.app/Contents/MacOS/Nexus --demo --preview-standard --capture-ui build/standard-preview.png
```

Video standard logic tests (no hardware): `./Tools/test-standard.sh`.

These commands launch the native UI, capture it after initialization, then quit. They do not verify communication with physical hardware.

Verified on this Mac: app build, code signature and bundle metadata; native demo rendering; adding multiple ATEM, Videohub, and standalone HyperDeck tabs; independent ATEM state across tab switches; per-ATEM page selection; embedded Audio, Camera / Color, Labels, Media and ATEM-managed HyperDeck panels; Videohub search retained across hardware switches; Router Settings sheet; standalone HyperDeck controls and status rendering. No physical hardware commands were tested.
