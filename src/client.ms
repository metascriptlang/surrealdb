import { close as closeFd } from "std/net";
import {
	connect as connectSocket, ConnectOptions as SocketOptions, WsClient, WsCloseCode, WsMessageKind, WsState,
	closeSync as closeSocket, recv, sendBinarySync,
} from "std/core/websocket";
import { CborKind, CborValue } from "std/serialize/cbor/types";
import { cborBool, cborText, cborTextMap } from "std/serialize/cbor/builder";
import { LiveId, Table, tableValue } from "./ids";
import { IncomingKind, LiveAction, encodeRequest, liveIdOf, parseIncoming, statementResults } from "./codec";
import { ErrorKind, SurrealError, protocolFailure, toString as errorText } from "./errors";

@include("runtime/io/engine.h");
extern function msIoEngineCancelFd_ms(fd: int32): void;

export enum ConnectionState {
	Connecting,
	Restoring,
	Open,
	Reconnecting,
	Closed,
}

export interface ClientOptions {
	requestTimeoutMs: int32;
	keepaliveMs: int32;
	reconnect: boolean;
	backoffInitialMs: int32;
	backoffMaxMs: int32;
	onWarning: (message: string) => void;
	onState: (state: ConnectionState) => void;
}

export function clientOptions(): ClientOptions {
	return {
		requestTimeoutMs: 10000,
		keepaliveMs: 15000,
		reconnect: true,
		backoffInitialMs: 100,
		backoffMaxMs: 5000,
		onWarning: (message: string) => { console.error(`surreal: ${message}`); },
		onState: (state: ConnectionState) => {},
	};
}

export enum AccessLevel {
	Root,
	Namespace,
	Database,
	Record,
}

export struct Credentials = match (level: AccessLevel) {
	AccessLevel.Root => { username: string, password: string },
	AccessLevel.Namespace => { namespace: string, username: string, password: string },
	AccessLevel.Database => { namespace: string, database: string, username: string, password: string },
	AccessLevel.Record => { namespace: string, database: string, access: string, variables: CborValue },
};

export enum LiveSourceKind {
	Table,
	Query,
}

export struct LiveSource = match (kind: LiveSourceKind) {
	LiveSourceKind.Table => { table: Table, diff: boolean },
	LiveSourceKind.Query => { sql: string, vars: CborValue },
};

export struct LiveNotification {
	action: LiveAction;
	record: CborValue;
	data: CborValue;
}

export type LiveHandler = (notification: LiveNotification) => void;

export class Subscription {
	id: LiveId;
	source: LiveSource;
	handler: LiveHandler;
	active: boolean = true;
	constructor(id: LiveId, source: LiveSource, handler: LiveHandler) {
		this.id = id;
		this.source = source;
		this.handler = handler;
	}
}

type Settle = (reply: Result<CborValue, SurrealError>) => void;

struct Pending {
	method: string;
	settle: Settle;
	deadline: number;
}

struct Delivery {
	subscription: Subscription;
	notification: LiveNotification;
}

class SocketLease {
	fd: int32 = -1;
}

function onDestroy(this lease: SocketLease): void {
	if (lease.fd >= 0) closeFd(lease.fd);
}

export class Surreal {
	url: string;
	options: ClientOptions;
	state: ConnectionState = ConnectionState.Connecting;
	socket: WsClient | null = null;
	lease: SocketLease = new SocketLease();
	generation: int64 = 0;
	nextId: int64 = 1;
	pending: Map<int64, Pending> = new Map<int64, Pending>();
	lastFrameAt: number = 0;
	credentials: Credentials | null = null;
	token: string | null = null;
	namespace: string | null = null;
	database: string | null = null;
	params: Map<string, CborValue> = new Map<string, CborValue>();
	subscriptions: Map<string, Subscription> = new Map<string, Subscription>();
	lives: Subscription[] = [];
	killed: Set<string> = new Set<string>();
	timedOut: Set<int64> = new Set<int64>();
	deliveries: Delivery[] = [];
	drainQueued: boolean = false;
	readyWaiters: ((ready: Result<void, SurrealError>) => void)[] = [];
	sweepTimer: number = -1;
	keepaliveTimer: number = -1;
	constructor(url: string, options: ClientOptions) {
		this.url = url;
		this.options = options;
	}
}

