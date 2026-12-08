import type { JsonObject } from "@elgato/utils";
import streamDeck, { action, type KeyDownEvent } from "@elgato/streamdeck";

import { bridge } from "../bridge";
import { destinationFace } from "../faces";
import { nextView } from "../model";
import type { KeyFace } from "../render";
import { surfaces } from "../surface";
import { SurfaceAction, slotOf } from "./base";

export type DestinationSettings = { slot?: number } & JsonObject;

/**
 * Destination key. With a `slot`, it shows view `slot` and pressing makes that view the
 * deck's active one. With no slot, it shows the active view and pressing steps to the
 * next view. Either way it shows the destination's live source and state colour.
 */
@action({ UUID: "com.nexus.surface.destination" })
export class DestinationAction extends SurfaceAction<DestinationSettings> {
	protected face(deviceID: string, _actionID: string, settings: DestinationSettings): KeyFace {
		return destinationFace(bridge.snapshot, surfaces.deck(deviceID), { slot: slotOf(settings) });
	}

	override async onKeyDown(ev: KeyDownEvent<DestinationSettings>): Promise<void> {
		const snapshot = bridge.snapshot;
		const deviceID = ev.action.device.id;
		const slot = slotOf(ev.payload.settings);
		const view = slot === null ? nextView(snapshot, surfaces.deck(deviceID)) : snapshot?.views[slot];
		if (!view) {
			await ev.action.showAlert();
			streamDeck.logger.warn(slot === null ? "No views in this project" : `No view ${slot + 1} in this project`);
			return;
		}
		surfaces.setView(deviceID, view.destination);
	}
}
