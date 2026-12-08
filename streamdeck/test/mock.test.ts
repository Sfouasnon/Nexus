/**
 * Plugin <-> mock v2 server, end to end, with the real Bridge and the real key faces.
 * Needs python3 and a Nexus Topology/ folder (topo.py + json/). Set NEXUS_TOPOLOGY to
 * point at it; defaults to ../Topology next to streamdeck/. Skipped if it isn't there.
 */
import assert from "node:assert/strict";
import { spawn, type ChildProcess } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { after, before, test } from "node:test";

import { Bridge } from "../src/bridge";
import { bankFace, destinationFace, favoriteFace, lookFace, salvoFace, sourceFace } from "../src/faces";
import { activeView, newDeckState, pageCount, slotsPerPage, toneFor, viewSources, type DeckState } from "../src/model";
import type { Snapshot } from "../src/protocol";
import type { KeyFace } from "../src/render";

const ROOT = resolve(__dirname, "..", "..");
const TOPOLOGY = process.env.NEXUS_TOPOLOGY ?? resolve(ROOT, "..", "Topology");
const HAVE_TOPOLOGY = existsSync(resolve(TOPOLOGY, "topo.py")) && existsSync(resolve(TOPOLOGY, "json", "projects"));
const PORT = 20000 + Math.floor(Math.random() * 20000);

type Layout = { columns: number; rows: number; keys: Record<string, { action: string; settings?: Record<string, number> }> };
const LAYOUTS = JSON.parse(readFileSync(resolve(ROOT, "profiles", "layouts.json"), "utf8")) as Record<string, Layout>;

let mock: ChildProcess;
let bridge: Bridge;

async function waitFor(predicate: (snapshot: Snapshot) => boolean, what: string, ms = 3000): Promise<Snapshot> {
	const started = Date.now();
	while (Date.now() - started < ms) {
		const snapshot = bridge.snapshot;
		if (snapshot && predicate(snapshot)) {
			return snapshot;
		}
		await new Promise((done) => setTimeout(done, 20));
	}
	throw new Error(`timed out waiting for ${what}`);
}

function dest(snapshot: Snapshot, id: string) {
	const found = snapshot.destinations.find((candidate) => candidate.id === id);
	assert.ok(found, `no destination ${id}`);
	return found;
}

/** Every key of a bundled profile, as the plugin would draw it. */
function renderLayout(layout: Layout, snapshot: Snapshot, deck: DeckState): Record<string, KeyFace> {
	const perPage = slotsPerPage(
		Object.values(layout.keys)
			.filter((key) => key.action === "source")
			.map((key) => key.settings?.slot ?? -1)
	);
	const pages = pageCount(viewSources(snapshot, activeView(snapshot, deck)).length, perPage);
	const out: Record<string, KeyFace> = {};
	for (const [coords, key] of Object.entries(layout.keys)) {
		const settings = key.settings ?? {};
		switch (key.action) {
			case "destination":
				out[coords] = destinationFace(snapshot, deck, settings);
				break;
			case "source":
				out[coords] = sourceFace(snapshot, deck, perPage, settings, null);
				break;
			case "bank":
				out[coords] = bankFace(snapshot, deck, pages, settings);
				break;
			case "look":
				out[coords] = lookFace(snapshot, deck);
				break;
			case "favorite":
				out[coords] = favoriteFace(snapshot, settings, null);
				break;
			case "salvo":
				out[coords] = salvoFace(snapshot, settings, null);
				break;
			default:
				throw new Error(`unknown action ${key.action}`);
		}
	}
	return out;
}

const skip = HAVE_TOPOLOGY ? false : `no Topology at ${TOPOLOGY} (set NEXUS_TOPOLOGY)`;

before(async () => {
	if (!HAVE_TOPOLOGY) {
		return;
	}
	mock = spawn(
		"python3",
		[resolve(ROOT, "mock", "mock_server.py"), "--topology", TOPOLOGY, "--port", String(PORT), "--no-terminal", "--hop-ms", "40"],
		{ stdio: ["ignore", "pipe", "inherit"] }
	);
	await new Promise<void>((ready, fail) => {
		mock.stdout!.on("data", (chunk: Buffer) => chunk.toString().includes("serving") && ready());
		mock.on("exit", (code) => fail(new Error(`mock exited ${code}`)));
	});
	bridge = new Bridge(PORT);
	bridge.connect();
	await waitFor(() => true, "first snapshot");
});

