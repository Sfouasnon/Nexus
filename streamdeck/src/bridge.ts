import { Socket } from "node:net";

import { DEFAULT_PORT, PROTOCOL_VERSION, type Ack, type Refusal, type ServerEvent, type Snapshot } from "./protocol";

type SnapshotListener = (snapshot: Snapshot | null) => void;

export type Logger = {
	debug(message: string): void;
	info(message: string): void;
	warn(message: string): void;
	error(message: string): void;
};

/** What a command came back with. `refusal` is set exactly when `ok` is false. */
export type Result = { ok: true; routeID?: string } | { ok: false; refusal: Refusal };

const silent: Logger = { debug() {}, info() {}, warn() {}, error() {} };

function local(code: string, reason: string): Result {
	return { ok: false, refusal: { code, reason, stealable: false } };
}

/**
 * The plugin's single connection to Nexus (protocol v2, one plant-wide port).
 *
 * One connection is shared by every key and every deck, because the state that matters
 * (what is on each destination) is global to the plant. Nexus is a desktop app that gets
 * quit while the deck stays powered, so this reconnects indefinitely with a bounded
 * backoff and reports "Nexus is not running" instead of surfacing errors on every key.
 *
 * No Stream Deck SDK import, so the integration test can drive it under plain Node.
 */
export class Bridge {
	private static readonly RECONNECT_DELAYS_MS = [500, 1000, 2000, 4000, 8000];
	private static readonly COMMAND_TIMEOUT_MS = 5000;

	private socket: Socket | null = null;
	private buffer = "";
	private attempt = 0;
	private reconnectTimer: NodeJS.Timeout | null = null;
	private shuttingDown = false;
	private nextRequestID = 1;
	private readonly pending = new Map<string, { resolve: (result: Result) => void; timer: NodeJS.Timeout }>();
	private readonly listeners = new Set<SnapshotListener>();

	private _port: number;
	private _host: string;
	private _snapshot: Snapshot | null = null;
	private _connected = false;

	logger: Logger = silent;

	constructor(port = DEFAULT_PORT, host = "127.0.0.1") {
		this._port = port;
		this._host = host;
	}

	get snapshot(): Snapshot | null {
		return this._snapshot;
	}

	get connected(): boolean {
		return this._connected;
	}

	get port(): number {
		return this._port;
	}

	setPort(port: number): void {
		if (!Number.isInteger(port) || port < 1 || port > 65535 || port === this._port) {
			return;
		}
		this._port = port;
		this.disconnect();
		this.connect();
	}

	onSnapshot(listener: SnapshotListener): () => void {
		this.listeners.add(listener);
		listener(this._snapshot);
		return () => this.listeners.delete(listener);
	}

	connect(): void {
		if (this.shuttingDown || this.socket) {
			return;
		}
		this.clearReconnectTimer();

		const socket = new Socket();
		this.socket = socket;
		socket.setNoDelay(true);

		socket.on("connect", () => {
			this.attempt = 0;
			this._connected = true;
			this.logger.info(`Connected to Nexus on ${this._host}:${this._port}`);
		});
		socket.on("data", (chunk) => this.consume(chunk));
		socket.on("error", (error) => {
			// Refused is the normal state while Nexus isn't running.
			this.logger.debug(`Surface connection error: ${error.message}`);
		});
		socket.on("close", () => {
			if (this.socket === socket) {
				this.socket = null;
			}
			this._connected = false;
			this.buffer = "";
			this.failAllPending("Nexus is not running");
			this.publish(null);
			this.scheduleReconnect();
		});

		socket.connect({ host: this._host, port: this._port });
	}

	disconnect(): void {
		this.clearReconnectTimer();
		const socket = this.socket;
		this.socket = null;
		this._connected = false;
		socket?.destroy();
	}

	shutdown(): void {
		this.shuttingDown = true;
		this.disconnect();
	}

	private scheduleReconnect(): void {
		if (this.shuttingDown || this.reconnectTimer) {
			return;
		}
		const index = Math.min(this.attempt, Bridge.RECONNECT_DELAYS_MS.length - 1);
		this.attempt += 1;
		this.reconnectTimer = setTimeout(() => {
			this.reconnectTimer = null;
			this.connect();
		}, Bridge.RECONNECT_DELAYS_MS[index]!);
	}

	private clearReconnectTimer(): void {
		if (this.reconnectTimer) {
			clearTimeout(this.reconnectTimer);
			this.reconnectTimer = null;
		}
	}

