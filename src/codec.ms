import { CborKind, CborValue } from "std/serialize/cbor/types";
import { cborArray, cborInt, cborText, cborTextMap } from "std/serialize/cbor/builder";
import { encodeInt, encodeText, encodeValue, newCborWriter, writeHead } from "std/serialize/cbor/encoder";
import { decodeAll } from "std/serialize/cbor/decoder";
import { LiveId, TAG_UUID, uuidText } from "./ids";
import { isNone } from "./decode";
import { ErrorKind, SurrealError, protocolFailure } from "./errors";

const MAJOR_ARRAY = 4;
const MAJOR_MAP = 5;

export function encodeRequest(id: int64, method: string, params: CborValue[]): uint8[] {
	const writer = newCborWriter();
	writeHead(writer, MAJOR_MAP, 3);
	encodeText(writer, "id");
	encodeInt(writer, id);
	encodeText(writer, "method");
	encodeText(writer, method);
	encodeText(writer, "params");
	writeHead(writer, MAJOR_ARRAY, params.length as int64);
	for (const param of params) encodeValue(writer, param);
	return writer.bytes;
}

export enum LiveAction {
	Create,
	Update,
	Delete,
	Killed,
}

export enum IncomingKind {
	Reply,
	Failure,
	Notification,
}

export struct Incoming = match (kind: IncomingKind) {
	IncomingKind.Reply => { id: int64, result: CborValue },
	IncomingKind.Failure => { id: int64, code: int64, message: string },
	IncomingKind.Notification => {
		live: LiveId,
		action: LiveAction,
		record: CborValue,
		data: CborValue,
	},
};

function textKeyed(map: CborValue, name: string): CborValue | null {
	if (map.kind != CborKind.Map) return null;
	for (let i: int32 = 0; i < map.keys.length; i += 1) {
		const key = map.keys[i];
		if (key.kind == CborKind.Text && key.textVal == name) return map.values[i];
	}
	return null;
}

function parseAction(text: string): LiveAction | null {
	return match (text) {
		"CREATE" => LiveAction.Create,
		"UPDATE" => LiveAction.Update,
		"DELETE" => LiveAction.Delete,
		"KILLED" => LiveAction.Killed,
		_ => null,
	};
}

export function liveIdOf(value: CborValue): LiveId | null {
	return match (value.kind) {
		CborKind.Tag => liveIdOfTag(value.tagNum, value.tagged),
		CborKind.Text => value.textVal as LiveId,
		_ => null,
	};
}

function liveIdOfTag(tag: int64, inner: CborValue): LiveId | null {
	if (tag != TAG_UUID || inner.kind != CborKind.Bytes) return null;
	const text = uuidText(inner.bytesVal);
	return text == null ? null : text as LiveId;
}

function parseNotification(body: CborValue): Result<Incoming, SurrealError> {
	const liveValue = textKeyed(body, "id");
	const actionValue = textKeyed(body, "action");
	if (liveValue == null || actionValue == null || actionValue.kind != CborKind.Text) {
		return Result.err(protocolFailure("a frame with no request id is not a live notification"));
	}
	const live = liveIdOf(liveValue);
	if (live == null) return Result.err(protocolFailure("live notification id is not a uuid"));
	const action = parseAction(actionValue.textVal);
	if (action == null) {
		return Result.err(protocolFailure(`unknown live action ${actionValue.textVal}`));
	}
	const none: CborValue = { kind: CborKind.Null };
	return Result.ok({
		kind: IncomingKind.Notification,
		live,
		action,
		record: textKeyed(body, "record") ?? none,
		data: textKeyed(body, "result") ?? none,
	});
}

export function parseIncoming(bytes: uint8[]): Result<Incoming, SurrealError> {
	const decoded = decodeAll(bytes);
	if (!decoded.ok) return Result.err(protocolFailure(`malformed CBOR: ${decoded.error}`));
	const root = decoded.value;
	if (root.kind != CborKind.Map) return Result.err(protocolFailure("frame is not a map"));
	const idValue = textKeyed(root, "id");
	if (idValue == null || isNone(idValue)) {
		const body = textKeyed(root, "result");
		if (body == null) return Result.err(protocolFailure("frame has neither id nor result"));
		return parseNotification(body);
	}
	if (idValue.kind != CborKind.Int) {
		return Result.err(protocolFailure(`reply id has kind ${idValue.kind.toString()}`));
	}
	const id = idValue.intVal;
	const failure = textKeyed(root, "error");
	if (failure != null && !isNone(failure)) {
		const code = textKeyed(failure, "code");
		const message = textKeyed(failure, "message");
		return Result.ok({
			kind: IncomingKind.Failure,
			id,
			code: code != null && code.kind == CborKind.Int ? code.intVal : 0,
			message: message != null && message.kind == CborKind.Text
				? message.textVal
				: "(the server sent no message)",
		});
	}
	const result = textKeyed(root, "result");
	const none: CborValue = { kind: CborKind.Null };
	return Result.ok({ kind: IncomingKind.Reply, id, result: result ?? none });
}

