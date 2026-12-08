import type { JsonObject } from "@elgato/utils";
import streamDeck, { action, type KeyDownEvent, type KeyUpEvent } from "@elgato/streamdeck";

import { bridge } from "../bridge";
import { favoriteFace } from "../faces";
import { activeView, destination } from "../model";
import type { KeyFace } from "../render";
import { surfaces } from "../surface";
import { REFUSED_MS, SurfaceAction, slotOf } from "./base";
import { shortReason } from "./source";

export type FavoriteSettings = { slot?: number } & JsonObject;

/** Hold this long to save the active view's current route into the slot. */
export const HOLD_MS = 1000;

/**
 * Favourite slot. A short press fires the bound route; holding for HOLD_MS binds the
 * route currently on the deck's active view (`favorite.bind`). Favourites live in Nexus,
 * per project, so switching project shows that project's favourites.
 */
@action({ UUID: "com.nexus.surface.favorite" })
export class FavoriteAction extends SurfaceAction<FavoriteSettings> {
	private readonly holds = new Map<string, NodeJS.Timeout>();

	protected face(_deviceID: string, actionID: string, settings: FavoriteSettings): KeyFace {
		return favoriteFace(bridge.snapshot, { slot: slotOf(settings) ?? undefined }, surfaces.markOf(actionID));
	}

	override onKeyDown(ev: KeyDownEvent<FavoriteSettings>): void {
		const actionID = ev.action.id;
		clearTimeout(this.holds.get(actionID));
		this.holds.set(
			actionID,
			setTimeout(() => {
				this.holds.delete(actionID);
				void this.bind(ev);
			}, HOLD_MS)
		);
	}

	override async onKeyUp(ev: KeyUpEvent<FavoriteSettings>): Promise<void> {
		const timer = this.holds.get(ev.action.id);
		if (!timer) {
			return; // the hold already fired a bind
		}
		clearTimeout(timer);
		this.holds.delete(ev.action.id);

		const slot = slotOf(ev.payload.settings);
		const favorite = slot === null ? undefined : bridge.snapshot?.favorites.find((candidate) => candidate.slot === slot);
		if (!favorite) {
			await ev.action.showAlert();
			return;
		}
		const { source, looks, destination: dest } = favorite.route;
		const result = await bridge.route(source, looks, dest, false, ev.action.device.id);
		if (!result.ok) {
			streamDeck.logger.warn(`Favourite ${slot! + 1} refused (${result.refusal.code}): ${result.refusal.reason}`);
			surfaces.mark(ev.action.id, { kind: "refused", text: shortReason(result.refusal.code) }, REFUSED_MS);
			await ev.action.showAlert();
		}
	}

	private async bind(ev: KeyDownEvent<FavoriteSettings>): Promise<void> {
		const slot = slotOf(ev.payload.settings);
		const snapshot = bridge.snapshot;
		const view = activeView(snapshot, surfaces.deck(ev.action.device.id));
		const routeID = destination(snapshot, view?.destination)?.routeID;
		if (slot === null || !routeID) {
			await ev.action.showAlert();
			return;
		}
		const result = await bridge.bindFavorite(slot, routeID, ev.action.device.id);
		if (result.ok) {
			await ev.action.showOk();
		} else {
			streamDeck.logger.warn(`Favourite bind refused: ${result.refusal.reason}`);
			await ev.action.showAlert();
		}
	}
}