function setState(client: Surreal, state: ConnectionState): void {
	if (client.state == state) return;
	client.state = state;
	client.options.onState(state);
	if (state != ConnectionState.Open && state != ConnectionState.Closed) return;
	const waiters = client.readyWaiters;
	client.readyWaiters = [];
	const outcome: Result<void, SurrealError> = state == ConnectionState.Open
		? Result.ok(null)
		: Result.err({ kind: ErrorKind.Closed });
	for (const waiter of waiters) waiter(outcome);
}

async function openSocket(client: Surreal): Promise<Result<WsClient, SurrealError>> {
	const options: SocketOptions = { subprotocols: ["cbor"], extraHeaders: [], recvSendTimeoutMs: 0 };
	const opened = await connectSocket(client.url, options);
	if (!opened.ok) return Result.err({ kind: ErrorKind.Connection, message: opened.error.message });
	const socket = opened.value;
	if (socket.subprotocol != "cbor") {
		closeSocket(socket, WsCloseCode.UnsupportedData as int32, "");
		return Result.err({
			kind: ErrorKind.Connection,
			message: `server did not accept the cbor subprotocol (got '${socket.subprotocol}')`,
		});
	}
	return Result.ok(socket);
}

function attach(client: Surreal, socket: WsClient): void {
	client.generation += 1;
	client.socket = socket;
	client.lease.fd = socket.fd;
	client.lastFrameAt = Date.now();
	readLoop(client, socket, client.generation);
}

async function readLoop(client: Surreal, socket: WsClient, generation: int64): Promise<void> {
	while (client.generation == generation) {
		const message = await socket.recv();
		if (client.generation != generation) return;
		if (!message.ok) {
			lost(client, generation, message.error.message, true);
			return;
		}
		client.lastFrameAt = Date.now();
		const frame = message.value;
		if (frame.kind == WsMessageKind.Close) {
			lost(client, generation, "the server closed the connection", true);
			return;
		}
		if (frame.kind != WsMessageKind.Binary) {
			client.options.onWarning("ignored a non-binary frame");
			continue;
		}
		dispatch(client, frame.data);
	}
}

function dispatch(client: Surreal, bytes: uint8[]): void {
	const parsed = parseIncoming(bytes);
	if (!parsed.ok) {
		client.options.onWarning(errorText(parsed.error));
		return;
	}
	const incoming = parsed.value;
	match (incoming.kind) {
		IncomingKind.Reply => settle(client, incoming.id, Result.ok(incoming.result)),
		IncomingKind.Failure => {
			const waiting = client.pending.get(incoming.id);
			const method = waiting == null ? "?" : waiting.method;
			settle(client, incoming.id, Result.err({
				kind: ErrorKind.Rpc, method, code: incoming.code, message: incoming.message,
			}));
		},
		IncomingKind.Notification => {
			const subscription = client.subscriptions.get(incoming.live as string);
			if (subscription == null && incoming.action == LiveAction.Killed && client.killed.delete(incoming.live as string)) {
				return;
			}
			if (subscription == null) {
				client.options.onWarning(`${incoming.action.toString()} notification for unknown live query ${incoming.live as string}`);
				return;
			}
			client.deliveries.push({
				subscription,
				notification: { action: incoming.action, record: incoming.record, data: incoming.data },
			});
			if (!client.drainQueued) {
				client.drainQueued = true;
				setTimeout(() => drainDeliveries(client), 0);
			}
		},
	}
}

function settle(client: Surreal, id: int64, reply: Result<CborValue, SurrealError>): void {
	const waiting = client.pending.get(id);
	if (waiting == null) {
		if (client.timedOut.delete(id)) return;
		client.options.onWarning(`reply for unknown request ${id}`);
		return;
	}
	client.pending.delete(id);
	waiting.settle(reply);
}

