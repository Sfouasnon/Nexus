import type { JsonObject } from "@elgato/utils";
import streamDeck, { action, type KeyDownEvent } from "@elgato/streamdeck";

import { bridge } from "../bridge";
import { salvoFace } from "../faces";
import type { KeyFace } from "../render";
import { surfaces } from "../surface";
import { ARMED_MS, REFUSED_MS, SurfaceAction, slotOf } from "./base";
import { shortReason } from "./source";

export type SalvoSettings = { slot?: number } & JsonObject;

/**
 * Salvo slot: fires project salvo number `slot`. All or nothing on Nexus's side. Lights
 * green when every route in it is confirmed. Steal works as on a source slot.
 */
@action({ UUID: "com.nexus.surface.salvo" })
export class SalvoAction extends SurfaceAction<SalvoSettings> {
	protected face(_deviceID: string, actionID: string, settings: SalvoSettings): KeyFace {
		return salvoFace(bridge.snapshot, { slot: slotOf(settings) ?? undefined }, surfaces.markOf(actionID));
	}

	override async onKeyDown(ev: KeyDownEvent<SalvoSettings>): Promise<void> {
		const slot = slotOf(ev.payload.settings);
		const salvo = slot === null ? undefined : bridge.snapshot?.salvos[slot];
		if (!salvo) {
			await ev.action.showAlert();
			return;
		}
		const mark = surfaces.markOf(ev.action.id);
		const steal = mark?.kind === "armed" && mark.salvoID === salvo.id;
		const result = await bridge.salvo(salvo.id, steal, ev.action.device.id);
		if (result.ok) {
			surfaces.clearMark(ev.action.id);
			return;
		}
		const refusal = result.refusal;
		streamDeck.logger.warn(`Salvo ${salvo.name} refused (${refusal.code}): ${refusal.reason}`);
		if (!steal && refusal.code === "occupied" && refusal.stealable) {
			const affected = new Set((refusal.steals ?? []).flatMap((entry) => entry.destinations)).size;
			surfaces.mark(ev.action.id, { kind: "armed", text: `Steal? ${affected}`, salvoID: salvo.id }, ARMED_MS);
			return;
		}
		surfaces.mark(ev.action.id, { kind: "refused", text: shortReason(refusal.code) }, REFUSED_MS);
		await ev.action.showAlert();
	}
}
