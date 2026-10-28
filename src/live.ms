import { CborValue } from "std/serialize/cbor/types";
import {
	LiveHandler, LiveNotification, LiveSource, LiveSourceKind, Subscription, Surreal, request, startLive,
} from "./client";
import { LiveAction } from "./codec";
import { decodeValue, readRecordId } from "./decode";
import { LiveId, RecordId, Table, uuidValue } from "./ids";
import { SurrealError, decodeFailure } from "./errors";

export struct LiveEvent<T> = match (action: LiveAction) {
	LiveAction.Create => { record: RecordId, value: T },
	LiveAction.Update => { record: RecordId, value: T },
	LiveAction.Delete => { record: RecordId, value: T },
	LiveAction.Killed => {},
};

async function subscribe(db: Surreal, source: LiveSource, handler: LiveHandler): Promise<Result<Subscription, SurrealError>> {
	const subscription = new Subscription("" as LiveId, source, handler);
	const started = await startLive(db, subscription, false);
	if (!started.ok) return Result.err(started.error);
	db.lives.push(subscription);
	return Result.ok(subscription);
}

export async function live(
	this db: Surreal,
	table: Table,
	handler: LiveHandler,
	diff: boolean = false,
): Promise<Result<Subscription, SurrealError>> {
	return await subscribe(db, { kind: LiveSourceKind.Table, table, diff }, handler);
}

export async function liveQuery(
	this db: Surreal,
	sql: string,
	vars: CborValue,
	handler: LiveHandler,
): Promise<Result<Subscription, SurrealError>> {
	return await subscribe(db, { kind: LiveSourceKind.Query, sql, vars }, handler);
}

export function liveEvent<T>(notification: LiveNotification): Result<LiveEvent<T>, SurrealError> {
	if (notification.action == LiveAction.Killed) return Result.ok({ action: LiveAction.Killed });
	const record = readRecordId(notification.record, "record");
	if (!record.ok) return Result.err(decodeFailure(record.error));
	const value = decodeValue<T>(notification.data, null, "result");
	if (!value.ok) return Result.err(decodeFailure(value.error));
	const event: LiveEvent<T> = match (notification.action) {
		LiveAction.Create => ({ action: LiveAction.Create, record: record.value, value: value.value }),
		LiveAction.Update => ({ action: LiveAction.Update, record: record.value, value: value.value }),
		_ => ({ action: LiveAction.Delete, record: record.value, value: value.value }),
	};
	return Result.ok(event);
}

export async function liveRecords<T>(
	this db: Surreal,
	table: Table,
	handler: (event: Result<LiveEvent<T>, SurrealError>) => void,
): Promise<Result<Subscription, SurrealError>> {
	return await db.live(table, (notification: LiveNotification) => handler(liveEvent<T>(notification)));
}

export async function kill(this db: Surreal, subscription: Subscription): Promise<Result<void, SurrealError>> {
	if (!subscription.active) return Result.ok(null);
	subscription.active = false;
	db.lives = db.lives.filter((other: Subscription) => other !== subscription);
	db.subscriptions.delete(subscription.id as string);
	db.killed.add(subscription.id as string);
	const reply = await request(db, "kill", [uuidValue(subscription.id as string)]);
	if (!reply.ok) return Result.err(reply.error);
	return Result.ok(null);
}