	// MARK: - Framing

	private consume(chunk: Buffer): void {
		this.buffer += chunk.toString("utf8");
		let newline = this.buffer.indexOf("\n");
		while (newline >= 0) {
			const line = this.buffer.slice(0, newline);
			this.buffer = this.buffer.slice(newline + 1);
			if (line.trim().length > 0) {
				this.handleLine(line);
			}
			newline = this.buffer.indexOf("\n");
		}
	}

	private handleLine(line: string): void {
		let event: ServerEvent;
		try {
			event = JSON.parse(line) as ServerEvent;
		} catch {
			this.logger.warn("Discarded unparseable frame from Nexus");
			return;
		}

		switch (event.type) {
			case "hello":
				if (event.protocolVersion !== PROTOCOL_VERSION) {
					// Deliberate: guessing at a changed wire format risks routing the
					// wrong picture, which is worse than a deck that visibly does nothing.
					this.logger.error(
						`Nexus speaks surface protocol ${event.protocolVersion}, this plugin speaks ${PROTOCOL_VERSION}. Update whichever is older.`
					);
					this.shutdown();
					this.publish(null);
				}
				break;
			case "snapshot":
				this._snapshot = event.snapshot;
				this.publish(event.snapshot);
				break;
			case "ack":
				this.settle(event);
				break;
			case "notice":
				this.logger.info(`Nexus: ${event.message}`);
				break;
		}
	}

	private settle(ack: Ack): void {
		const entry = this.pending.get(ack.id);
		if (!entry) {
			return;
		}
		this.pending.delete(ack.id);
		clearTimeout(entry.timer);
		entry.resolve(
			ack.ok
				? { ok: true, routeID: ack.routeID }
				: { ok: false, refusal: ack.refusal ?? { code: "unknown", reason: "Refused", stealable: false } }
		);
	}

	private publish(snapshot: Snapshot | null): void {
		if (snapshot === null) {
			this._snapshot = null;
		}
		for (const listener of this.listeners) {
			try {
				listener(snapshot);
			} catch (error) {
				this.logger.error(`Snapshot listener threw: ${String(error)}`);
			}
		}
	}

	// MARK: - Commands

	route(source: string, looks: string[], destination: string, steal = false, surface?: string): Promise<Result> {
		return this.send({ type: "route", source, looks, destination, steal, surface });
	}

	salvo(salvoID: string, steal = false, surface?: string): Promise<Result> {
		return this.send({ type: "salvo", salvoID, steal, surface });
	}

	view(destination: string, page: number, surface?: string): Promise<Result> {
		return this.send({ type: "view", destination, page, surface });
	}

	bindFavorite(slot: number, routeID: string, surface?: string): Promise<Result> {
		return this.send({ type: "favorite.bind", slot, routeID, surface });
	}

	clearFavorite(slot: number, surface?: string): Promise<Result> {
		return this.send({ type: "favorite.clear", slot, surface });
	}

	ping(): Promise<Result> {
		return this.send({ type: "ping" });
	}

	/** For tests and the mock's controls; Nexus ignores `mock.*`. */
	raw(payload: Record<string, unknown>): Promise<Result> {
		return this.send(payload);
	}

	private send(payload: Record<string, unknown>): Promise<Result> {
		const socket = this.socket;
		if (!socket || !this._connected) {
			return Promise.resolve(local("offline", "Nexus is not running"));
		}
		const id = String(this.nextRequestID++);
		return new Promise<Result>((resolve) => {
			const timer = setTimeout(() => {
				this.pending.delete(id);
				resolve(local("offline", "Nexus did not respond"));
			}, Bridge.COMMAND_TIMEOUT_MS);
			this.pending.set(id, { resolve, timer });
			socket.write(`${JSON.stringify({ ...payload, id })}\n`, (error) => {
				if (!error) {
					return;
				}
				const entry = this.pending.get(id);
				if (entry) {
					this.pending.delete(id);
					clearTimeout(entry.timer);
					resolve(local("offline", "Could not reach Nexus"));
				}
			});
		});
	}

	private failAllPending(reason: string): void {
		for (const [, entry] of this.pending) {
			clearTimeout(entry.timer);
			entry.resolve(local("offline", reason));
		}
		this.pending.clear();
	}
}

/** One bridge per plugin process, shared by every action instance. */
export const bridge = new Bridge();
