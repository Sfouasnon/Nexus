/**
 * What every slot key draws, as a pure function of the snapshot and the deck's state.
 * No SDK here, so the tests can render a whole profile against the mock server.
 */
import {
	activeView,
	destination,
	effectiveLook,
	isOn,
	lookLabel,
	sourceAt,
	toneFor,
	viewSources,
	type DeckState
} from "./model";
import { looksFor, type Snapshot } from "./protocol";
import type { KeyFace } from "./render";
import type { Mark } from "./surface";

export type DestinationSettings = { slot?: number | null };
export type SlotSettings = { slot?: number };
export type BankSettings = { direction?: number };

export const NOT_RUNNING: KeyFace = { primary: "Nexus", secondary: "not running", tone: "idle", unavailable: true };

function validSlot(slot: unknown): number | null {
	return typeof slot === "number" && Number.isInteger(slot) && slot >= 0 ? slot : null;
}

function overlay(face: KeyFace, mark: Mark | null): KeyFace {
	if (!mark) {
		return face;
	}
	return mark.kind === "refused"
		? { ...face, tone: "error", secondary: mark.text, highlight: false }
		: { ...face, tone: "warn", secondary: mark.text, highlight: true };
}

export function destinationFace(snapshot: Snapshot | null, deck: DeckState, settings: DestinationSettings): KeyFace {
	if (!snapshot) {
		return NOT_RUNNING;
	}
	const slot = validSlot(settings.slot);
	const active = activeView(snapshot, deck);
	const view = slot === null ? active : (snapshot.views[slot] ?? null);
	if (!view) {
		return { primary: slot === null ? "No views" : `View ${slot + 1}`, tone: "idle", unavailable: true };
	}
	const dest = destination(snapshot, view.destination);
	const index = snapshot.views.indexOf(view);
	const badge =
		dest && dest.looks.length > 0
			? dest.looks.map(lookLabel).join("+")
			: slot === null && snapshot.views.length > 1
				? `${index + 1}/${snapshot.views.length}`
				: undefined;
	return {
		primary: dest?.sourceName ?? "—",
		secondary: view.label,
		badge,
		tone: dest?.source ? toneFor(dest.state) : dest?.state === "protected" || dest?.state === "offline" ? toneFor(dest.state) : "idle",
		highlight: slot !== null && view === active
	};
}

export function sourceFace(
	snapshot: Snapshot | null,
	deck: DeckState,
	perPage: number,
	settings: SlotSettings,
	mark: Mark | null
): KeyFace {
	if (!snapshot) {
		return NOT_RUNNING;
	}
	const slot = validSlot(settings.slot);
	const view = activeView(snapshot, deck);
	const source = slot === null ? null : sourceAt(viewSources(snapshot, view), deck.page, perPage, slot);
	if (!view || !source) {
		return { primary: "", tone: "idle", blank: true };
	}
	const dest = destination(snapshot, view.destination);
	const look = effectiveLook(view, deck.look);
	const looks = looksFor(look);
	const on = isOn(dest, source.id, looks);
	const base: KeyFace = {
		primary: source.name,
		badge: looks.length > 0 ? lookLabel(look) : undefined,
		tone: on ? toneFor(dest?.state) : dest?.state === "protected" ? "protected" : "idle"
	};
	return overlay(base, mark);
}

export function bankFace(snapshot: Snapshot | null, deck: DeckState, pages: number, settings: BankSettings): KeyFace {
	if (!snapshot) {
		return NOT_RUNNING;
	}
	const back = (settings.direction ?? 1) < 0;
	return {
		primary: back ? "◀ Bank" : "Bank ▶",
		secondary: `${deck.page + 1} / ${pages}`,
		tone: "idle",
		unavailable: pages <= 1
	};
}

export function lookFace(snapshot: Snapshot | null, deck: DeckState): KeyFace {
	if (!snapshot) {
		return NOT_RUNNING;
	}
	const view = activeView(snapshot, deck);
	const look = effectiveLook(view, deck.look);
	const count = view?.looks.length ?? 1;
	return {
		primary: lookLabel(look),
		secondary: "Look",
		tone: "idle",
		highlight: looksFor(look).length > 0,
		unavailable: count <= 1
	};
}

export function favoriteFace(snapshot: Snapshot | null, settings: SlotSettings, mark: Mark | null): KeyFace {
	if (!snapshot) {
		return NOT_RUNNING;
	}
	const slot = validSlot(settings.slot);
	const favorite = slot === null ? undefined : snapshot.favorites.find((candidate) => candidate.slot === slot);
	if (!favorite) {
		return overlay({ primary: `Fav ${(slot ?? 0) + 1}`, secondary: "hold to save", tone: "idle" }, mark);
	}
	const dest = destination(snapshot, favorite.route.destination);
	const source = snapshot.sources.find((candidate) => candidate.id === favorite.route.source);
	const on = isOn(dest, favorite.route.source, favorite.route.looks);
	return overlay(
		{
			primary: source?.name ?? favorite.route.source,
			secondary: dest?.label ?? favorite.route.destination,
			badge: favorite.route.looks.length > 0 ? favorite.route.looks.map(lookLabel).join("+") : undefined,
			tone: on ? toneFor(dest?.state) : "idle"
		},
		mark
	);
}

export function salvoFace(snapshot: Snapshot | null, settings: SlotSettings, mark: Mark | null): KeyFace {
	if (!snapshot) {
		return NOT_RUNNING;
	}
	const slot = validSlot(settings.slot);
	const salvo = slot === null ? undefined : snapshot.salvos[slot];
	if (!salvo) {
		return { primary: `Salvo ${(slot ?? 0) + 1}`, tone: "idle", unavailable: true };
	}
	const states = salvo.routes.map((route) => {
		const dest = destination(snapshot, route.destination);
		return isOn(dest, route.source, route.looks) ? toneFor(dest?.state) : "idle";
	});
	const tone = states.every((state) => state === "ok")
		? "ok"
		: states.every((state) => state === "ok" || state === "pending")
			? "pending"
			: states.some((state) => state === "warn")
				? "warn"
				: "idle";
	return overlay({ primary: salvo.name, secondary: "Salvo", badge: `${salvo.routes.length}`, tone }, mark);
}
