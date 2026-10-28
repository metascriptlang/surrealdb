import { CborKind, CborValue } from "std/serialize/cbor/types";
import { cborArray, cborText, cborTextMap } from "std/serialize/cbor/builder";
import { Surreal, request } from "./client";
import { statementResults } from "./codec";
import { decodeList, decodeValue, isNone, recordIdField } from "./decode";
import { encodeRecord, encodeRecords } from "./encode";
import { RecordId, Table, recordIdValue, tableValue } from "./ids";
import { SurrealError, decodeFailure, protocolFailure } from "./errors";

function one<T>(value: CborValue, path: string): Result<T, SurrealError> {
	const decoded = decodeValue<T>(value, null, path);
	if (!decoded.ok) return Result.err(decodeFailure(decoded.error));
	return Result.ok(decoded.value);
}

function many<T>(value: CborValue, path: string): Result<T[], SurrealError> {
	const decoded = decodeList<T>(value, null, path);
	if (!decoded.ok) return Result.err(decodeFailure(decoded.error));
	return Result.ok(decoded.value);
}

function maybe<T>(value: CborValue, path: string): Result<T | null, SurrealError> {
	if (isNone(value)) return Result.ok(null);
	// Parked at ~/metascript/.inbox/compiler/2026-10-28-result-ok-of-a-struct-is-not-assignable-to-a-nullable-result.md: the local widens to T | null.
	const decoded: T | null = try one<T>(value, path);
	return Result.ok(decoded);
}

function single(value: CborValue, method: string): Result<CborValue, SurrealError> {
	if (value.kind != CborKind.Array) return Result.ok(value);
	if (value.items.length != 1) {
		return Result.err(protocolFailure(`${method} returned ${value.items.length} records, expected one`));
	}
	return Result.ok(value.items[0]);
}

export async function query(
	this db: Surreal,
	sql: string,
	vars: CborValue = cborTextMap([], []),
): Promise<Result<CborValue[], SurrealError>> {
	const reply = await request(db, "query", [cborText(sql), vars]);
	if (!reply.ok) return Result.err(reply.error);
	return statementResults(reply.value);
}

export async function queryRows<T>(
	this db: Surreal,
	sql: string,
	vars: CborValue = cborTextMap([], []),
): Promise<Result<T[], SurrealError>> {
	const statements = try await db.query(sql, vars);
	if (statements.length != 1) {
		return Result.err(protocolFailure(`queryRows expects one statement, got ${statements.length}`));
	}
	return many<T>(statements[0], "rows");
}

export async function select<T>(this db: Surreal, table: Table): Promise<Result<T[], SurrealError>> {
	const reply = await request(db, "select", [tableValue(table)]);
	if (!reply.ok) return Result.err(reply.error);
	return many<T>(reply.value, table as string);
}

export async function selectRecord<T>(this db: Surreal, id: RecordId): Promise<Result<T | null, SurrealError>> {
	const reply = await request(db, "select", [recordIdValue(id)]);
	if (!reply.ok) return Result.err(reply.error);
	return maybe<T>(reply.value, "record");
}

export async function create<T>(this db: Surreal, table: Table, data: T): Promise<Result<T, SurrealError>> {
	const reply = await request(db, "create", [tableValue(table), encodeRecord<T>(data)]);
	if (!reply.ok) return Result.err(reply.error);
	const record = try single(reply.value, "create");
	return one<T>(record, "record");
}

export async function createRecord<T>(this db: Surreal, id: RecordId, data: T): Promise<Result<T, SurrealError>> {
	const reply = await request(db, "create", [recordIdValue(id), encodeRecord<T>(data)]);
	if (!reply.ok) return Result.err(reply.error);
	const record = try single(reply.value, "create");
	return one<T>(record, "record");
}

export async function insert<T>(this db: Surreal, table: Table, rows: T[]): Promise<Result<T[], SurrealError>> {
	const reply = await request(db, "insert", [tableValue(table), encodeRecords<T>(rows)]);
	if (!reply.ok) return Result.err(reply.error);
	return many<T>(reply.value, "rows");
}

export async function update<T>(this db: Surreal, id: RecordId, data: T): Promise<Result<T | null, SurrealError>> {
	const reply = await request(db, "update", [recordIdValue(id), encodeRecord<T>(data)]);
	if (!reply.ok) return Result.err(reply.error);
	return maybe<T>(reply.value, "record");
}

export async function upsert<T>(this db: Surreal, id: RecordId, data: T): Promise<Result<T, SurrealError>> {
	const reply = await request(db, "upsert", [recordIdValue(id), encodeRecord<T>(data)]);
	if (!reply.ok) return Result.err(reply.error);
	const record = try single(reply.value, "upsert");
	return one<T>(record, "record");
}

export async function merge<T>(this db: Surreal, id: RecordId, patch: CborValue): Promise<Result<T | null, SurrealError>> {
	const reply = await request(db, "merge", [recordIdValue(id), patch]);
	if (!reply.ok) return Result.err(reply.error);
	return maybe<T>(reply.value, "record");
}

export async function remove(this db: Surreal, id: RecordId): Promise<Result<boolean, SurrealError>> {
	const reply = await request(db, "delete", [recordIdValue(id)]);
	if (!reply.ok) return Result.err(reply.error);
	return Result.ok(!isNone(reply.value));
}

export async function relate(
	this db: Surreal,
	from: RecordId,
	edge: Table,
	to: RecordId,
	data: CborValue = cborTextMap([], []),
): Promise<Result<RecordId, SurrealError>> {
	const reply = await request(db, "relate", [recordIdValue(from), tableValue(edge), recordIdValue(to), data]);
	if (!reply.ok) return Result.err(reply.error);
	const record = try single(reply.value, "relate");
	const id = recordIdField(record, "id", "");
	if (!id.ok) return Result.err(decodeFailure(id.error));
	return Result.ok(id.value);
}

export async function run(
	this db: Surreal,
	name: string,
	args: CborValue[] = [],
): Promise<Result<CborValue, SurrealError>> {
	const none: CborValue = { kind: CborKind.Null };
	return await request(db, "run", [cborText(name), none, cborArray(args)]);
}
