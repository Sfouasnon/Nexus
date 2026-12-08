import type { JsonObject } from "@elgato/utils";
import { action, type KeyDownEvent } from "@elgato/streamdeck";

import { bridge } from "../bridge";
import { bankFace } from "../faces";
import { stepPage } from "../model";
import type { KeyFace } from "../render";
import { surfaces } from "../surface";
import { SurfaceAction } from "./base";

export type BankSettings = { direction?: number } & JsonObject;

/** Pages the deck's source slots. `direction` is -1 or +1; pages wrap. */
@action({ UUID: "com.nexus.surface.bank" })
export class BankAction extends SurfaceAction<BankSettings> {
	protected face(deviceID: string, _actionID: string, settings: BankSettings): KeyFace {
		return bankFace(bridge.snapshot, surfaces.deck(deviceID), surfaces.pages(deviceID), settings);
	}

	override async onKeyDown(ev: KeyDownEvent<BankSettings>): Promise<void> {
		const deviceID = ev.action.device.id;
		const pages = surfaces.pages(deviceID);
		if (!bridge.snapshot || pages <= 1) {
			await ev.action.showAlert();
			return;
		}
		const delta = (ev.payload.settings.direction ?? 1) < 0 ? -1 : 1;
		surfaces.setPage(deviceID, stepPage(surfaces.deck(deviceID).page, delta, pages));
	}
}
