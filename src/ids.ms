import { Buffer } from "std/core/buffer";
import { CborKind, CborValue } from "std/serialize/cbor/types";
import { cborArray, cborBytes, cborInt, cborTag, cborText } from "std/serialize/cbor/builder";

export const TAG_NONE: int64 = 6;
export const TAG_TABLE: int64 = 7;
export const TAG_RECORD_ID: int64 = 8;
export const TAG_UUID_TEXT: int64 = 9;
export const TAG_UUID: int64 = 37;

export type Table = distinct string;
@delegate export function `==`(this a: Table, b: Table): boolean;

export type LiveId = distinct string;
@delegate export function `==`(this a: LiveId, b: LiveId): boolean;

export enum KeyKind {
	Text,
	Int,
	Uuid,
	Compound,
}

export struct RecordKey = match (kind: KeyKind) {
	KeyKind.Text => { text: string },
	KeyKind.Int => { int: int64 },
	KeyKind.Uuid => { uuid: string },
	KeyKind.Compound => { value: CborValue },
};

export struct RecordId {
	table: Table;
	key: RecordKey;
}

export function recordId(table: Table, key: string): RecordId {
	return { table, key: { kind: KeyKind.Text, text: key } };
}

export function recordId(table: Table, key: int64): RecordId {
	return { table, key: { kind: KeyKind.Int, int: key } };
}

export function compoundRecordId(table: Table, key: CborValue): RecordId {
	return { table, key: { kind: KeyKind.Compound, value: key } };
}

export function uuidRecordId(table: Table, uuid: string): RecordId {
	return { table, key: { kind: KeyKind.Uuid, uuid } };
}

export function `==`(this a: RecordKey, b: RecordKey): boolean {
	if (a.kind != b.kind) return false;
	return match (a.kind) {
		KeyKind.Text => b.kind == KeyKind.Text && a.text == b.text,
		KeyKind.Int => b.kind == KeyKind.Int && a.int == b.int,
		KeyKind.Uuid => b.kind == KeyKind.Uuid && a.uuid == b.uuid,
		KeyKind.Compound => b.kind == KeyKind.Compound && cborEqual(a.value, b.value),
	};
}

export function `==`(this a: RecordId, b: RecordId): boolean {
	return a.table == b.table && a.key == b.key;
}

export function toString(this id: RecordId): string {
	const table = id.table as string;
	return match (id.key.kind) {
		KeyKind.Text => `${table}:⟨${id.key.text}⟩`,
		KeyKind.Int => `${table}:${id.key.int}`,
		KeyKind.Uuid => `${table}:u"${id.key.uuid}"`,
		KeyKind.Compound => `${table}:<compound>`,
	};
}

export function tableValue(table: Table): CborValue {
	return cborTag(TAG_TABLE, cborText(table as string));
}

export function recordIdValue(id: RecordId): CborValue {
	const key = match (id.key.kind) {
		KeyKind.Text => cborText(id.key.text),
		KeyKind.Int => cborInt(id.key.int),
		KeyKind.Uuid => uuidValue(id.key.uuid),
		KeyKind.Compound => id.key.value,
	};
	return cborTag(TAG_RECORD_ID, cborArray([cborText(id.table as string), key]));
}

export function uuidValue(uuid: string): CborValue {
	const hex = uuid.replaceAll("-", "");
	if (hex.byteLength() != 32) return cborTag(TAG_UUID_TEXT, cborText(uuid));
	const bytes = Buffer.fromString(hex, "hex");
	if (bytes.byteLength() != 16) return cborTag(TAG_UUID_TEXT, cborText(uuid));
	return cborTag(TAG_UUID, cborBytes(bytes));
}

export function uuidText(bytes: Buffer): string | null {
	if (bytes.byteLength() != 16) return null;
	const hex = bytes.toHex();
	return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-` +
		`${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

export function cborEqual(a: CborValue, b: CborValue): boolean {
	if (a.kind != b.kind) return false;
	return match (a.kind) {
		CborKind.Int => b.kind == CborKind.Int && a.intVal == b.intVal,
		CborKind.Text => b.kind == CborKind.Text && a.textVal == b.textVal,
		CborKind.Bytes => b.kind == CborKind.Bytes && a.bytesVal == b.bytesVal,
		CborKind.Bool => b.kind == CborKind.Bool && a.boolVal == b.boolVal,
		CborKind.Float => b.kind == CborKind.Float && a.floatVal == b.floatVal,
		CborKind.Null | CborKind.Undefined => true,
		CborKind.Simple => b.kind == CborKind.Simple && a.simpleVal == b.simpleVal,
		CborKind.Tag => b.kind == CborKind.Tag && a.tagNum == b.tagNum &&
			cborEqual(a.tagged, b.tagged),
		CborKind.Array => b.kind == CborKind.Array && cborListEqual(a.items, b.items),
		CborKind.Map => b.kind == CborKind.Map && cborListEqual(a.keys, b.keys) &&
			cborListEqual(a.values, b.values),
	};
}

function cborListEqual(a: CborValue[], b: CborValue[]): boolean {
	if (a.length != b.length) return false;
	for (let i: int32 = 0; i < a.length; i += 1) {
		if (!cborEqual(a[i], b[i])) return false;
	}
	return true;
}

test "an int key and a text key spelling the same digits are different ids" {
	const posts = "posts" as Table;
	assert recordId(posts, 1 as int64) != recordId(posts, "1");
	assert recordId(posts, 1 as int64) == recordId(posts, 1 as int64);
	assert recordId(posts, 1 as int64).toString() == "posts:1";
	assert recordId(posts, "1").toString() == "posts:⟨1⟩";
}

test "an int key travels as a CBOR int inside the record id tag" {
	const value = recordIdValue(recordId("posts" as Table, 1 as int64));
	assert value.kind == CborKind.Tag;
	if (value.kind != CborKind.Tag) return;
	assert value.tagNum == TAG_RECORD_ID;
	const pair = value.tagged;
	assert pair.kind == CborKind.Array;
	if (pair.kind != CborKind.Array) return;
	const key = pair.items[1];
	assert key.kind == CborKind.Int;
}

test "a uuid round-trips through its 16-byte tag" {
	const text = "0192f1a4-7b3c-7d2e-9f10-1234567890ab";
	const value = uuidValue(text);
	assert value.kind == CborKind.Tag;
	if (value.kind != CborKind.Tag) return;
	assert value.tagNum == TAG_UUID;
	const inner = value.tagged;
	assert inner.kind == CborKind.Bytes;
	if (inner.kind != CborKind.Bytes) return;
	assert uuidText(inner.bytesVal) == text;
}
