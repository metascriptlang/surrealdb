import { DeclKind, Node, NodeKind, bindSym, error } from "std/meta";
import { implementationOf, namesStruct, unwrapType } from "std/serialize/discDetect";
import { CborValue } from "std/serialize/cbor/types";
import { cborArray, cborBool, cborFloat, cborInt, cborMap, cborText } from "std/serialize/cbor/builder";
import { RecordId, recordIdValue } from "./ids";

export function encodeRecord<T>(value: T): CborValue {
	const keys: CborValue[] = [];
	const values: CborValue[] = [];
	appendFields(value, keys, values);
	return cborMap(keys, values);
}

export function encodeRecords<T>(records: T[]): CborValue {
	const items: CborValue[] = [];
	for (let i: int32 = 0; i < records.length; i += 1) {
		items.push(encodeRecord<T>(records[i]));
	}
	return cborArray(items);
}

export function encodeTexts(texts: string[]): CborValue {
	const items: CborValue[] = [];
	for (const text of texts) items.push(cborText(text));
	return cborArray(items);
}

export function encodeIntegers<T>(numbers: T[]): CborValue {
	const items: CborValue[] = [];
	for (let i: int32 = 0; i < numbers.length; i += 1) {
		items.push(cborInt(numbers[i] as int64));
	}
	return cborArray(items);
}

export function encodeRecordIds(ids: RecordId[]): CborValue {
	const items: CborValue[] = [];
	for (const id of ids) items.push(recordIdValue(id));
	return cborArray(items);
}

export function pushField(keys: CborValue[], values: CborValue[], name: string, value: CborValue): void {
	keys.push(cborText(name));
	values.push(value);
}

export macro appendFields(value: Node, keys: Node, values: Node): Node {
	let tt = implementationOf(value);
	tt = unwrapType(tt);
	if (tt.kind == NodeKind.TypeGeneric) tt = unwrapType(tt);
	if (tt.kind != NodeKind.TypeObject) {
		error("encode: the record must be a struct or interface", value);
		return value;
	}
	const line = value.line;
	const column = value.column;
	const statements: Node[] = [];
	for (let i = 0; i < tt.typExprFieldNames.length; i = i + 1) {
		const name: string = tt.typExprFieldNames[i];
		let declared: Node = tt.typExprFieldTypes[i];
		let ftype: Node = implementationOf(declared);
		const isCbor = declared.kind == NodeKind.TypeGeneric &&
			declared.typExprArgs.length == 1 &&
			declared.typExprArgs[0].kind == NodeKind.TypeUnion &&
			declared.typExprArgs[0].variantKeys.length > 0 &&
			declared.typExprArgs[0].variantKeys[0].startsWith("CborKind.");
		let optional = false;
		if (!isCbor && ftype.kind == NodeKind.TypeUnion) {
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
			if (others != 1 || rest == null) {
				error("encode: field '" + name + "' is a union; only T | null is supported", value);
				return value;
			}
			declared = rest;
			ftype = implementationOf(rest);
		}
		const isValue = isCbor || (declared.kind == NodeKind.TypeGeneric &&
			declared.typExprArgs.length == 1 &&
			declared.typExprArgs[0].kind == NodeKind.TypeUnion &&
			declared.typExprArgs[0].variantKeys.length > 0 &&
			declared.typExprArgs[0].variantKeys[0].startsWith("CborKind."));
		let typeName = "";
		let isStruct = false;
		let isArray = false;
		let elementName = "";
		let elementIsStruct = false;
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
			let element: Node = implementationOf(ftype.typExprElement);
			if (element.kind == NodeKind.TypeGeneric) {
				element = unwrapType(element);
				if (element.kind == NodeKind.TypeGeneric) element = unwrapType(element);
			}
			if (element.kind == NodeKind.Identifier) {
				elementName = element.name;
				elementIsStruct = namesStruct(element);
			} else if (element.kind == NodeKind.TypeObject) {
				elementName = element.typExprTypeName;
				elementIsStruct = true;
			}
		}
		const field: Node = {
			kind: NodeKind.MemberExpr, line, column,
			object: value, property: name, isOptional: false,
		};
		const read: Node = optional
			? { kind: NodeKind.Identifier, line, column, name: "__surrealPresent" }
			: field;
		let encoder = "";
		let castInt = false;
		const integer = typeName == "int8" || typeName == "int16" || typeName == "int32" ||
			typeName == "int64" || typeName == "uint8" || typeName == "uint16" || typeName == "uint32";
		const integerElement = elementName == "int8" || elementName == "int16" ||
			elementName == "int32" || elementName == "int64" || elementName == "uint8" ||
			elementName == "uint16" || elementName == "uint32";
		if (typeName == "uint64" || elementName == "uint64") {
			error("encode: field '" + name + "' is uint64; SurrealDB integers are signed 64-bit, use int64", value);
			return value;
		}
		if (isValue) encoder = "";
		else if (isArray && integerElement) encoder = "encodeIntegers";
		else if (isArray && elementName == "string") encoder = "encodeTexts";
		else if (isArray && elementName == "RecordId") encoder = "encodeRecordIds";
		else if (isArray && elementIsStruct) encoder = "encodeRecords";
		else if (isArray) {
			error("encode: array field '" + name + "' has an unsupported element type " + elementName, value);
			return value;
		} else if (integer) { encoder = "cborInt"; castInt = true; }
		else if (typeName == "string") encoder = "cborText";
		else if (typeName == "boolean") encoder = "cborBool";
		else if (typeName == "number" || typeName == "float64" || typeName == "float32") encoder = "cborFloat";
		else if (typeName == "RecordId") encoder = "recordIdValue";
		else if (isStruct) encoder = "encodeRecord";
		else {
			error("encode: field '" + name + "' has the unsupported type " + typeName, value);
			return value;
		}
		let encoded: Node = read;
		if (encoder != "") {
			const callee = bindSym(encoder);
			if (callee == null) {
				error("encode: internal: no encoder " + encoder, value);
				return value;
			}
			const argument: Node = castInt
				? { kind: NodeKind.TypeAssertion, line, column, asExpr: read, asType: "int64" }
				: read;
			encoded = { kind: NodeKind.CallExpr, line, column, callee, arguments: [argument] };
		}
		const push = bindSym("pushField");
		if (push == null) {
			error("encode: internal: no pushField", value);
			return value;
		}
		const pushCall: Node = {
			kind: NodeKind.ExprStmt, line, column,
			expr: {
				kind: NodeKind.CallExpr, line, column,
				callee: push,
				arguments: [keys, values, { kind: NodeKind.StringLiteral, line, column, value: name }, encoded],
			},
		};
		if (!optional) {
			statements.push(pushCall);
			continue;
		}
		statements.push({
			kind: NodeKind.BlockStmt, line, column,
			statements: [
				{
					kind: NodeKind.VariableDecl, line, column,
					declName: "__surrealPresent", declType: "", initializer: field,
					declKind: DeclKind.Const, nameLocation: { line, column, endLine: 0, endColumn: 0 },
				},
				{
					kind: NodeKind.IfStmt, line, column,
					condition: {
						kind: NodeKind.BinaryExpr, line, column, operator: "!=",
						left: { kind: NodeKind.Identifier, line, column, name: "__surrealPresent" },
						right: { kind: NodeKind.NullLiteral, line, column, nullPlaceholder: true },
					},
					consequent: pushCall,
					alternate: null as unknown as Node,
				},
			],
		});
	}
	return { kind: NodeKind.SpliceMany, line, column, spliceNodes: statements };
}