after(() => {
	bridge?.shutdown();
	mock?.kill();
});

test("hello and snapshot: hercules-rebuild at 42 cameras", { skip }, async () => {
	const snapshot = await waitFor((s) => s.project.id === "hercules-rebuild", "hercules");
	assert.equal(snapshot.sources.filter((s) => s.group === "array").length, 42);
	assert.deepEqual(
		snapshot.views.map((v) => v.label),
		["Smart Cart", "Add'l 1", "Add'l 2"]
	);
	const mk2 = renderLayout(LAYOUTS["Nexus MK.2"]!, snapshot, newDeckState());
	assert.equal(mk2["0,0"]!.secondary, "Smart Cart"); // views keep project-file order
	assert.equal(mk2["0,1"]!.primary, "AA Cam");
	assert.equal(mk2["2,2"]!.primary, "BD Cam"); // slot 7 = camera 8
	assert.equal(mk2["3,0"]!.secondary, "1 / 7"); // 53 sources (42 cams, 4 witcams, 4 multis, 3 feeds) / 8 slots
	const xl = renderLayout(LAYOUTS["Nexus XL"]!, snapshot, newDeckState());
	assert.equal(xl["7,0"]!.secondary, "1 / 4"); // 53 / 16
	assert.equal(xl["0,0"]!.highlight, false);
	assert.equal(xl["1,0"]!.highlight, true); // view 1 is the active one
});

test("route goes pending, then ok from readback, and the slot turns green", { skip }, async () => {
	const result = await bridge.route("kx01", [], "cart.vh.out8");
	assert.equal(result.ok, true);
	assert.match((result as { routeID?: string }).routeID ?? "", /^r-\d+$/);
	await waitFor((s) => dest(s, "cart.vh.out8").state === "ok" && dest(s, "cart.vh.out8").source === "kx01", "confirm");
	const face = sourceFace(bridge.snapshot, { ...newDeckState(), viewDestination: "cart.vh.out8" }, 8, { slot: 0 }, null);
	assert.equal(face.tone, "ok");
	const again = await bridge.route("kx01", [], "cart.vh.out8");
	assert.equal(again.ok, true, "a second press re-sends the same route");
});

test("8 ATEM 1 returns busy: refused as stealable, steal on second press marks the victim broken", { skip }, async () => {
	await bridge.raw({ type: "mock.reset" });
	const monitors = ["cart.vh.out1", "cart.vh.out2", "cart.vh.out3", "cart.vh.out4", "cart.vh.out5", "cart.vh.out6", "cart.vh.out7", "cart.vh.out8"];
	for (const [index, monitor] of monitors.entries()) {
		const result = await bridge.route(`kx0${index + 1}`, [], monitor);
		assert.equal(result.ok, true, `kx0${index + 1} -> ${monitor}`);
	}
	const refused = await bridge.route("kx09", [], "cart.vh.out9");
	assert.equal(refused.ok, false);
	if (refused.ok) return;
	assert.equal(refused.refusal.code, "occupied");
	assert.equal(refused.refusal.stealable, true);
	const victims = refused.refusal.steals!.flatMap((s) => s.destinations);
	assert.equal(victims.length, 1);

	const stolen = await bridge.route("kx09", [], "cart.vh.out9", true);
	assert.equal(stolen.ok, true);
	const snapshot = await waitFor((s) => dest(s, victims[0]!).state === "broken", "victim broken");
	assert.equal(toneFor(dest(snapshot, victims[0]!).state), "warn", "broken draws amber");
});

test("recording protects the HyperDeck", { skip }, async () => {
	await bridge.raw({ type: "mock.record", destination: "hd1.in1", on: true });
	const result = await bridge.route("kx05", [], "hd1.in1");
	assert.equal(result.ok, false);
	if (!result.ok) assert.equal(result.refusal.code, "protected");
	await waitFor((s) => dest(s, "hd1.in1").state === "protected", "protected state");
	await bridge.raw({ type: "mock.record", destination: "hd1.in1", on: false });
});

