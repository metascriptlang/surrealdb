import { msIoRunOnce } from "std/net";
import { env } from "std/process";
import {
	Surreal, AccessLevel, LiveAction, LiveEvent, SurrealError, Table, RecordId,
	clientOptions, connect, signin, use, query, select, selectRecord, createRecord, ping, liveRecords, recordId,
	toString as errorText,
} from "../src/index";

const URL = env.get("SURREAL_URL") == "" ? "ws://127.0.0.1:18000/rpc" : env.get("SURREAL_URL");
const COUNT: int32 = env.get("SURREAL_COUNT") == "" ? 10000 : parseInt(env.get("SURREAL_COUNT")) as int32;
const PUMP_MS: int32 = env.get("SURREAL_PUMP_MS") == "" ? 10 : parseInt(env.get("SURREAL_PUMP_MS")) as int32;

struct Row {
	id: RecordId | null;
	name: string;
	n: int32;
}

const rows = "row" as Table;
let finished = false;

function sleep(ms: number): Promise<void> {
	return new Promise<void>((resolve) => {
		setTimeout(() => resolve(), ms);
	});
}

function rate(label: string, count: int32, started: number): void {
	const ms = Date.now() - started;
	console.log(`${label}: ${count} in ${ms} ms, ${Math.round(count * 1000 / Math.max(ms, 1))}/s`);
}

async function run(): Promise<void> {
	const opened = await connect(URL, clientOptions());
	if (!opened.ok) { console.log(errorText(opened.error)); finished = true; return; }
	const db = opened.value;
	await db.signin({ level: AccessLevel.Root, username: "root", password: "root" });
	await db.use("bench", "bench");
	await db.query("REMOVE TABLE IF EXISTS row");

	let started = Date.now();
	for (let i: int32 = 0; i < COUNT; i += 1) await db.ping();
	rate("sequential ping", COUNT, started);

	started = Date.now();
	const pings: Promise<Result<void, SurrealError>>[] = [];
	for (let i: int32 = 0; i < COUNT; i += 1) pings.push(db.ping());
	// Parked at ~/metascript/.inbox/compiler/2026-10-28-a-discarded-promise-all-of-results-is-an-internal-error.md: the joined results are bound.
	const pinged = await Promise.all(pings);
	rate(`pipelined ping (${pinged.length})`, COUNT, started);

	started = Date.now();
	for (let i: int32 = 0; i < COUNT; i += 1) {
		const made = await db.createRecord<Row>(recordId(rows, i as int64), { id: null, name: `row ${i}`, n: i });
		if (!made.ok) { console.log(errorText(made.error)); break; }
	}
	rate("sequential createRecord<Row>", COUNT, started);

	started = Date.now();
	for (let i: int32 = 0; i < COUNT; i += 1) {
		const read = await db.selectRecord<Row>(recordId(rows, i as int64));
		if (!read.ok || read.value == null) { console.log("select failed"); break; }
	}
	rate("sequential selectRecord<Row>", COUNT, started);

	started = Date.now();
	const reads: Promise<Result<Row | null, SurrealError>>[] = [];
	for (let i: int32 = 0; i < COUNT; i += 1) reads.push(db.selectRecord<Row>(recordId(rows, i as int64)));
	const read = await Promise.all(reads);
	rate(`pipelined selectRecord<Row> (${read.length})`, COUNT, started);

	started = Date.now();
	const all = await db.select<Row>(rows);
	rate(`select<Row> of the table (${all.ok ? all.value.length : -1} rows)`, COUNT, started);

	let seen: int32 = 0;
	const live = await db.liveRecords<Row>(rows, (event: Result<LiveEvent<Row>, SurrealError>) => {
		if (event.ok && event.value.action == LiveAction.Update) seen += 1;
	});
	if (!live.ok) { console.log(errorText(live.error)); finished = true; return; }
	started = Date.now();
	const updates = await db.query("UPDATE row SET n = n + 1");
	while (seen < COUNT && Date.now() - started < 30000) await sleep(1);
	rate(`live updates delivered (${updates.ok ? "ok" : "failed"})`, seen, started);

	db.close();
	finished = true;
}

run();
// Parked at ~/metascript/.inbox/compiler/2026-09-27-ws-recv-broken-from-async-context.md: awaits do not poll the I/O engine.
while (!finished) msIoRunOnce(PUMP_MS);
