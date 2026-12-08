/**
 * Surface control protocol v2. The contract is docs/topology/control-protocol-v2.md;
 * this file, streamdeck/mock/mock_server.py and Nexus's Sources/Surface must agree with
 * it. `PROTOCOL_VERSION` makes a mismatch fail at connect instead of at the crosspoint.
 */
export const PROTOCOL_VERSION = 2;
export const DEFAULT_PORT = 9993;

export type DestinationState = "ok" | "pending" | "drifted" | "broken" | "offline" | "protected";

export type SourceInfo = {
	id: string;
	name: string;
	group: string;
};

export type DestinationInfo = {
	id: string;
	label: string;
	kind: string;
	source: string | null;
	sourceName: string | null;
	looks: string[];
	state: DestinationState;
	routeID: string | null;
	reason: string | null;
};

export type ViewInfo = {
	id: string;
	label: string;
	destination: string;
	groups: string[];
	/** Look modes in toggle order. "cam" means no transform. */
	looks: string[];
};

export type RouteRequest = {
	source: string;
	looks: string[];
	destination: string;
};

export type FavoriteInfo = {
	slot: number;
	label: string;
	route: RouteRequest;
};

export type SalvoInfo = {
	id: string;
	name: string;
	routes: RouteRequest[];
};

export type Snapshot = {
	revision: number;
	/** fileRevision: opaque id of the loaded show file's bytes; null with no project. */
	project: { id: string; label: string; fileRevision?: string | null };
	online: boolean;
	/** "Show is live": CompanionRouting must not regenerate buttons. Optional for older servers. */
	live?: boolean;
	liveSince?: string | null;
	sources: SourceInfo[];
	groups: string[];
	destinations: DestinationInfo[];
	views: ViewInfo[];
	favorites: FavoriteInfo[];
	salvos: SalvoInfo[];
};

export type RefusalCode = "unknown" | "protected" | "occupied" | "unreachable" | "offline" | "invalid";

export type Steal = {
	resource: string;
	destinations: string[];
	labels: string[];
};

export type Refusal = {
	code: RefusalCode | string;
	reason: string;
	stealable: boolean;
	steals?: Steal[];
};

export type Ack = {
	type: "ack";
	id: string;
	ok: boolean;
	routeID?: string;
	refusal?: Refusal;
};

export type ServerEvent =
	| { type: "hello"; protocolVersion: number; app: string; appVersion: string }
	| { type: "snapshot"; snapshot: Snapshot }
	| Ack
	| { type: "notice"; kind: string; message: string };

/** The look mode a deck sends as an empty `looks` list. */
export const PLAIN_LOOK = "cam";

export function looksFor(mode: string | undefined): string[] {
	return !mode || mode === PLAIN_LOOK ? [] : [mode];
}
