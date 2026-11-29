/**
 * Pure slot arithmetic: which source, view, favourite or salvo a key shows.
 *
 * No Stream Deck SDK here, so `npm test` can run it under plain Node. Every rule is the
 * one in control-protocol-v2.md §6; if you change one, change the spec.
 */
import { PLAIN_LOOK, type DestinationInfo, type SourceInfo, type Snapshot, type ViewInfo } from "./protocol";

/** What one deck is looking at. Kept per device, in memory. */
export type DeckState = {
	/** Destination id of the active view, so it survives a project switch when it can. */
	viewDestination: string | null;
	page: number;
	look: string;
};

export function newDeckState(): DeckState {
	return { viewDestination: null, page: 0, look: PLAIN_LOOK };
}

export function activeView(snapshot: Snapshot | null, deck: DeckState): ViewInfo | null {
	if (!snapshot || snapshot.views.length === 0) {
		return null;
	}
	return snapshot.views.find((view) => view.destination === deck.viewDestination) ?? snapshot.views[0]!;
}

/** The view's sources: grouped in the view's group order, snapshot order within a group. */
export function viewSources(snapshot: Snapshot | null, view: ViewInfo | null): SourceInfo[] {
	if (!snapshot || !view) {
		return [];
	}
	const out: SourceInfo[] = [];
	for (const group of view.groups) {
		for (const source of snapshot.sources) {
			if (source.group === group) {
				out.push(source);
			}
		}
	}
	return out;
}

/** Highest source-slot index on the deck + 1, or 0 when the deck has no source slots. */
export function slotsPerPage(slots: Iterable<number>): number {
	let max = -1;
	for (const slot of slots) {
		if (Number.isInteger(slot) && slot > max) {
			max = slot;
		}
	}
	return max + 1;
}

export function pageCount(sourceCount: number, perPage: number): number {
	if (perPage <= 0) {
		return 1;
	}
	return Math.max(1, Math.ceil(sourceCount / perPage));
}

/** Wraps in both directions, so Bank − on page 1 goes to the last page. */
export function stepPage(page: number, delta: number, pages: number): number {
	if (pages <= 0) {
		return 0;
	}
	return (((page + delta) % pages) + pages) % pages;
}

export function sourceAt(sources: SourceInfo[], page: number, perPage: number, slot: number): SourceInfo | null {
	if (perPage <= 0 || slot < 0 || slot >= perPage) {
		return null;
	}
	return sources[page * perPage + slot] ?? null;
}

export function destination(snapshot: Snapshot | null, id: string | null | undefined): DestinationInfo | null {
	if (!snapshot || !id) {
		return null;
	}
	return snapshot.destinations.find((candidate) => candidate.id === id) ?? null;
}

/** The deck's look if the view offers it, else the view's first look. */
export function effectiveLook(view: ViewInfo | null, look: string): string {
	const looks = view && view.looks.length > 0 ? view.looks : [PLAIN_LOOK];
	return looks.includes(look) ? look : looks[0]!;
}

export function nextLook(view: ViewInfo | null, look: string): string {
	const looks = view && view.looks.length > 0 ? view.looks : [PLAIN_LOOK];
	const index = looks.indexOf(effectiveLook(view, look));
	return looks[(index + 1) % looks.length]!;
}

export function nextView(snapshot: Snapshot | null, deck: DeckState): ViewInfo | null {
	const current = activeView(snapshot, deck);
	if (!snapshot || !current) {
		return null;
	}
	const index = snapshot.views.indexOf(current);
	return snapshot.views[(index + 1) % snapshot.views.length]!;
}

/**
 * Brings a deck's state in line with a new snapshot: a view that vanished falls back to
 * the first view, and the page is clamped. Returns true if anything changed.
 */
export function reconcile(snapshot: Snapshot | null, deck: DeckState, perPage: number): boolean {
	let changed = false;
	const view = activeView(snapshot, deck);
	const destinationID = view?.destination ?? null;
	if (snapshot && deck.viewDestination !== destinationID) {
		deck.viewDestination = destinationID;
		changed = true;
	}
	const pages = pageCount(viewSources(snapshot, view).length, perPage);
	if (deck.page >= pages) {
		deck.page = pages - 1;
		changed = true;
	}
	const look = effectiveLook(view, deck.look);
	if (look !== deck.look) {
		deck.look = look;
		changed = true;
	}
	return changed;
}

export type Tone = "idle" | "ok" | "pending" | "warn" | "error" | "protected";

/** HANDOVER §7 Phase 4: green confirmed, amber drifted/broken, red refused/offline, grey protected. */
export function toneFor(state: DestinationInfo["state"] | undefined): Tone {
	switch (state) {
		case "ok":
			return "ok";
		case "pending":
			return "pending";
		case "drifted":
		case "broken":
			return "warn";
		case "offline":
			return "error";
		case "protected":
			return "protected";
		default:
			return "idle";
	}
}

/** True when the destination currently carries exactly this source with these looks. */
export function isOn(dest: DestinationInfo | null, source: string, looks: string[]): boolean {
	if (!dest || dest.source !== source) {
		return false;
	}
	return dest.looks.length === looks.length && dest.looks.every((look, index) => look === looks[index]);
}

/** Short display name for a look mode on a key. */
export function lookLabel(look: string): string {
	switch (look) {
		case PLAIN_LOOK:
			return "Cam";
		case "lut:cart":
			return "Int LUT";
		case "lut:dit":
			return "Ext LUT";
		case "downconvert_1080":
			return "1080";
		default:
			return look;
	}
}