function drainDeliveries(client: Surreal): void {
	client.drainQueued = false;
	const batch = client.deliveries;
	client.deliveries = [];
	for (const delivery of batch) {
		if (delivery.subscription.active) delivery.subscription.handler(delivery.notification);
	}
}

function failPending(client: Surreal, failure: (method: string) => SurrealError): void {
	client.timedOut = new Set<int64>();
	const waiting = client.pending;
	client.pending = new Map<int64, Pending>();
	for (const entry of waiting.values()) entry.settle(Result.err(failure(entry.method)));
}

function releaseSocket(client: Surreal, readerPending: boolean): void {
	const socket = client.socket;
	client.socket = null;
	client.lease.fd = -1;
	if (socket == null || socket.state == WsState.Closed || !readerPending) return;
	msIoEngineCancelFd_ms(socket.fd);
}

function lost(client: Surreal, generation: int64, reason: string, fromReader: boolean): void {
	if (client.generation != generation || client.state == ConnectionState.Closed) return;
	client.generation += 1;
	releaseSocket(client, !fromReader);
	failPending(client, (method: string) => ({ kind: ErrorKind.Disconnected, method }));
	if (!client.options.reconnect) {
		finish(client);
		return;
	}
	client.options.onWarning(`connection lost (${reason}); reconnecting`);
	setState(client, ConnectionState.Reconnecting);
	reconnectLoop(client, client.generation);
}

function sleep(ms: int32): Promise<void> {
	return new Promise<void>((resolve) => {
		setTimeout(() => resolve(), ms);
	});
}

async function reconnectLoop(client: Surreal, generation: int64): Promise<void> {
	let delay = client.options.backoffInitialMs;
	while (client.generation == generation && client.state == ConnectionState.Reconnecting) {
		await sleep(delay);
		if (client.generation != generation || client.state != ConnectionState.Reconnecting) return;
		delay = Math.min(delay * 2, client.options.backoffMaxMs) as int32;
		const opened = await openSocket(client);
		if (client.state != ConnectionState.Reconnecting) {
			if (opened.ok) closeSocket(opened.value, WsCloseCode.Normal as int32, "");
			return;
		}
		if (!opened.ok) {
			client.options.onWarning(`reconnect failed: ${errorText(opened.error)}`);
			continue;
		}
		attach(client, opened.value);
		setState(client, ConnectionState.Restoring);
		const restored = await restore(client);
		if (client.state != ConnectionState.Restoring) return;
		if (restored.ok) {
			setState(client, ConnectionState.Open);
			return;
		}
		client.options.onWarning(`session restore failed: ${errorText(restored.error)}`);
		client.generation += 1;
		generation = client.generation;
		releaseSocket(client, true);
		failPending(client, (method: string) => ({ kind: ErrorKind.Disconnected, method }));
		setState(client, ConnectionState.Reconnecting);
	}
}

async function restore(client: Surreal): Promise<Result<void, SurrealError>> {
	const credentials = client.credentials;
	const token = client.token;
	if (credentials != null) {
		const signed = await request(client, "signin", [credentialsValue(credentials)], true);
		if (!signed.ok) return Result.err(signed.error);
	} else if (token != null) {
		const authed = await request(client, "authenticate", [cborText(token)], true);
		if (!authed.ok) return Result.err(authed.error);
	}
	const namespace = client.namespace;
	const database = client.database;
	if (namespace != null || database != null) {
		const used = await request(client, "use", [optionalText(namespace), optionalText(database)], true);
		if (!used.ok) return Result.err(used.error);
	}
	for (const name of client.params.keys()) {
		const value = client.params.get(name);
		if (value == null) continue;
		const set = await request(client, "let", [cborText(name), value], true);
		if (!set.ok) return Result.err(set.error);
	}
	client.subscriptions = new Map<string, Subscription>();
	client.killed = new Set<string>();
	for (const subscription of client.lives) {
		const started = await startLive(client, subscription, true);
		if (!started.ok) return Result.err(started.error);
	}
	return Result.ok(null);
}

function optionalText(text: string | null): CborValue {
	return text == null ? { kind: CborKind.Null } : cborText(text);
}

