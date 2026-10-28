import { Node, NodeKind, bindSym, error } from "std/meta";
import { implementationOf, namesStruct, unwrapType } from "std/serialize/discDetect";
import { CborKind, CborValue } from "std/serialize/cbor/types";
import { KeyKind, RecordId, RecordKey, Table, TAG_NONE, TAG_RECORD_ID, TAG_UUID, uuidText } from "./ids";

export enum DecodeProblem {
	Missing,
	Duplicate,
	WrongKind,
	OutOfRange,
	NonTextKey,
}

export struct DecodeError {
	path: string;
	problem: DecodeProblem;
	expected: string;
	found: string;
}

export function toString(this error: DecodeError): string {
	const where = error.path == "" ? "value" : error.path;
	return match (error.problem) {
		DecodeProblem.Missing => `${where}: missing, expected ${error.expected}`,
		DecodeProblem.Duplicate => `${where}: present more than once`,
		DecodeProblem.WrongKind => `${where}: expected ${error.expected}, found ${error.found}`,
		DecodeProblem.OutOfRange => `${where}: ${error.found} is outside ${error.expected}`,
		DecodeProblem.NonTextKey => `${where}: map key is ${error.found}, expected text`,
	};
}

function kindName(value: CborValue): string {
	if (value.kind == CborKind.Tag) return `tag ${value.tagNum}`;
	return value.kind.toString();
}

function wrongKind(value: CborValue, path: string, expected: string): DecodeError {
	return { path, problem: DecodeProblem.WrongKind, expected, found: kindName(value) };
}

function joinPath(path: string, field: string): string {
	return path == "" ? field : `${path}.${field}`;
}

export function isNone(value: CborValue): boolean {
	if (value.kind == CborKind.Null || value.kind == CborKind.Undefined) return true;
	return value.kind == CborKind.Tag && value.tagNum == TAG_NONE;
}

export function requireMap(value: CborValue, path: string): Result<void, DecodeError> {
	if (value.kind != CborKind.Map) return Result.err(wrongKind(value, path, "object"));
	for (const key of value.keys) {
		if (key.kind != CborKind.Text) {
			return Result.err({
				path,
				problem: DecodeProblem.NonTextKey,
				expected: "text",
				found: kindName(key),
			});
		}
	}
	return Result.ok(null);
}

export function optionalField(
	map: CborValue,
	name: string,
	path: string,
): Result<CborValue | null, DecodeError> {
	if (map.kind != CborKind.Map) return Result.err(wrongKind(map, path, "object"));
	let found: CborValue | null = null;
	for (let i: int32 = 0; i < map.keys.length; i += 1) {
		const key = map.keys[i];
		if (key.kind != CborKind.Text || key.textVal != name) continue;
		if (found != null) {
			return Result.err({
				path: joinPath(path, name),
				problem: DecodeProblem.Duplicate,
				expected: "",
				found: "",
			});
		}
		found = map.values[i];
	}
	if (found == null || isNone(found)) return Result.ok(null);
	return Result.ok(found);
}

export function requireField(
	map: CborValue,
	name: string,
	path: string,
	expected: string,
): Result<CborValue, DecodeError> {
	const found = try optionalField(map, name, path);
	if (found == null) {
		return Result.err({
			path: joinPath(path, name),
			problem: DecodeProblem.Missing,
			expected,
			found: "",
		});
	}
	return Result.ok(found);
}

export function readText(value: CborValue, path: string): Result<string, DecodeError> {
	if (value.kind != CborKind.Text) return Result.err(wrongKind(value, path, "text"));
	return Result.ok(value.textVal);
}

export function readBoolean(value: CborValue, path: string): Result<boolean, DecodeError> {
	if (value.kind != CborKind.Bool) return Result.err(wrongKind(value, path, "boolean"));
	return Result.ok(value.boolVal);
}

