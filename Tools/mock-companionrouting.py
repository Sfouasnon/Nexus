#!/usr/bin/env python3
"""Stand-in CompanionRouting for testing Nexus's project loading (board #21).

Speaks the three calls Nexus uses, as CompanionRouting main 953a7a7 (PR #206) answers them
(shapes from Nexus-Space showfile/samples/companionrouting/):

  GET  /api/projects     {projects: [{path, file, name, named, readable, steps, updatedAt, bytes, openAs}], dir}
  GET  /?open=<path>     an HTML page naming the project (CR opens it on Layout)
  GET  /api/nexus/preview?path=  pages of buttons (CR PR #210)
  POST /api/nexus/load   {path, host, port} -> 200 {ok, version, page, backup, ...}
                         409 live, 400 not in folder / bad body, 403 browser Origin,
                         502 {error, step} when told to fail
  GET  /api/deck         {available, running, build: {name, file} | null}   (ShowConsole 4c32a8f)
  POST /api/deck/push-build {path} -> 200 {pushed, phase, running, build}; 400/403/404/500 {error}.
                         Not refused while live (ShowConsole leaves that to Nexus).

Test controls (not part of CR):
  POST /mock/live      {"live": true|false}
  POST /mock/fail      {"step": "connect"|...|null}   next loads answer 502 at that step
  GET  /mock/log       every load request received

Never talks to Companion. Run:  python3 Tools/mock-companionrouting.py --port 18080
"""
import argparse
import json
import os
import tempfile
import time
from html import escape
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

STATE = {"live": False, "fail": None, "loads": [], "deck": None, "pushes": []}


def make_projects(folder):
    projects = []
    for i, name in enumerate(["12 Camera Array", "Azores Demo"]):
        file = name.lower().replace(" ", "-") + ".project.json"
        path = os.path.join(folder, file)
        with open(path, "w") as f:
            json.dump({"name": name, "steps": []}, f)
        projects.append({
            "path": path, "file": file, "name": name, "named": True, "readable": True,
            "steps": i + 1, "updatedAt": int(time.time() * 1000) - i * 3600_000,
            "bytes": os.path.getsize(path), "openAs": None,
        })
    bad = os.path.join(folder, "broken.project.json")
    with open(bad, "w") as f:
        f.write("{not json")
    projects.append({"path": bad, "file": "broken.project.json", "name": "broken", "named": False,
                     "readable": False, "steps": 0, "updatedAt": 0, "bytes": 9, "openAs": None})
    return projects


