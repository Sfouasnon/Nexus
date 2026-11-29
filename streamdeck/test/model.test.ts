import assert from "node:assert/strict";
import { test } from "node:test";

import {
	activeView,
	effectiveLook,
	isOn,
	newDeckState,
	nextLook,
	nextView,
	pageCount,
	reconcile,
	slotsPerPage,
	sourceAt,
	stepPage,
	toneFor,
	viewSources
} from "../src/model";
import type { Snapshot } from "../src/protocol";

function snapshot(): Snapshot {
	return {
		revision: 1,
		project: { id: "p", label: "P" },
		online: true,
		sources: [
			{ id: "a1", name: "A1", group: "array" },
			{ id: "w1", name: "W1", group: "witcams" },
			{ id: "a2", name: "A2", group: "array" },
			{ id: "m1", name: "M1", group: "multiviews" }
		],
		groups: ["array", "witcams", "multiviews"],
		destinations: [
			{ id: "d1", label: "D1", kind: "monitor", source: "a2", sourceName: "A2", looks: [], state: "ok", routeID: "r-1", reason: null },
			{ id: "d2", label: "D2", kind: "monitor", source: null, sourceName: null, looks: [], state: "ok", routeID: null, reason: null }
		],
		views: [
			{ id: "v1", label: "V1", destination: "d1", groups: ["multiviews", "array"], looks: ["cam"] },
			{ id: "v2", label: "V2", destination: "d2", groups: ["array"], looks: ["cam", "lut:cart", "lut:dit"] }
		],
		favorites: [],
		salvos: []
	};
}

test("view sources follow the view's group order, then snapshot order", () => {
	const snap = snapshot();
	assert.deepEqual(
		viewSources(snap, snap.views[0]!).map((s) => s.id),
		["m1", "a1", "a2"]
	);
});

test("slots per page is the highest slot + 1, ignoring junk", () => {
	assert.equal(slotsPerPage([0, 1, 7, 3]), 8);
	assert.equal(slotsPerPage([]), 0);
	assert.equal(slotsPerPage([NaN, 2.5, 4]), 5);
});

test("paging: count, wrap both ways, slot lookup", () => {
	assert.equal(pageCount(50, 8), 7);
	assert.equal(pageCount(0, 8), 1);
	assert.equal(pageCount(5, 0), 1);
	assert.equal(stepPage(0, -1, 7), 6);
	assert.equal(stepPage(6, 1, 7), 0);
	const sources = snapshot().sources;
	assert.equal(sourceAt(sources, 1, 2, 1)?.id, "m1");
	assert.equal(sourceAt(sources, 1, 2, 2), null);
	assert.equal(sourceAt(sources, 3, 2, 0), null);
});

test("active view defaults to the first, follows the destination, and survives a missing one", () => {
	const snap = snapshot();
	const deck = newDeckState();
	assert.equal(activeView(snap, deck)?.id, "v1");
	deck.viewDestination = "d2";
	assert.equal(activeView(snap, deck)?.id, "v2");
	assert.equal(nextView(snap, deck)?.id, "v1");
	deck.viewDestination = "gone";
	assert.equal(reconcile(snap, deck, 8), true);
	assert.equal(deck.viewDestination, "d1");
});

test("reconcile clamps the page when the project shrinks", () => {
	const snap = snapshot();
	const deck = { viewDestination: "d1", page: 5, look: "cam" };
	reconcile(snap, deck, 2);
	assert.equal(deck.page, 1);
});

test("looks: only what the view offers, cycling", () => {
	const snap = snapshot();
	assert.equal(effectiveLook(snap.views[0]!, "lut:dit"), "cam");
	assert.equal(nextLook(snap.views[1]!, "cam"), "lut:cart");
	assert.equal(nextLook(snap.views[1]!, "lut:dit"), "cam");
	assert.equal(nextLook(null, "cam"), "cam");
});

test("isOn matches source and exact looks", () => {
	const dest = snapshot().destinations[0]!;
	assert.equal(isOn(dest, "a2", []), true);
	assert.equal(isOn(dest, "a2", ["lut:cart"]), false);
	assert.equal(isOn(dest, "a1", []), false);
	assert.equal(isOn(null, "a2", []), false);
});

test("tones follow the spec colours", () => {
	assert.equal(toneFor("ok"), "ok");
	assert.equal(toneFor("drifted"), "warn");
	assert.equal(toneFor("broken"), "warn");
	assert.equal(toneFor("offline"), "error");
	assert.equal(toneFor("protected"), "protected");
	assert.equal(toneFor(undefined), "idle");
});