export function readInteger(
	value: CborValue,
	path: string,
	low: int64,
	high: int64,
): Result<int64, DecodeError> {
	if (value.kind != CborKind.Int) return Result.err(wrongKind(value, path, "integer"));
	const n = value.intVal;
	if (n < low || n > high) {
		return Result.err({
			path,
			problem: DecodeProblem.OutOfRange,
			expected: `${low}..${high}`,
			found: String(n),
		});
	}
	return Result.ok(n);
}

const EXACT_FLOAT_INTEGER: int64 = 9007199254740992;

export function readFloat(value: CborValue, path: string): Result<float64, DecodeError> {
	if (value.kind == CborKind.Float) return Result.ok(value.floatVal);
	if (value.kind == CborKind.Int) {
		const n = value.intVal;
		if (n > EXACT_FLOAT_INTEGER || n < -EXACT_FLOAT_INTEGER) {
			return Result.err({
				path,
				problem: DecodeProblem.OutOfRange,
				expected: "an exactly representable float64",
				found: String(n),
			});
		}
		return Result.ok(n as float64);
	}
	return Result.err(wrongKind(value, path, "number"));
}

export function readList(value: CborValue, path: string): Result<CborValue[], DecodeError> {
	if (value.kind != CborKind.Array) return Result.err(wrongKind(value, path, "array"));
	return Result.ok(value.items);
}

function readKey(value: CborValue, path: string): Result<RecordKey, DecodeError> {
	if (value.kind == CborKind.Text) return Result.ok({ kind: KeyKind.Text, text: value.textVal });
	if (value.kind == CborKind.Int) return Result.ok({ kind: KeyKind.Int, int: value.intVal });
	if (value.kind == CborKind.Array || value.kind == CborKind.Map) {
		return Result.ok({ kind: KeyKind.Compound, value });
	}
	if (value.kind == CborKind.Tag && value.tagNum == TAG_UUID) {
		const bytes = value.tagged;
		if (bytes.kind == CborKind.Bytes) {
			const uuid = uuidText(bytes.bytesVal);
			if (uuid != null) return Result.ok({ kind: KeyKind.Uuid, uuid });
		}
	}
	return Result.err(wrongKind(value, path, "record key"));
}

export function readRecordId(value: CborValue, path: string): Result<RecordId, DecodeError> {
	if (value.kind != CborKind.Tag || value.tagNum != TAG_RECORD_ID) {
		return Result.err(wrongKind(value, path, "record id"));
	}
	const pair = value.tagged;
	if (pair.kind == CborKind.Text) {
		const colon = pair.textVal.indexOf(":");
		if (colon <= 0) return Result.err(wrongKind(pair, path, "table:key"));
		const table = pair.textVal.slice(0, colon) as Table;
		const key = pair.textVal.slice(colon + 1, pair.textVal.length);
		return Result.ok({ table, key: { kind: KeyKind.Text, text: key } });
	}
	if (pair.kind != CborKind.Array || pair.items.length != 2) {
		return Result.err(wrongKind(pair, path, "[table, key]"));
	}
	const table = try readText(pair.items[0], `${path}[0]`);
	const key = try readKey(pair.items[1], `${path}[1]`);
	return Result.ok({ table: table as Table, key });
}

function absent(path: string, name: string, expected: string): DecodeError {
	return { path: joinPath(path, name), problem: DecodeProblem.Missing, expected, found: "" };
}

export function textField(map: CborValue, name: string, path: string): Result<string, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "text"));
	return readText(value, joinPath(path, name));
}

export function optionalTextField(
	map: CborValue,
	name: string,
	path: string,
): Result<string | null, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.ok(null);
	const read: string | null = try readText(value, joinPath(path, name));
	return Result.ok(read);
}

export function booleanField(map: CborValue, name: string, path: string): Result<boolean, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "boolean"));
	return readBoolean(value, joinPath(path, name));
}

export function optionalBooleanField(
	map: CborValue,
	name: string,
	path: string,
): Result<boolean | null, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.ok(null);
	const read: boolean | null = try readBoolean(value, joinPath(path, name));
	return Result.ok(read);
}