test("drift shows what is really there, amber", { skip }, async () => {
	await bridge.raw({ type: "mock.reset" });
	await bridge.route("kx02", [], "cart.vh.out9");
	await bridge.raw({ type: "mock.drift", destination: "cart.vh.out9", source: "wit1" });
	const snapshot = await waitFor((s) => dest(s, "cart.vh.out9").state === "drifted", "drift");
	assert.equal(dest(snapshot, "cart.vh.out9").sourceName, "Witcam 1");
	const deck = { viewDestination: "cart.vh.out9", page: 0, look: "cam" };
	assert.equal(destinationFace(snapshot, deck, {}).tone, "warn");
});

test("offline device: refused, and its destinations draw red", { skip }, async () => {
	await bridge.raw({ type: "mock.reset" });
	await bridge.route("kx03", [], "cart.vh.out2");
	await waitFor((s) => dest(s, "cart.vh.out2").state === "ok", "route up");
	await bridge.raw({ type: "mock.offline", device: "atem1", on: true });
	const snapshot = await waitFor((s) => dest(s, "cart.vh.out2").state === "offline", "offline");
	assert.equal(destinationFace(snapshot, { viewDestination: "cart.vh.out2", page: 0, look: "cam" }, {}).tone, "error");
	const result = await bridge.route("kx04", [], "cart.vh.out8");
	assert.equal(result.ok, false);
	if (!result.ok) assert.equal(result.refusal.code, "offline");
	await bridge.raw({ type: "mock.offline", device: "atem1", on: false });
});

test("favourite: bind the live route, then fire it", { skip }, async () => {
	await bridge.raw({ type: "mock.reset" });
	await bridge.route("wit2", [], "cart.vh.out8");
	const snapshot = await waitFor((s) => dest(s, "cart.vh.out8").routeID !== null, "routeID");
	const bound = await bridge.bindFavorite(1, dest(snapshot, "cart.vh.out8").routeID!);
	assert.equal(bound.ok, true);
	const withFav = await waitFor((s) => s.favorites.some((f) => f.slot === 1), "favourite");
	assert.equal(favoriteFace(withFav, { slot: 1 }, null).primary, "Witcam 2");
	const stale = await bridge.bindFavorite(2, "r-nope");
	assert.equal(stale.ok, false);
	await bridge.route("kx07", [], "cart.vh.out8");
	const fav = withFav.favorites.find((f) => f.slot === 1)!;
	assert.equal((await bridge.route(fav.route.source, fav.route.looks, fav.route.destination)).ok, true);
	await waitFor((s) => dest(s, "cart.vh.out8").source === "wit2" && dest(s, "cart.vh.out8").state === "ok", "favourite fired");
});

test("salvo: all routes confirmed lights the key", { skip }, async () => {
	await bridge.raw({ type: "mock.reset" });
	assert.equal((await bridge.salvo("multis-up")).ok, true);
	const snapshot = await waitFor((s) => ["cart.vh.out1", "cart.vh.out2"].every((d) => dest(s, d).state === "ok" && dest(s, d).source !== null), "salvo up");
	assert.equal(salvoFace(snapshot, { slot: 0 }, null).tone, "ok");
	const missing = await bridge.salvo("nope");
	assert.equal(missing.ok, false);
});