export function statementResults(result: CborValue): Result<CborValue[], SurrealError> {
	if (result.kind != CborKind.Array) {
		return Result.err(protocolFailure("query result is not an array of statements"));
	}
	const out: CborValue[] = [];
	for (let i: int32 = 0; i < result.items.length; i += 1) {
		const statement = result.items[i];
		const status = textKeyed(statement, "status");
		const value = textKeyed(statement, "result");
		if (status == null || status.kind != CborKind.Text) {
			return Result.err(protocolFailure(`statement ${i} has no status`));
		}
		if (status.textVal != "OK") {
			const message = value != null && value.kind == CborKind.Text
				? value.textVal
				: `status ${status.textVal}`;
			return Result.err({ kind: ErrorKind.Query, statement: i, message });
		}
		const none: CborValue = { kind: CborKind.Null };
		out.push(value ?? none);
	}
	return Result.ok(out);
}

test "a request carries an int64 id, the method and its params in order" {
	const bytes = encodeRequest(9007199254740993 as int64, "select", [cborText("posts")]);
	const decoded = decodeAll(bytes);
	assert decoded.ok;
	if (!decoded.ok) return;
	const id = textKeyed(decoded.value, "id");
	assert id != null && id.kind == CborKind.Int && id.intVal == (9007199254740993 as int64);
	const params = textKeyed(decoded.value, "params");
	assert params != null && params.kind == CborKind.Array && params.items.length == 1;
}

function frame(value: CborValue): uint8[] {
	const writer = newCborWriter();
	encodeValue(writer, value);
	return writer.bytes;
}

test "a reply, a failure and a notification are told apart" {
	const reply = parseIncoming(frame(cborTextMap(["id", "result"], [cborInt(4), cborText("ok")])));
	assert reply.ok && reply.value.kind == IncomingKind.Reply;
	const failure = parseIncoming(frame(cborTextMap(
		["id", "error"],
		[cborInt(5), cborTextMap(["code", "message"], [cborInt(-32000), cborText("nope")])],
	)));
	assert failure.ok && failure.value.kind == IncomingKind.Failure;
	if (failure.ok && failure.value.kind == IncomingKind.Failure) {
		assert failure.value.code == (-32000 as int64);
		assert failure.value.message == "nope";
	}
	const note = parseIncoming(frame(cborTextMap(["result"], [cborTextMap(
		["id", "action", "record", "result"],
		[cborText("abc"), cborText("CREATE"), cborText("posts:1"), cborTextMap([], [])],
	)])));
	assert note.ok && note.value.kind == IncomingKind.Notification;
	if (note.ok && note.value.kind == IncomingKind.Notification) {
		assert note.value.action == LiveAction.Create;
		assert note.value.live == ("abc" as LiveId);
	}
}

test "an unknown frame is a protocol error, not a silent drop" {
	const stray = parseIncoming(frame(cborTextMap(["hello"], [cborText("x")])));
	assert !stray.ok;
	const action = parseIncoming(frame(cborTextMap(["result"], [cborTextMap(
		["id", "action"],
		[cborText("abc"), cborText("TELEPORT")],
	)])));
	assert !action.ok;
}

test "a failed statement becomes an error naming its index" {
	const ok = cborTextMap(["status", "result"], [cborText("OK"), cborArray([])]);
	const bad = cborTextMap(["status", "result"], [cborText("ERR"), cborText("boom")]);
	const results = statementResults(cborArray([ok, bad]));
	assert !results.ok;
	if (results.ok) return;
	assert results.error.kind == ErrorKind.Query;
	if (results.error.kind == ErrorKind.Query) {
		assert results.error.statement == 1;
		assert results.error.message == "boom";
	}
}