export function floatField(map: CborValue, name: string, path: string): Result<float64, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "number"));
	return readFloat(value, joinPath(path, name));
}

export function optionalFloatField(
	map: CborValue,
	name: string,
	path: string,
): Result<float64 | null, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.ok(null);
	const read: float64 | null = try readFloat(value, joinPath(path, name));
	return Result.ok(read);
}

export function integerField<T>(
	map: CborValue,
	name: string,
	path: string,
	low: int64,
	high: int64,
	witness: T | null,
): Result<T, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "integer"));
	return Result.ok((try readInteger(value, joinPath(path, name), low, high)) as T);
}

export function optionalIntegerField<T>(
	map: CborValue,
	name: string,
	path: string,
	low: int64,
	high: int64,
	witness: T | null,
): Result<T | null, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.ok(null);
	const read: T | null = (try readInteger(value, joinPath(path, name), low, high)) as T;
	return Result.ok(read);
}

export function recordIdField(map: CborValue, name: string, path: string): Result<RecordId, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "record id"));
	return readRecordId(value, joinPath(path, name));
}

export function optionalRecordIdField(
	map: CborValue,
	name: string,
	path: string,
): Result<RecordId | null, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.ok(null);
	const read: RecordId | null = try readRecordId(value, joinPath(path, name));
	return Result.ok(read);
}

export function valueField(map: CborValue, name: string, path: string): Result<CborValue, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "a value"));
	return Result.ok(value);
}

export function optionalValueField(
	map: CborValue,
	name: string,
	path: string,
): Result<CborValue | null, DecodeError> {
	return optionalField(map, name, path);
}

export function textsField(map: CborValue, name: string, path: string): Result<string[], DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "array"));
	const where = joinPath(path, name);
	const items = try readList(value, where);
	const out: string[] = [];
	for (let i: int32 = 0; i < items.length; i += 1) {
		out.push(try readText(items[i], `${where}[${i}]`));
	}
	return Result.ok(out);
}

export function recordIdsField(map: CborValue, name: string, path: string): Result<RecordId[], DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "array"));
	const where = joinPath(path, name);
	const items = try readList(value, where);
	const out: RecordId[] = [];
	for (let i: int32 = 0; i < items.length; i += 1) {
		out.push(try readRecordId(items[i], `${where}[${i}]`));
	}
	return Result.ok(out);
}

export function integersField<T>(
	map: CborValue,
	name: string,
	path: string,
	low: int64,
	high: int64,
	witness: T[] | null,
): Result<T[], DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "array"));
	const where = joinPath(path, name);
	const items = try readList(value, where);
	const out: T[] = [];
	for (let i: int32 = 0; i < items.length; i += 1) {
		out.push((try readInteger(items[i], `${where}[${i}]`, low, high)) as T);
	}
	return Result.ok(out);
}

export function structField<T>(
	map: CborValue,
	name: string,
	path: string,
	witness: T | null,
): Result<T, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "object"));
	return decodeValue<T>(value, null, joinPath(path, name));
}

export function optionalStructField<T>(
	map: CborValue,
	name: string,
	path: string,
	witness: T | null,
): Result<T | null, DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.ok(null);
	const read: T | null = try decodeValue<T>(value, null, joinPath(path, name));
	return Result.ok(read);
}

export function structsField<T>(
	map: CborValue,
	name: string,
	path: string,
	witness: T[] | null,
): Result<T[], DecodeError> {
	const value = try optionalField(map, name, path);
	if (value == null) return Result.err(absent(path, name, "array"));
	return decodeList<T>(value, null, joinPath(path, name));
}

export function decodeValue<T>(
	value: CborValue,
	witness: T | null,
	path: string,
): Result<T, DecodeError> {
	try requireMap(value, path);
	return Result.ok(strictFields(value, witness, path));
}

export function decodeList<T>(
	value: CborValue,
	witness: T | null,
	path: string,
): Result<T[], DecodeError> {
	const items = try readList(value, path);
	const out: T[] = [];
	for (let i: int32 = 0; i < items.length; i += 1) {
		out.push(try decodeValue<T>(items[i], null, `${path}[${i}]`));
	}
	return Result.ok(out);
}

