import type { JsonObject } from "@elgato/utils";
import streamDeck, { action, type KeyDownEvent } from "@elgato/streamdeck";

import { bridge } from "../bridge";
import { sourceFace } from "../faces";
import { activeView, effectiveLook, sourceAt, viewSources } from "../model";
import { looksFor } from "../protocol";
import type { KeyFace } from "../render";
import { surfaces } from "../surface";
import { ARMED_MS, REFUSED_MS, SurfaceAction, slotOf } from "./base";

export type SourceSettings = { slot?: number } & JsonObject;

/**
 * Source slot. Nexus's snapshot fills it: source number `page × slotsPerPage + slot` of
 * the active view. Pressing routes that source, with the deck's look, to the active
 * view's destination.
 *
 * Steal is a second press: an `occupied` refusal that Nexus says is stealable arms the
 * key for ARMED_MS, and pressing again inside that window sends `steal: true`.
 */
@action({ UUID: "com.nexus.surface.source" })
export class SourceAction extends SurfaceAction<SourceSettings> {
	protected override appeared(deviceID: string, actionID: string, settings: SourceSettings): void {
		surfaces.setSourceSlot(deviceID, actionID, slotOf(settings));
	}

	protected face(deviceID: string, actionID: string, settings: SourceSettings): KeyFace {
		return sourceFace(
			bridge.snapshot,
			surfaces.deck(deviceID),
			surfaces.perPage(deviceID),
			{ slot: slotOf(settings) ?? undefined },
			surfaces.markOf(actionID)
		);
	}

	override async onKeyDown(ev: KeyDownEvent<SourceSettings>): Promise<void> {
		const snapshot = bridge.snapshot;
		const deviceID = ev.action.device.id;
		const actionID = ev.action.id;
		const deck = surfaces.deck(deviceID);
		const view = activeView(snapshot, deck);
		const slot = slotOf(ev.payload.settings);
		const source = slot === null ? null : sourceAt(viewSources(snapshot, view), deck.page, surfaces.perPage(deviceID), slot);
		if (!view || !source) {
			await ev.action.showAlert();
			return;
		}

		const looks = looksFor(effectiveLook(view, deck.look));
		const mark = surfaces.markOf(actionID);
		const steal =
			mark?.kind === "armed" &&
			mark.route?.source === source.id &&
			mark.route.destination === view.destination &&
			mark.route.looks.join("+") === looks.join("+");

		const result = await bridge.route(source.id, looks, view.destination, steal, deviceID);
		if (result.ok) {
			surfaces.clearMark(actionID);
			return;
		}
		const refusal = result.refusal;
		streamDeck.logger.warn(`Route ${source.id} -> ${view.destination} refused (${refusal.code}): ${refusal.reason}`);
		if (!steal && refusal.code === "occupied" && refusal.stealable) {
			const affected = new Set((refusal.steals ?? []).flatMap((entry) => entry.destinations)).size;
			surfaces.mark(
				actionID,
				{ kind: "armed", text: `Steal? ${affected}`, route: { source: source.id, looks, destination: view.destination } },
				ARMED_MS
			);
			return;
		}
		surfaces.mark(actionID, { kind: "refused", text: shortReason(refusal.code) }, REFUSED_MS);
		await ev.action.showAlert();
	}
}

export function shortReason(code: string): string {
	switch (code) {
		case "protected":
			return "Protected";
		case "occupied":
			return "Busy";
		case "unreachable":
			return "No path";
		case "offline":
			return "Offline";
		default:
			return "Refused";
	}
}