class Handler(BaseHTTPRequestHandler):
    projects = []
    folder = ""

    def log_message(self, fmt, *args):
        print("mock-cr:", fmt % args, flush=True)

    def reply(self, status, body, ctype="application/json"):
        data = (json.dumps(body) if ctype == "application/json" else body).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return None

    def find(self, path):
        return next((p for p in self.projects if p["path"] == path), None)

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/api/projects":
            return self.reply(200, {"projects": self.projects, "dir": self.folder})
        if url.path == "/api/nexus/preview":
            p = self.find(parse_qs(url.query).get("path", [""])[0])
            if not p or not p["readable"]:
                return self.reply(400, {"error": "not a readable build in the projects folder"})
            colors = {"A": "#F85353", "B": "#8FB0F0", "C": "#F4EC5A"}
            pages = []
            for n in range(1, 4):
                buttons = [{"row": 0, "column": 0, "text": "UP", "color": "#000000", "textColor": "#ffffff"},
                           {"row": 1, "column": 0, "text": f"Page {n}", "color": "#888888", "textColor": "#ffffff"}]
                buttons += [{"row": 0, "column": i + 1, "text": f"{k}\nCams", "color": c, "textColor": "#000000"}
                            for i, (k, c) in enumerate(colors.items())]
                pages.append({"number": n, "name": f"Page {n}", "rows": 4, "columns": 8, "buttons": buttons})
            return self.reply(200, {"name": p["name"], "hardware": ["VideoHub 40x40", "ATEM 1", "ATEM 2"],
                                    "groups": [{"name": k, "color": c} for k, c in colors.items()],
                                    "pages": pages})
        if url.path == "/api/deck":
            d = STATE["deck"]
            return self.reply(200, {"available": True, "running": d is not None,
                                    "build": {"name": d["name"], "file": d["path"]} if d else None})
        if url.path == "/mock/log":
            return self.reply(200, {"loads": STATE["loads"], "pushes": STATE["pushes"]})
        if url.path == "/":
            path = parse_qs(url.query).get("open", [""])[0]
            p = self.find(path)
            if not p:
                return self.reply(404, f"<p>No build at {escape(path)}</p>", "text/html")
            return self.reply(200, f"<h1>Layout: {escape(p['name'])}</h1>", "text/html")
        self.reply(404, {"error": "not found"})

    def do_POST(self):
        url = urlparse(self.path)
        body = self.body()
        if url.path == "/mock/live":
            STATE["live"] = bool((body or {}).get("live"))
            return self.reply(200, {"live": STATE["live"]})
        if url.path == "/mock/fail":
            STATE["fail"] = (body or {}).get("step")
            return self.reply(200, {"fail": STATE["fail"]})
        if url.path == "/api/deck/push-build":
            return self.push(body)
        if url.path != "/api/nexus/load":
            return self.reply(404, {"error": "not found"})
        if self.headers.get("Origin"):
            return self.reply(403, {"error": "requests from web pages are refused"})
        STATE["loads"].append({"body": body, "contentType": self.headers.get("Content-Type")})
        if body is None:
            return self.reply(400, {"error": "bad JSON"})
        path = body.get("path")
        if not path:
            return self.reply(400, {"error": "no path"})
        port = body.get("port", 8000)
        if not isinstance(port, int) or not body.get("host", "127.0.0.1"):
            return self.reply(400, {"error": "bad Companion address"})
        p = self.find(path)
        if not p:
            return self.reply(400, {"error": f"{path} is not a build in the projects folder ({self.folder})"})
        if STATE["live"]:
            return self.reply(409, {"error": "The show is live in Nexus, so the whole setup cannot be sent now.",
                                    "live": True, "held": False, "step": "live"})
        build = {"configId": "mock-" + p["file"], "name": p["name"], "path": p["path"],
                 "open": f"/#/build/mock-{p['file']}/layout"}
        if STATE["fail"]:
            return self.reply(502, {"error": f"could not reach Companion at ws://{body.get('host')}:{port}/trpc",
                                    "step": STATE["fail"], **build})
        return self.reply(200, {"ok": True, "version": "5.0.3", "page": 3,
                                "backup": f"mock before sending {p['name']}.companionconfig",
                                "decks": {"page": 3, "moved": [], "failed": []},
                                "ipads": {"set": [], "failed": [], "unlimited": []}, **build})


    def push(self, body):
        if self.headers.get("Origin"):
            return self.reply(403, {"error": "Requests from web pages are refused."})
        STATE["pushes"].append({"body": body})
        path = (body or {}).get("path")
        if not path:
            return self.reply(400, {"error": "No project was given."})
        p = self.find(path)
        if not p:
            return self.reply(400, {"error": f"That project isn't in the projects folder ({self.folder})."})
        if not os.path.exists(path):
            return self.reply(404, {"error": "That project file is gone."})
        if not p["readable"]:
            return self.reply(500, {"error": "That project file is damaged, so it can't be pushed."})
        changed = STATE["deck"] is None or STATE["deck"]["path"] != path
        STATE["deck"] = p
        return self.reply(200, {"pushed": changed, "phase": "running", "running": True,
                                "build": {"name": p["name"], "file": p["path"]}})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--dir", help="projects folder (default: a new temp dir)")
    args = ap.parse_args()
    folder = args.dir or tempfile.mkdtemp(prefix="cr-mock-")
    os.makedirs(folder, exist_ok=True)
    Handler.folder = folder
    Handler.projects = make_projects(folder)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(f"mock CompanionRouting on http://127.0.0.1:{args.port} (projects in {folder})", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
