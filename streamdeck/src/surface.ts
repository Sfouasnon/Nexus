import { bridge } from "./bridge";
import { newDeckState, pageCount, reconcile, slotsPerPage, viewSources, activeView, type DeckState } from "./model";
import type { RouteRequest } from "./protocol";

/** A short-lived overlay on one key: a refusal flash, or an armed steal. */
export type Mark =
	| { kind: "refused"; text: string }
	| { kind: "armed"; text: string; route?: RouteRequest; salvoID?: string };

type Listener = () => void;

/**
 * Per-deck state and the key registry the slot actions share.
 *
 * Every deck has its own active view, page and look, so two decks on one Mac can work two
 * monitors at once. That state lives only here, in memory: Nexus hears about it through
 * `view`, but it never drives routing (control-protocol-v2.md §4).
 */
class Surfaces {
	private readonly decks = new Map<string, DeckState>();
	/** device id -> (action id -> source slot index). Drives slots-per-page. */
	private readonly sourceSlots = new Map<string, Map<string, number>>();
	private readonly marks = new Map<string, { mark: Mark; timer: NodeJS.Timeout }>();
	private readonly listeners = new Set<Listener>();
	private lastReported = new Map<string, string>();

	constructor() {
		bridge.onSnapshot(() => {
			for (const [deviceID, deck] of this.decks) {
				if (reconcile(bridge.snapshot, deck, this.perPage(deviceID))) {
					this.report(deviceID);
				}
			}
			this.changed();
		});
	}

	onChange(listener: Listener): () => void {
		this.listeners.add(listener);
		return () => this.listeners.delete(listener);
	}

	deck(deviceID: string): DeckState {
		let deck = this.decks.get(deviceID);
		if (!deck) {
			deck = newDeckState();
			reconcile(bridge.snapshot, deck, this.perPage(deviceID));
			this.decks.set(deviceID, deck);
		}
		return deck;
	}

	perPage(deviceID: string): number {
		return slotsPerPage(this.sourceSlots.get(deviceID)?.values() ?? []);
	}

	pages(deviceID: string): number {
		const deck = this.deck(deviceID);
		return pageCount(viewSources(bridge.snapshot, activeView(bridge.snapshot, deck)).length, this.perPage(deviceID));
	}

	/** Registers (or with `slot` null, forgets) a source-slot key on a deck. */
	setSourceSlot(deviceID: string, actionID: string, slot: number | null): void {
		let slots = this.sourceSlots.get(deviceID);
		if (!slots) {
			slots = new Map();
			this.sourceSlots.set(deviceID, slots);
		}
		const before = slotsPerPage(slots.values());
		if (slot === null) {
			slots.delete(actionID);
		} else {
			slots.set(actionID, slot);
		}
		if (slotsPerPage(slots.values()) !== before) {
			reconcile(bridge.snapshot, this.deck(deviceID), this.perPage(deviceID));
			this.changed();
		}
	}

	setView(deviceID: string, destination: string): void {
		const deck = this.deck(deviceID);
		if (deck.viewDestination !== destination) {
			deck.viewDestination = destination;
			deck.page = 0;
		}
		reconcile(bridge.snapshot, deck, this.perPage(deviceID));
		this.report(deviceID);
		this.changed();
	}

	setPage(deviceID: string, page: number): void {
		this.deck(deviceID).page = page;
		this.report(deviceID);
		this.changed();
	}

	setLook(deviceID: string, look: string): void {
		this.deck(deviceID).look = look;
		this.changed();
	}

	mark(actionID: string, mark: Mark, ms: number): void {
		this.clearMark(actionID, false);
		const timer = setTimeout(() => this.clearMark(actionID), ms);
		this.marks.set(actionID, { mark, timer });
		this.changed();
	}

	markOf(actionID: string): Mark | null {
		return this.marks.get(actionID)?.mark ?? null;
	}

	clearMark(actionID: string, notify = true): void {
		const entry = this.marks.get(actionID);
		if (!entry) {
			return;
		}
		clearTimeout(entry.timer);
		this.marks.delete(actionID);
		if (notify) {
			this.changed();
		}
	}

	forget(actionID: string): void {
		this.clearMark(actionID, false);
		for (const slots of this.sourceSlots.values()) {
			slots.delete(actionID);
		}
	}

	/** Tells Nexus what the deck shows. Deduplicated: only real changes go out. */
	private report(deviceID: string): void {
		const deck = this.deck(deviceID);
		if (!deck.viewDestination || !bridge.connected) {
			return;
		}
		const key = `${deck.viewDestination}#${deck.page}`;
		if (this.lastReported.get(deviceID) === key) {
			return;
		}
		this.lastReported.set(deviceID, key);
		void bridge.view(deck.viewDestination, deck.page, deviceID);
	}

	changed(): void {
		for (const listener of this.listeners) {
			listener();
		}
	}
}

export const surfaces = new Surfaces();