export function credentialsValue(credentials: Credentials): CborValue {
	return match (credentials.level) {
		AccessLevel.Root => cborTextMap(
			["user", "pass"],
			[cborText(credentials.username), cborText(credentials.password)],
		),
		AccessLevel.Namespace => cborTextMap(
			["NS", "user", "pass"],
			[cborText(credentials.namespace), cborText(credentials.username), cborText(credentials.password)],
		),
		AccessLevel.Database => cborTextMap(
			["NS", "DB", "user", "pass"],
			[
				cborText(credentials.namespace), cborText(credentials.database),
				cborText(credentials.username), cborText(credentials.password),
			],
		),
		AccessLevel.Record => recordCredentials(credentials.namespace, credentials.database, credentials.access, credentials.variables),
	};
}

function recordCredentials(namespace: string, database: string, access: string, variables: CborValue): CborValue {
	const keys: CborValue[] = [cborText("NS"), cborText("DB"), cborText("AC")];
	const values: CborValue[] = [cborText(namespace), cborText(database), cborText(access)];
	if (variables.kind == CborKind.Map) {
		for (let i: int32 = 0; i < variables.keys.length; i += 1) {
			keys.push(variables.keys[i]);
			values.push(variables.values[i]);
		}
	}
	return { kind: CborKind.Map, keys, values };
}

export function startLive(
	client: Surreal,
	subscription: Subscription,
	restoring: boolean,
): Promise<Result<void, SurrealError>> {
	return new Promise<Result<void, SurrealError>>((resolve) => {
		const source = subscription.source;
		const register = (reply: Result<CborValue, SurrealError>) => {
			const id = liveIdFromReply(source, reply);
			if (!id.ok) {
				resolve(Result.err(id.error));
				return;
			}
			subscription.id = id.value;
			client.subscriptions.set(id.value as string, subscription);
			resolve(Result.ok(null));
		};
		match (source.kind) {
			LiveSourceKind.Table => send(
				client, "live", [tableValue(source.table), cborBool(source.diff)], restoring, register,
			),
			LiveSourceKind.Query => send(client, "query", [cborText(source.sql), source.vars], restoring, register),
		}
	});
}

function liveIdFromReply(source: LiveSource, reply: Result<CborValue, SurrealError>): Result<LiveId, SurrealError> {
	if (!reply.ok) return Result.err(reply.error);
	let value = reply.value;
	if (source.kind == LiveSourceKind.Query) {
		const statements = statementResults(value);
		if (!statements.ok) return Result.err(statements.error);
		if (statements.value.length != 1) {
			return Result.err(protocolFailure("a live query must be exactly one LIVE SELECT statement"));
		}
		value = statements.value[0];
	}
	const id = liveIdOf(value);
	if (id == null) return Result.err(protocolFailure("live query did not return a uuid"));
	return Result.ok(id);
}

export function request(
	client: Surreal,
	method: string,
	params: CborValue[],
	restoring: boolean = false,
): Promise<Result<CborValue, SurrealError>> {
	return new Promise<Result<CborValue, SurrealError>>((resolve) => {
		send(client, method, params, restoring, resolve);
	});
}

function send(client: Surreal, method: string, params: CborValue[], restoring: boolean, settle: Settle): void {
	const usable = client.state == ConnectionState.Open ||
		(restoring && client.state == ConnectionState.Restoring);
	const socket = client.socket;
	if (!usable || socket == null) {
		// Parked at ~/metascript/.inbox/compiler/2026-10-28-result-ok-of-a-struct-is-not-assignable-to-a-nullable-result.md: the typed local carries the variant union.
		const failure: SurrealError = client.state == ConnectionState.Closed
			? { kind: ErrorKind.Closed }
			: { kind: ErrorKind.Disconnected, method };
		settle(Result.err(failure));
		return;
	}
	const id = client.nextId;
	client.nextId += 1;
	client.pending.set(id, { method, settle, deadline: Date.now() + client.options.requestTimeoutMs });
	// Parked at ~/metascript/.inbox/compiler/2026-10-28-io-engine-holds-one-request-per-fd.md: an async send drops the reader's recv.
	const sent = socket.sendBinarySync(encodeRequest(id, method, params));
	if (!sent.ok) {
		client.pending.delete(id);
		settle(Result.err({ kind: ErrorKind.Disconnected, method }));
		lost(client, client.generation, sent.error.message, false);
	}
}

