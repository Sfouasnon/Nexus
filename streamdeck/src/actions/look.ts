import type { JsonObject } from "@elgato/utils";
import { action, type KeyDownEvent } from "@elgato/streamdeck";

import { bridge } from "../bridge";
import { lookFace } from "../faces";
import { activeView, nextLook } from "../model";
import type { KeyFace } from "../render";
import { surfaces } from "../surface";
import { SurfaceAction } from "./base";

/**
 * Look toggle: steps through the active view's look modes (cam / lut:cart / lut:dit).
 * The look applies to the next source press; it doesn't re-route what's already up.
 */
@action({ UUID: "com.nexus.surface.look" })
export class LookAction extends SurfaceAction<JsonObject> {
	protected face(deviceID: string): KeyFace {
		return lookFace(bridge.snapshot, surfaces.deck(deviceID));
	}

	override async onKeyDown(ev: KeyDownEvent<JsonObject>): Promise<void> {
		const deviceID = ev.action.device.id;
		const deck = surfaces.deck(deviceID);
		const view = activeView(bridge.snapshot, deck);
		if (!view || view.looks.length <= 1) {
			await ev.action.showAlert();
			return;
		}
		surfaces.setLook(deviceID, nextLook(view, deck.look));
	}
}