test("switching project to example-3cam redraws every slot with no deck setup", { skip }, async () => {
	await bridge.raw({ type: "mock.reset" });
	const before = await waitFor((s) => s.project.id === "hercules-rebuild", "hercules");
	const deck = newDeckState();
	const mk2Before = renderLayout(LAYOUTS["Nexus MK.2"]!, before, deck);
	const xlBefore = renderLayout(LAYOUTS["Nexus XL"]!, before, newDeckState());

	assert.equal((await bridge.raw({ type: "mock.project", project: "example-3cam" })).ok, true);
	const after3 = await waitFor((s) => s.project.id === "example-3cam", "example-3cam");
	const mk2After = renderLayout(LAYOUTS["Nexus MK.2"]!, after3, deck);

	assert.equal(mk2After["0,0"]!.secondary, "TV Logic 1");
	assert.deepEqual(
		["0,1", "1,1", "2,1", "3,1"].map((k) => mk2After[k]!.primary),
		["A Cam", "B Cam", "C Cam", ""]
	);
	assert.equal(mk2After["3,0"]!.secondary, "1 / 1");

	const xl = renderLayout(LAYOUTS["Nexus XL"]!, after3, newDeckState());
	assert.equal(xl["1,0"]!.secondary, "TV Logic 1");
	assert.equal(xl["2,0"]!.secondary, "Top Left");
	assert.equal(xl["3,0"]!.unavailable, true, "example-3cam has 2 views; view 3's key goes dim");

	const changed = (a: Record<string, KeyFace>, b: Record<string, KeyFace>) =>
		Object.keys(a).filter((k) => JSON.stringify(a[k]) !== JSON.stringify(b[k]));
	const mk2Changed = changed(mk2Before, mk2After);
	const xlChanged = changed(xlBefore, xl);
	// Everything that shows project content changes; only keys whose face is identical
	// in both projects (look "Cam", unbound favourites) stay put.
	for (const [coords, key] of Object.entries(LAYOUTS["Nexus MK.2"]!.keys)) {
		if (key.action === "source" || key.action === "destination" || key.action === "salvo") {
			assert.ok(mk2Changed.includes(coords), `MK.2 ${coords} (${key.action}) should change`);
		}
	}
	for (const [coords, key] of Object.entries(LAYOUTS["Nexus XL"]!.keys)) {
		if ((key.action === "source" || key.action === "destination") && coords !== "4,0") {
			assert.ok(xlChanged.includes(coords), `XL ${coords} (${key.action}) should change`);
		}
	}
});

test("example-3cam looks: Ext LUT for A; B can only get it by stealing the one DIT box; Int LUT + 1080 chain", { skip }, async () => {
	await waitFor((s) => s.project.id === "example-3cam", "example-3cam");
	const a = await bridge.route("camA", ["lut:dit"], "cart.vh.out4");
	assert.equal(a.ok, true);
	const b = await bridge.route("camB", ["lut:dit"], "cart.vh.out5");
	assert.equal(b.ok, false);
	if (!b.ok) {
		assert.equal(b.refusal.code, "occupied");
		assert.equal(b.refusal.stealable, true);
		assert.ok(b.refusal.steals!.some((steal) => steal.destinations.includes("cart.vh.out4")));
	}
	const chain = await bridge.route("camA", ["lut:cart", "downconvert_1080"], "cart.vh.out1");
	assert.equal(chain.ok, true);
	const snapshot = await waitFor((s) => dest(s, "cart.vh.out1").state === "ok" && dest(s, "cart.vh.out1").source === "camA", "chain up");
	assert.deepEqual(dest(snapshot, "cart.vh.out1").looks, ["lut:cart", "downconvert_1080"]);
	const deck = { viewDestination: "cart.vh.out3", page: 0, look: "lut:dit" };
	assert.equal(lookFace(snapshot, deck).primary, "Ext LUT");
});

test("show file revision and show is live", { skip }, async () => {
	let snapshot = await waitFor((s) => s.project.id !== "", "project");
	assert.match(snapshot.project.fileRevision ?? "", /^sha256:[0-9a-f]{16}$/);
	assert.equal(snapshot.live, false);
	assert.equal(snapshot.liveSince, null);
	assert.equal((await bridge.raw({ type: "show.live", on: true })).ok, true);
	snapshot = await waitFor((s) => s.live === true, "live");
	assert.match(snapshot.liveSince ?? "", /^\d{4}-\d\d-\d\dT/);
	const bad = await bridge.raw({ type: "show.live", on: "yes" });
	if (!bad.ok) assert.equal(bad.refusal.code, "invalid");
	else assert.fail("show.live with a string must be refused");
	assert.equal((await bridge.raw({ type: "show.live", on: false })).ok, true);
	await waitFor((s) => s.live === false && s.liveSince === null, "not live");
});

test("bad commands are refused, not crashed on", { skip }, async () => {
	const bad = await bridge.raw({ type: "route", source: 5 });
	assert.equal(bad.ok, false);
	if (!bad.ok) assert.equal(bad.refusal.code, "invalid");
	const unknown = await bridge.route("nope", [], "cart.vh.out1");
	if (!unknown.ok) assert.equal(unknown.refusal.code, "unknown");
	assert.equal((await bridge.ping()).ok, true);
});
