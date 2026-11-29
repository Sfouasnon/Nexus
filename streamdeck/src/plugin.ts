import streamDeck from "@elgato/streamdeck";

import { BankAction } from "./actions/bank";
import { DestinationAction } from "./actions/destination";
import { FavoriteAction } from "./actions/favorite";
import { LookAction } from "./actions/look";
import { SalvoAction } from "./actions/salvo";
import { SourceAction } from "./actions/source";
import { bridge } from "./bridge";
import { DEFAULT_PORT } from "./protocol";

type GlobalSettings = {
	port?: number;
};

bridge.logger = streamDeck.logger;

streamDeck.actions.registerAction(new DestinationAction());
streamDeck.actions.registerAction(new SourceAction());
streamDeck.actions.registerAction(new BankAction());
streamDeck.actions.registerAction(new LookAction());
streamDeck.actions.registerAction(new FavoriteAction());
streamDeck.actions.registerAction(new SalvoAction());

// The port is global: every key and deck talks to the same Nexus.
streamDeck.settings.onDidReceiveGlobalSettings<GlobalSettings>((ev) => {
	bridge.setPort(ev.settings.port ?? DEFAULT_PORT);
});

await streamDeck.connect();
await streamDeck.settings.getGlobalSettings<GlobalSettings>();

bridge.connect();
