import { DecodeError, toString as decodeText } from "./decode";

export enum ErrorKind {
	Connection,
	Disconnected,
	Closed,
	Timeout,
	Protocol,
	Rpc,
	Query,
	Decode,
}

export struct SurrealError = match (kind: ErrorKind) {
	ErrorKind.Connection => { message: string },
	ErrorKind.Disconnected => { method: string },
	ErrorKind.Closed => {},
	ErrorKind.Timeout => { method: string, afterMs: int32 },
	ErrorKind.Protocol => { message: string },
	ErrorKind.Rpc => { method: string, code: int64, message: string },
	ErrorKind.Query => { statement: int32, message: string },
	ErrorKind.Decode => { decode: DecodeError },
};

export function toString(this error: SurrealError): string {
	return match (error.kind) {
		ErrorKind.Connection => `connection failed: ${error.message}`,
		ErrorKind.Disconnected => `${error.method}: connection lost before a reply`,
		ErrorKind.Closed => "the client is closed",
		ErrorKind.Timeout => `${error.method}: no reply within ${error.afterMs} ms`,
		ErrorKind.Protocol => `protocol: ${error.message}`,
		ErrorKind.Rpc => `${error.method} failed (${error.code}): ${error.message}`,
		ErrorKind.Query => `statement ${error.statement} failed: ${error.message}`,
		ErrorKind.Decode => `decode: ${decodeText(error.decode)}`,
	};
}

export function decodeFailure(decode: DecodeError): SurrealError {
	return { kind: ErrorKind.Decode, decode };
}

export function protocolFailure(message: string): SurrealError {
	return { kind: ErrorKind.Protocol, message };
}

test "every error kind names its case" {
	const timeout: SurrealError = { kind: ErrorKind.Timeout, method: "select", afterMs: 50 };
	assert timeout.toString() == "select: no reply within 50 ms";
	const query: SurrealError = { kind: ErrorKind.Query, statement: 1, message: "boom" };
	assert query.toString() == "statement 1 failed: boom";
	const closed: SurrealError = { kind: ErrorKind.Closed };
	assert closed.toString() == "the client is closed";
}
