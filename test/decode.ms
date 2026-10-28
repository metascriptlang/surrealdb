import { CborKind, CborValue } from "std/serialize/cbor/types";
import { cborArray, cborFloat, cborInt, cborNull, cborTag, cborText, cborTextMap } from "std/serialize/cbor/builder";
import { DecodeError, DecodeProblem, decodeList, decodeValue, toString } from "../src/decode";
import { KeyKind, RecordId, recordId, recordIdValue, Table, TAG_NONE, toString as recordIdText } from "../src/ids";

struct Author {
	name: string;
	age: uint8;
}

struct Post {
	id: RecordId;
	title: string;
	views: int32;
	score: float64;
	draft: boolean;
	note: string | null;
	author: Author;
	tags: string[];
	ranks: int64[];
	links: RecordId[];
	extra: CborValue;
}

interface Comment {
	text: string;
	likes: int32;
}

function postValue(views: CborValue): CborValue {
	return cborTextMap(
		["id", "title", "views", "score", "draft", "author", "tags", "ranks", "links", "extra"],
		[
			recordIdValue(recordId("posts" as Table, 1 as int64)),
			cborText("hello"),
			views,
			cborFloat(1.5),
			{ kind: CborKind.Bool, boolVal: false },
			cborTextMap(["name", "age"], [cborText("ada"), cborInt(36)]),
			cborArray([cborText("a"), cborText("b")]),
			cborArray([cborInt(1), cborInt(2)]),
			cborArray([recordIdValue(recordId("users" as Table, "lin"))]),
			cborInt(7),
		],
	);
}

function decodePost(value: CborValue): Result<Post, DecodeError> {
	return decodeValue<Post>(value, null, "");
}

function problemOf(result: Result<Post, DecodeError>): string {
	if (result.ok) return "ok";
	return result.error.toString();
}

test "a complete record decodes every field" {
	const result = decodePost(postValue(cborInt(12)));
	assert result.ok, problemOf(result);
	if (!result.ok) return;
	const post = result.value;
	assert post.id.table == ("posts" as Table);
	assert post.id.key.kind == KeyKind.Int;
	assert recordIdText(post.id) == "posts:1";
	assert post.title == "hello";
	assert post.views == 12;
	assert post.score == 1.5;
	assert !post.draft;
	assert post.note == null;
	assert post.author.name == "ada";
	assert post.author.age == (36 as uint8);
	assert post.tags.length == 2;
	assert post.ranks[1] == (2 as int64);
	assert recordIdText(post.links[0]) == "users:⟨lin⟩";
	assert post.extra.kind == CborKind.Int;
}

test "a missing field is an error, not an empty default" {
	const value = cborTextMap(["title"], [cborText("x")]);
	const result = decodePost(value);
	assert !result.ok;
	if (result.ok) return;
	assert result.error.problem == DecodeProblem.Missing;
	assert result.error.path == "id";
}

test "text digits are not an int32" {
	const result = decodePost(postValue(cborText("12")));
	assert !result.ok;
	if (result.ok) return;
	assert result.error.problem == DecodeProblem.WrongKind;
	assert result.error.path == "views";
}

test "an int32 field refuses 2^32 + 1 instead of wrapping" {
	const result = decodePost(postValue(cborInt(4294967297 as int64)));
	assert !result.ok;
	if (result.ok) return;
	assert result.error.problem == DecodeProblem.OutOfRange;
	assert result.error.path == "views";
}

test "a uint8 field refuses 300 in a nested record" {
	const value = postValue(cborInt(1));
	if (value.kind != CborKind.Map) return;
	for (let i: int32 = 0; i < value.keys.length; i += 1) {
		const key = value.keys[i];
		if (key.kind == CborKind.Text && key.textVal == "author") {
			value.values[i] = cborTextMap(["name", "age"], [cborText("ada"), cborInt(300)]);
		}
	}
	const result = decodePost(value);
	assert !result.ok;
	if (result.ok) return;
	assert result.error.problem == DecodeProblem.OutOfRange;
	assert result.error.path == "author.age";
}

test "a nullable field accepts explicit null, NONE and a value" {
	const value = postValue(cborInt(1));
	if (value.kind != CborKind.Map) return;
	value.keys.push(cborText("note"));
	value.values.push(cborTag(TAG_NONE, cborNull()));
	const none = decodePost(value);
	assert none.ok && none.value.note == null;
	value.values[value.values.length - 1] = cborText("kept");
	const kept = decodePost(value);
	assert kept.ok && kept.value.note == "kept";
	value.values[value.values.length - 1] = cborInt(3);
	const wrong = decodePost(value);
	assert !wrong.ok;
}

test "a repeated key is refused" {
	const value = postValue(cborInt(1));
	if (value.kind != CborKind.Map) return;
	value.keys.push(cborText("views"));
	value.values.push(cborInt(2));
	const result = decodePost(value);
	assert !result.ok;
	if (result.ok) return;
	assert result.error.problem == DecodeProblem.Duplicate;
}

test "a text record id is refused where a record id tag is required" {
	const value = postValue(cborInt(1));
	if (value.kind != CborKind.Map) return;
	value.values[0] = cborText("posts:1");
	const result = decodePost(value);
	assert !result.ok;
	if (result.ok) return;
	assert result.error.path == "id";
}

test "an interface target decodes and a list reports the failing index" {
	const good = cborTextMap(["text", "likes"], [cborText("hi"), cborInt(2)]);
	const bad = cborTextMap(["text", "likes"], [cborText("hi"), cborFloat(2.5)]);
	const ok = decodeList<Comment>(cborArray([good, good]), null, "rows");
	assert ok.ok;
	if (ok.ok) assert ok.value[1].likes == 2;
	const failed = decodeList<Comment>(cborArray([good, bad]), null, "rows");
	assert !failed.ok;
	if (!failed.ok) assert failed.error.path == "rows[1].likes";
}
