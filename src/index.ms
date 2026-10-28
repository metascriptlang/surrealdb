export {
	Surreal, ClientOptions, ConnectionState, AccessLevel, Credentials, Subscription, LiveNotification, LiveHandler,
	clientOptions, connect, close, ready,
} from "./client";
export { signin, signup, authenticate, invalidate, use, setParam, unsetParam, version, ping } from "./session";
export {
	query, queryRows, select, selectRecord, create, createRecord, insert, update, upsert, merge, remove, relate, run,
} from "./crud";
export { LiveEvent, live, liveQuery, liveRecords, liveEvent, kill } from "./live";
export { LiveAction } from "./codec";
export { SurrealError, ErrorKind, toString } from "./errors";
export { DecodeError, DecodeProblem, decodeValue, decodeList } from "./decode";
export { encodeRecord, encodeRecords } from "./encode";
export {
	Table, LiveId, RecordId, RecordKey, KeyKind, recordId, compoundRecordId, uuidRecordId, recordIdValue, tableValue,
} from "./ids";
