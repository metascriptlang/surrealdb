import { CborKind, CborValue } from "std/serialize/cbor/types";
import { cborText, cborTextMap } from "std/serialize/cbor/builder";
import { AccessLevel, Credentials, Surreal, credentialsValue, request } from "./client";
import { SurrealError, protocolFailure } from "./errors";

function tokenOf(value: CborValue): Result<string, SurrealError> {
	if (value.kind == CborKind.Text) return Result.ok(value.textVal);
	if (value.kind == CborKind.Map) {
		for (let i: int32 = 0; i < value.keys.length; i += 1) {
			const key = value.keys[i];
			const entry = value.values[i];
			if (key.kind == CborKind.Text && key.textVal == "token" && entry.kind == CborKind.Text) {
				return Result.ok(entry.textVal);
			}
		}
	}
	return Result.err(protocolFailure("the server returned no token"));
}

export async function signin(this db: Surreal, credentials: Credentials): Promise<Result<string, SurrealError>> {
	const reply = await request(db, "signin", [credentialsValue(credentials)]);
	if (!reply.ok) return Result.err(reply.error);
	const token = try tokenOf(reply.value);
	db.credentials = credentials;
	db.token = null;
	return Result.ok(token);
}

export async function signup(
	this db: Surreal,
	namespace: string,
	database: string,
	access: string,
	variables: CborValue,
): Promise<Result<string, SurrealError>> {
	const credentials: Credentials = { level: AccessLevel.Record, namespace, database, access, variables };
	const reply = await request(db, "signup", [credentialsValue(credentials)]);
	if (!reply.ok) return Result.err(reply.error);
	const token = try tokenOf(reply.value);
	db.credentials = credentials;
	db.token = null;
	return Result.ok(token);
}

export async function authenticate(this db: Surreal, token: string): Promise<Result<void, SurrealError>> {
	const reply = await request(db, "authenticate", [cborText(token)]);
	if (!reply.ok) return Result.err(reply.error);
	db.credentials = null;
	db.token = token;
	return Result.ok(null);
}

export async function invalidate(this db: Surreal): Promise<Result<void, SurrealError>> {
	const reply = await request(db, "invalidate", []);
	if (!reply.ok) return Result.err(reply.error);
	db.credentials = null;
	db.token = null;
	return Result.ok(null);
}

export async function use(this db: Surreal, namespace: string, database: string): Promise<Result<void, SurrealError>> {
	const reply = await request(db, "use", [cborText(namespace), cborText(database)]);
	if (!reply.ok) return Result.err(reply.error);
	db.namespace = namespace;
	db.database = database;
	return Result.ok(null);
}

export async function setParam(this db: Surreal, name: string, value: CborValue): Promise<Result<void, SurrealError>> {
	const reply = await request(db, "let", [cborText(name), value]);
	if (!reply.ok) return Result.err(reply.error);
	db.params.set(name, value);
	return Result.ok(null);
}

export async function unsetParam(this db: Surreal, name: string): Promise<Result<void, SurrealError>> {
	const reply = await request(db, "unset", [cborText(name)]);
	if (!reply.ok) return Result.err(reply.error);
	db.params.delete(name);
	return Result.ok(null);
}

export async function version(this db: Surreal): Promise<Result<string, SurrealError>> {
	const reply = await request(db, "version", []);
	if (!reply.ok) return Result.err(reply.error);
	if (reply.value.kind != CborKind.Text) return Result.err(protocolFailure("version is not text"));
	return Result.ok(reply.value.textVal);
}

export async function ping(this db: Surreal): Promise<Result<void, SurrealError>> {
	const reply = await request(db, "ping", []);
	if (!reply.ok) return Result.err(reply.error);
	return Result.ok(null);
}

export function noVars(): CborValue {
	return cborTextMap([], []);
}
