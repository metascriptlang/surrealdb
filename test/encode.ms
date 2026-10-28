import { CborKind, CborValue } from "std/serialize/cbor/types";
import { cborText } from "std/serialize/cbor/builder";
import { encodeRecord, encodeRecords } from "../src/encode";
import { decodeValue, toString } from "../src/decode";
import { RecordId, recordId, Table, TAG_RECORD_ID } from "../src/ids";

struct Author {
	name: string;
	age: uint8;
}

struct Draft {
	id: RecordId;
	title: string;
	views: int32;
	score: float64;
	published: boolean;
	note: string | null;
	author: Author;
	tags: string[];
	ranks: int64[];
	links: RecordId[];
	extra: CborValue;
}

function sample(note: string | null): Draft {
	return {
		id: recordId("posts" as Table, 1 as int64),
		title: "hello",
		views: 3,
		score: 2.5,
		published: true,
		note,
		author: { name: "ada", age: 36 },
		tags: ["a"],
		ranks: [5, 6],
		links: [recordId("users" as Table, "lin")],
		extra: cborText("raw"),
	};
}

function keyCount(value: CborValue): int32 {
	if (value.kind != CborKind.Map) return -1;
	return value.keys.length;
}

test "a typed record round-trips through encode and strict decode" {
	const encoded = encodeRecord<Draft>(sample("n"));
	const decoded = decodeValue<Draft>(encoded, null, "");
	assert decoded.ok, decoded.ok ? "" : decoded.error.toString();
	if (!decoded.ok) return;
	assert decoded.value.title == "hello";
	assert decoded.value.note == "n";
	assert decoded.value.author.age == (36 as uint8);
	assert decoded.value.ranks[1] == (6 as int64);
	assert decoded.value.links[0] == recordId("users" as Table, "lin");
	assert decoded.value.id == recordId("posts" as Table, 1 as int64);
}

test "a null optional field is omitted, not written as null" {
	assert keyCount(encodeRecord<Draft>(sample("n"))) == 11;
	assert keyCount(encodeRecord<Draft>(sample(null))) == 10;
}

test "the record id field is written as the record id tag" {
	const encoded = encodeRecord<Draft>(sample(null));
	if (encoded.kind != CborKind.Map) return;
	const id = encoded.values[0];
	assert id.kind == CborKind.Tag;
	if (id.kind == CborKind.Tag) assert id.tagNum == TAG_RECORD_ID;
}

test "a list of records encodes as an array" {
	const encoded = encodeRecords<Draft>([sample(null), sample("x")]);
	assert encoded.kind == CborKind.Array;
	if (encoded.kind == CborKind.Array) assert encoded.items.length == 2;
}