export const INT64_LOW: int64 = -9223372036854775807 - 1;
export const INT64_HIGH: int64 = 9223372036854775807;

export macro strictFields(cv: Node, witness: Node, path: Node): Node {
	let tt = implementationOf(witness);
	if (tt.kind == NodeKind.TypeUnion) {
		for (const member of tt.typExprMembers) {
			if (member.kind == NodeKind.Identifier && member.name == "null") continue;
			tt = implementationOf(member);
		}
	}
	tt = unwrapType(tt);
	if (tt.kind == NodeKind.TypeGeneric) tt = unwrapType(tt);
	if (tt.kind != NodeKind.TypeObject) {
		error("decode: the target must be a struct or interface", witness);
	}
	const line = cv.line;
	const column = cv.column;
	const keys: string[] = [];
	const values: Node[] = [];
	for (let i = 0; i < tt.typExprFieldNames.length; i = i + 1) {
		const name: string = tt.typExprFieldNames[i];
		let declared: Node = tt.typExprFieldTypes[i];
		let ftype: Node = implementationOf(declared);
		let optional = false;
		if (ftype.kind == NodeKind.TypeUnion) {
			let rest: Node | null = null;
			let others = 0;
			for (const member of ftype.typExprMembers) {
				if (member.kind == NodeKind.Identifier && member.name == "null") {
					optional = true;
					continue;
				}
				rest = member;
				others = others + 1;
			}
			const declaredValue = declared.kind == NodeKind.TypeGeneric &&
				declared.typExprArgs.length == 1 &&
				declared.typExprArgs[0].kind == NodeKind.TypeUnion &&
				declared.typExprArgs[0].variantKeys.length > 0 &&
				declared.typExprArgs[0].variantKeys[0].startsWith("CborKind.");
			if (declaredValue) {
				optional = false;
				rest = declared;
				others = 1;
			}
			if (others != 1 || rest == null) {
				error("decode: field '" + name + "' is a union; only T | null is supported", witness);
				return cv;
			}
			declared = rest;
			ftype = declaredValue ? declared : implementationOf(rest);
		}
		const isValue = declared.kind == NodeKind.TypeGeneric &&
			declared.typExprArgs.length == 1 &&
			declared.typExprArgs[0].kind == NodeKind.TypeUnion &&
			declared.typExprArgs[0].variantKeys.length > 0 &&
			declared.typExprArgs[0].variantKeys[0].startsWith("CborKind.");
		let typeName = "";
		let isStruct = false;
		let isArray = false;
		let element: Node | null = null;
		if (!isValue && ftype.kind == NodeKind.TypeGeneric) {
			let peeled: Node = unwrapType(ftype);
			if (peeled.kind == NodeKind.TypeGeneric) peeled = unwrapType(peeled);
			ftype = peeled;
		}
		if (ftype.kind == NodeKind.Identifier) {
			typeName = ftype.name;
			isStruct = namesStruct(ftype);
		} else if (ftype.kind == NodeKind.TypeObject) {
			typeName = ftype.typExprTypeName;
			isStruct = true;
		} else if (ftype.kind == NodeKind.TypeArray) {
			isArray = true;
			element = implementationOf(ftype.typExprElement);
			if (element.kind == NodeKind.TypeGeneric) {
				let peeledElement: Node = unwrapType(element);
				if (peeledElement.kind == NodeKind.TypeGeneric) peeledElement = unwrapType(peeledElement);
				element = peeledElement;
			}
		}
		if (isArray && optional) {
			error("decode: array field '" + name + "' cannot be nullable; an empty array is the absent case", witness);
		}
		const nameLiteral: Node = { kind: NodeKind.StringLiteral, line, column, value: name };
		let callee = "";
		let low = "";
		let high = "";
		let elementName = "";
		let elementIsStruct = false;
		if (isArray && element != null) {
			if (element.kind == NodeKind.Identifier) {
				elementName = element.name;
				elementIsStruct = namesStruct(element);
			} else if (element.kind == NodeKind.TypeObject) {
				elementName = element.typExprTypeName;
				elementIsStruct = true;
			} else {
				error("decode: array field '" + name + "' has an unsupported element type", witness);
			}
		}
		const numeric = isArray ? elementName : typeName;
		const witnessType = isArray ? elementName + "[]" : typeName;
		const fieldWitness: Node = {
			kind: NodeKind.TypeAssertion, line, column,
			asExpr: { kind: NodeKind.NullLiteral, line, column, nullPlaceholder: true },
			asType: witnessType + " | null",
		};
		if (numeric == "int8") { low = "-128"; high = "127"; }
		else if (numeric == "int16") { low = "-32768"; high = "32767"; }
		else if (numeric == "int32") { low = "-2147483648"; high = "2147483647"; }
		else if (numeric == "int64") { low = "INT64_LOW"; high = "INT64_HIGH"; }
		else if (numeric == "uint8") { low = "0"; high = "255"; }
		else if (numeric == "uint16") { low = "0"; high = "65535"; }
		else if (numeric == "uint32") { low = "0"; high = "4294967295"; }
		else if (numeric == "uint64") { low = "0"; high = "INT64_HIGH"; }
		if (isArray) {
			if (low != "") callee = "integersField";
			else if (elementName == "string") callee = "textsField";
			else if (elementName == "RecordId") callee = "recordIdsField";
			else if (elementIsStruct) callee = "structsField";
			else error("decode: array field '" + name + "' has an unsupported element type " + elementName, witness);
		} else if (low != "") {
			callee = optional ? "optionalIntegerField" : "integerField";
		} else if (typeName == "string") {
			callee = optional ? "optionalTextField" : "textField";
		} else if (typeName == "boolean") {
			callee = optional ? "optionalBooleanField" : "booleanField";
		} else if (typeName == "number" || typeName == "float64") {
			callee = optional ? "optionalFloatField" : "floatField";
		} else if (typeName == "RecordId") {
			callee = optional ? "optionalRecordIdField" : "recordIdField";
		} else if (isValue) {
			callee = optional ? "optionalValueField" : "valueField";
		} else if (isStruct) {
			callee = optional ? "optionalStructField" : "structField";
		} else {
			error("decode: field '" + name + "' has the unsupported type " + typeName, witness);
		}
		const args: Node[] = [cv, nameLiteral, path];
		if (low != "") {
			for (const bound of [low, high]) {
				if (bound == "INT64_LOW" || bound == "INT64_HIGH") {
					const symbol = bindSym(bound);
					if (symbol == null) {
						error("decode: internal: no symbol " + bound, witness);
						return cv;
					}
					args.push(symbol);
				} else {
					const n = parseInt(bound);
					args.push({
						kind: NodeKind.NumberLiteral, line, column,
						value: n, isFloat: false, intVal: n as int64, outOfRangeText: "", isBitPattern: false,
					});
				}
			}
			if (isArray) {
				args.push(fieldWitness);
			} else {
				args.push({
					kind: NodeKind.TypeAssertion, line, column,
					asExpr: { kind: NodeKind.NullLiteral, line, column, nullPlaceholder: true },
					asType: numeric + " | null",
				});
			}
		} else if (callee == "structField" || callee == "optionalStructField" || callee == "structsField") {
			args.push(fieldWitness);
		}
		const reader = bindSym(callee);
		if (reader == null) {
			error("decode: internal: no reader " + callee, witness);
			return cv;
		}
		keys.push(name);
		values.push({
			kind: NodeKind.TryExpr, line, column,
			tryArg: { kind: NodeKind.CallExpr, line, column, callee: reader, arguments: args },
			hasCatch: false,
			catchVal: { kind: NodeKind.NullLiteral, line, column, nullPlaceholder: true },
		});
	}
	return {
		kind: NodeKind.ObjectLiteral, line, column,
		keys,
		properties: values,
		keyLocations: [],
	};
}
