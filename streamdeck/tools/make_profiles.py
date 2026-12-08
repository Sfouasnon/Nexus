#!/usr/bin/env python3
"""Build the bundled Stream Deck profiles from profiles/layouts.json.

    python3 tools/make_profiles.py

Writes com.nexus.surface.sdPlugin/profiles/<name>.streamDeckProfile, one per layout.
A .streamDeckProfile is a zip holding one `<uuid>.sdProfile/manifest.json` that maps
"col,row" to an action and its settings. Elgato's SDK can't create profiles at runtime,
which is why every key here is a generic slot that Nexus fills (HANDOVER §3.11).

The UUIDs are fixed (derived from the profile name) so rebuilding gives byte-identical
files and Stream Deck sees an update, not a second profile. Stdlib only.
"""
from __future__ import annotations

import json
import uuid
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PLUGIN = ROOT / "com.nexus.surface.sdPlugin"
PREFIX = "com.nexus.surface."
NAMES = {
    "destination": "Destination", "source": "Source slot", "bank": "Bank",
    "look": "Look", "favorite": "Favourite", "salvo": "Salvo",
}


def manifest_for(name: str, layout: dict) -> dict:
    actions = {}
    for coords, key in sorted(layout["keys"].items()):
        col, row = (int(v) for v in coords.split(","))
        if not (0 <= col < layout["columns"] and 0 <= row < layout["rows"]):
            raise SystemExit(f"{name}: key {coords} is off a {layout['columns']}x{layout['rows']} deck")
        kind = key["action"]
        if kind not in NAMES:
            raise SystemExit(f"{name}: unknown action {kind} at {coords}")
        actions[coords] = {
            "Name": NAMES[kind],
            "Settings": key.get("settings", {}),
            "State": 0,
            "States": [{"ShowTitle": False, "Title": ""}],
            "UUID": PREFIX + kind,
        }
    return {"Actions": actions, "DeviceModel": layout["deviceModel"], "DeviceUUID": "",
            "Name": name, "Version": "1.0"}


def write_profile(name: str, layout: dict, out_dir: Path) -> Path:
    profile_id = str(uuid.uuid5(uuid.NAMESPACE_URL, f"{PREFIX}profile/{name}")).upper()
    body = json.dumps(manifest_for(name, layout), indent=2, sort_keys=True) + "\n"
    out = out_dir / f"{name}.streamDeckProfile"
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        info = zipfile.ZipInfo(f"{profile_id}.sdProfile/manifest.json", date_time=(2026, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(info, body)
    return out


def main():
    layouts = json.loads((ROOT / "profiles" / "layouts.json").read_text())
    out_dir = PLUGIN / "profiles"
    out_dir.mkdir(parents=True, exist_ok=True)
    for name, layout in layouts.items():
        if name.startswith("_"):
            continue
        path = write_profile(name, layout, out_dir)
        print(f"wrote {path.relative_to(ROOT)} ({len(layout['keys'])} keys)")


if __name__ == "__main__":
    main()