function sweep(client: Surreal): void {
	if (client.pending.size == 0) return;
	const now = Date.now();
	const expired: int64[] = [];
	for (const id of client.pending.keys()) {
		const waiting = client.pending.get(id);
		if (waiting != null && waiting.deadline <= now) expired.push(id);
	}
	for (const id of expired) {
		const waiting = client.pending.get(id);
		if (waiting == null) continue;
		client.pending.delete(id);
		client.timedOut.add(id);
		waiting.settle(Result.err({
			kind: ErrorKind.Timeout, method: waiting.method, afterMs: client.options.requestTimeoutMs,
		}));
	}
}

async function keepalive(client: Surreal): Promise<void> {
	if (client.state != ConnectionState.Open) return;
	if (Date.now() - client.lastFrameAt < client.options.keepaliveMs) return;
	const generation = client.generation;
	const pong = await request(client, "ping", []);
	if (pong.ok || client.generation != generation) return;
	if (pong.error.kind == ErrorKind.Timeout) {
		lost(client, generation, "keepalive ping timed out", false);
	}
}

function startTimers(client: Surreal): void {
	const resolution = Math.max(10, Math.min(250, client.options.requestTimeoutMs / 10));
	client.sweepTimer = setInterval(() => sweep(client), resolution);
	const interval = Math.max(100, client.options.keepaliveMs / 2);
	client.keepaliveTimer = setInterval(() => { keepalive(client); }, interval);
}

function finish(client: Surreal): void {
	if (client.sweepTimer >= 0) clearInterval(client.sweepTimer);
	if (client.keepaliveTimer >= 0) clearInterval(client.keepaliveTimer);
	client.sweepTimer = -1;
	client.keepaliveTimer = -1;
	failPending(client, (method: string) => ({ kind: ErrorKind.Closed }));
	for (const subscription of client.lives) subscription.active = false;
	client.lives = [];
	client.subscriptions = new Map<string, Subscription>();
	setState(client, ConnectionState.Closed);
}

export async function connect(
	url: string,
	options: ClientOptions = clientOptions(),
): Promise<Result<Surreal, SurrealError>> {
	const client = new Surreal(url, options);
	const opened = await openSocket(client);
	if (!opened.ok) return Result.err(opened.error);
	attach(client, opened.value);
	startTimers(client);
	setState(client, ConnectionState.Open);
	return Result.ok(client);
}

export function close(this client: Surreal): void {
	if (client.state == ConnectionState.Closed) return;
	client.generation += 1;
	releaseSocket(client, true);
	finish(client);
}

export function ready(this client: Surreal): Promise<Result<void, SurrealError>> {
	return new Promise<Result<void, SurrealError>>((resolve) => {
		if (client.state == ConnectionState.Open) resolve(Result.ok(null));
		else if (client.state == ConnectionState.Closed) resolve(Result.err({ kind: ErrorKind.Closed }));
		else client.readyWaiters.push(resolve);
	});
}

function keysOf(value: CborValue): string {
	if (value.kind != CborKind.Map) return "";
	const names: string[] = [];
	for (const key of value.keys) names.push(key.kind == CborKind.Text ? key.textVal : "?");
	return names.join(",");
}

test "each access level signs in with the server's field names" {
	assert keysOf(credentialsValue({ level: AccessLevel.Root, username: "u", password: "p" })) == "user,pass";
	assert keysOf(credentialsValue({ level: AccessLevel.Namespace, namespace: "n", username: "u", password: "p" })) ==
		"NS,user,pass";
	assert keysOf(credentialsValue({
		level: AccessLevel.Database, namespace: "n", database: "d", username: "u", password: "p",
	})) == "NS,DB,user,pass";
	assert keysOf(credentialsValue({
		level: AccessLevel.Record, namespace: "n", database: "d", access: "a",
		variables: cborTextMap(["email"], [cborText("e")]),
	})) == "NS,DB,AC,email";
}
