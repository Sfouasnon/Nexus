import type { JsonObject } from "@elgato/utils";
import streamDeck, {
	SingletonAction,
	type DidReceiveSettingsEvent,
	type SendToPluginEvent,
	type KeyAction,
	type WillAppearEvent,
	type WillDisappearEvent
} from "@elgato/streamdeck";

import { bridge } from "../bridge";
import type { KeyFace } from "../render";
import { renderKey } from "../render";
import { surfaces } from "../surface";

/**
 * Shared plumbing for every slot action: keep each visible key's settings, redraw on
 * any snapshot or deck change, and skip `setImage` when the face didn't change (a
 * snapshot touches 32 keys on an XL; most of them stay the same).
 */
export abstract class SurfaceAction<T extends JsonObject> extends SingletonAction<T> {
	protected readonly settingsByAction = new Map<string, T>();
	private readonly drawn = new Map<string, string>();

	constructor() {
		super();
		surfaces.onChange(() => void this.redrawAll());
	}

	/** The key's face, from the snapshot and the deck's state. */
	protected abstract face(deviceID: string, actionID: string, settings: T): KeyFace;

	/** Hook for subclasses that register with the deck (source slots). */
	protected appeared(_deviceID: string, _actionID: string, _settings: T): void {}

	override async onWillAppear(ev: WillAppearEvent<T>): Promise<void> {
		if (!ev.action.isKey()) {
			return;
		}
		this.settingsByAction.set(ev.action.id, ev.payload.settings);
		this.drawn.delete(ev.action.id);
		this.appeared(ev.action.device.id, ev.action.id, ev.payload.settings);
		await this.draw(ev.action);
	}

	override onWillDisappear(ev: WillDisappearEvent<T>): void {
		this.settingsByAction.delete(ev.action.id);
		this.drawn.delete(ev.action.id);
		surfaces.forget(ev.action.id);
	}

	override async onDidReceiveSettings(ev: DidReceiveSettingsEvent<T>): Promise<void> {
		if (!ev.action.isKey()) {
			return;
		}
		this.settingsByAction.set(ev.action.id, ev.payload.settings);
		this.appeared(ev.action.device.id, ev.action.id, ev.payload.settings);
		await this.draw(ev.action);
	}

	/** The property inspector asks for a summary so it can name views, salvos and favourites. */
	override async onSendToPlugin(ev: SendToPluginEvent<JsonObject, T>): Promise<void> {
		if ((ev.payload as { request?: string })?.request !== "snapshot") {
			return;
		}
		const snapshot = bridge.snapshot;
		await streamDeck.ui.sendToPropertyInspector({
			event: "summary",
			connected: bridge.connected,
			project: snapshot ? `${snapshot.project.label}` : null,
			views: snapshot?.views.map((view) => view.label) ?? [],
			salvos: snapshot?.salvos.map((salvo) => salvo.name) ?? [],
			favorites: snapshot
				? Array.from({ length: Math.max(0, ...snapshot.favorites.map((fav) => fav.slot + 1)) }, (_, slot) =>
						snapshot.favorites.find((fav) => fav.slot === slot)?.label ?? null
					)
				: []
		});
	}

	protected settings(actionID: string): T {
		return this.settingsByAction.get(actionID) ?? ({} as T);
	}

	protected async redrawAll(): Promise<void> {
		for (const visible of this.actions) {
			if (visible.isKey()) {
				await this.draw(visible);
			}
		}
	}

	protected async draw(target: KeyAction<T>): Promise<void> {
		const image = renderKey(this.face(target.device.id, target.id, this.settings(target.id)));
		if (this.drawn.get(target.id) === image) {
			return;
		}
		this.drawn.set(target.id, image);
		await target.setImage(image);
	}
}

/** Reads a non-negative integer slot from hand-editable settings. */
export function slotOf(settings: { slot?: unknown } | undefined): number | null {
	const slot = settings?.slot;
	return typeof slot === "number" && Number.isInteger(slot) && slot >= 0 ? slot : null;
}

/** How long a refusal flashes red, and how long a steal stays armed (spec §5). */
export const REFUSED_MS = 1500;
export const ARMED_MS = 4000;
