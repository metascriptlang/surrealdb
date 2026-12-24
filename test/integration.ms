import { msIoRunOnce } from "std/net";
import { spawn, ChildProcess, env } from "std/process";
import { cborInt, cborText, cborTextMap } from "std/serialize/cbor/builder";
import {
	Surreal, ConnectionState, AccessLevel, Credentials, ErrorKind, LiveAction, LiveEvent, SurrealError, Table, RecordId,
	clientOptions, connect, signin, signup, use, setParam, query, queryRows, select, selectRecord, create, createRecord,
	insert, update, upsert, merge, remove, liveRecords, kill, ping, version, recordId, toString as errorText,
} from "../src/index";
import { toString as recordIdText } from "../src/ids";

const PORT = "18001";
const URL = `ws://127.0.0.1:${PORT}/rpc`;
const STORE = "surrealkv:///tmp/surrealWork/itdb";
const SERVER = env.get("SURREAL_DB_BIN") == "" ? `${env.get("HOME")}/.surrealdb/components/db/3.3.4/surreal-db` : env.get("SURREAL_DB_BIN");
const IDLE_MS: number = env.get("SURREAL_IDLE_MS") == "" ? 65000 : parseInt(env.get("SURREAL_IDLE_MS")) as number;

struct Post {
	id: RecordId | null;
	title: string;
	views: int32;
	tags: string[];
}

const posts = "post" as Table;
let failures: int32 = 0;
let finished = false;

function check(ok: boolean, what: string): void {
	if (ok) {
		console.log(`ok   ${what}`);
		return;
	}
	failures += 1;
	console.log(`FAIL ${what}`);
}

function sleep(ms: number): Promise<void> {
	return new Promise<void>((resolve) => {
		setTimeout(() => resolve(), ms);
	});
}

function startServer(): ChildProcess | null {
	const started = spawn(SERVER, [
		"start", "--bind", `127.0.0.1:${PORT}`, "--user", "root", "--pass", "root", "--log", "error", STORE,
	]);
	if (!started.ok) {
		console.log(`cannot start surreal: ${started.error.message}`);
		return null;
	}
	return started.value;
}

async function connectWhenUp(states: ConnectionState[]): Promise<Result<Surreal, SurrealError>> {
	const options = clientOptions();
	options.requestTimeoutMs = 2000;
	options.keepaliveMs = 5000;
	options.backoffInitialMs = 50;
	options.backoffMaxMs = 1000;
	options.onState = (state: ConnectionState) => { states.push(state); };
	let opened = await connect(URL, options);
	for (let attempt = 0; attempt < 100 && !opened.ok; attempt += 1) {
		await sleep(100);
		opened = await connect(URL, options);
	}
	return opened;
}

async function signinAs(credentials: Credentials, label: string): Promise<void> {
	const other = await connectWhenUp([]);
	if (!other.ok) {
		check(false, `connect for ${label} signin`);
		return;
	}
	const signed = await other.value.signin(credentials);
	check(signed.ok, `signin with ${label} access ${signed.ok ? "" : errorText(signed.error)}`);
	other.value.close();
}

function post(title: string, views: int32): Post {
	return { id: null, title, views, tags: ["a", "b"] };
}

async function run(): Promise<void> {
	let server = startServer();
	if (server == null) { finished = true; return; }
	const states: ConnectionState[] = [];
	const connected = await connectWhenUp(states);
	if (!connected.ok) {
		check(false, `connect: ${errorText(connected.error)}`);
		finished = true;
		return;
	}
	const db = connected.value;
	check(true, "connect");

	const token = await db.signin({ level: AccessLevel.Root, username: "root", password: "root" });
	check(token.ok && token.value.length > 20, "signin root returns a token");
	const bad = await db.signin({ level: AccessLevel.Root, username: "root", password: "wrong" });
	check(!bad.ok && bad.error.kind == ErrorKind.Rpc, "a wrong password is an Rpc error");
	const resigned = await db.signin({ level: AccessLevel.Root, username: "root", password: "root" });
	check(resigned.ok, "signin again after a failure");
	check((await db.use("it", "it")).ok, "use");
	const serverVersion = await db.version();
	check(serverVersion.ok, `version ${serverVersion.ok ? serverVersion.value : ""}`);
	await db.query("REMOVE TABLE IF EXISTS post");

	const created = await db.create<Post>(posts, post("first", 1));
	check(created.ok && created.value.id != null && created.value.title == "first", "create into a table");
	const fixed = recordId(posts, 7 as int64);
	const createdRecord = await db.createRecord<Post>(fixed, post("seven", 7));
	check(createdRecord.ok && createdRecord.value.views == 7, "create a record with an int64 key");
	const textId = recordId(posts, "hello");
	check((await db.createRecord<Post>(textId, post("text", 3))).ok, "create a record with a text key");
	const read = await db.selectRecord<Post>(fixed);
	check(read.ok && read.value != null && read.value.title == "seven", "select a record by id");
	const missing = await db.selectRecord<Post>(recordId(posts, "nobody"));
	check(missing.ok && missing.value == null, "select of a missing record is null");
	const replaced = await db.update<Post>(fixed, post("seven-b", 70));
	check(replaced.ok && replaced.value != null && replaced.value.views == 70, "update replaces");
	const merged = await db.merge<Post>(fixed, cborTextMap(["views"], [cborInt(71)]));
	check(merged.ok && merged.value != null && merged.value.views == 71 && merged.value.title == "seven-b", "merge");
	const upserted = await db.upsert<Post>(recordId(posts, "up"), post("up", 5));
	check(upserted.ok && upserted.value.title == "up", "upsert");
	const inserted = await db.insert<Post>(posts, [post("i1", 11), post("i2", 12)]);
	check(inserted.ok && inserted.value.length == 2, "insert many");
	const all = await db.select<Post>(posts);
	check(all.ok && all.value.length == 6, `select a table (${all.ok ? all.value.length : -1} rows)`);
	const removed = await db.remove(textId);
	check(removed.ok && removed.value, "remove an existing record");
	const removedAgain = await db.remove(textId);
	check(removedAgain.ok && !removedAgain.value, "remove a missing record reports false");

	const wrongType = await db.selectRecord<Post>(recordId(posts, "up"));
	check(wrongType.ok, "typed read of a good record");
	await db.query("CREATE post:broken SET title = 'x', views = 'not a number', tags = []");
	const broken = await db.selectRecord<Post>(recordId(posts, "broken"));
	check(!broken.ok && broken.error.kind == ErrorKind.Decode, `strict decode refuses text views`);
	await db.remove(recordId(posts, "broken"));

	const rows = await db.queryRows<Post>(
		"SELECT * FROM post WHERE views >= $low ORDER BY views",
		cborTextMap(["low"], [cborInt(11)]),
	);
	check(rows.ok && rows.value.length == 3 && rows.value[0].views == 11, "query with vars");
	const failed = await db.query("RETURN 1; THROW 'boom'");
	check(!failed.ok && failed.error.kind == ErrorKind.Query, "a failed statement is a Query error");
	if (!failed.ok && failed.error.kind == ErrorKind.Query) check(failed.error.statement == 1, "it names statement 1");
	check((await db.setParam("minimum", cborInt(12))).ok, "let a session param");
	const withParam = await db.queryRows<Post>("SELECT * FROM post WHERE views >= $minimum");
	check(withParam.ok && withParam.value.length == 2, "a session param applies to later queries");

	const defined = await db.query(
		"DEFINE USER OVERWRITE nsuser ON NAMESPACE PASSWORD 'nspass' ROLES VIEWER;" +
		"DEFINE USER OVERWRITE dbuser ON DATABASE PASSWORD 'dbpass' ROLES VIEWER;" +
		"DEFINE ACCESS OVERWRITE account ON DATABASE TYPE RECORD " +
		"SIGNUP (CREATE member SET email = $email, pass = crypto::argon2::generate($pass)) " +
		"SIGNIN (SELECT * FROM member WHERE email = $email AND crypto::argon2::compare(pass, $pass));" +
		"REMOVE TABLE IF EXISTS member;",
	);
	check(defined.ok, `define namespace, database and record access ${defined.ok ? "" : errorText(defined.error)}`);
	await signinAs({ level: AccessLevel.Namespace, namespace: "it", username: "nsuser", password: "nspass" }, "namespace");
	await signinAs({
		level: AccessLevel.Database, namespace: "it", database: "it", username: "dbuser", password: "dbpass",
	}, "database");
	const account = cborTextMap(["email", "pass"], [cborText("ada@example.com"), cborText("secret")]);
	const signupClient = await connectWhenUp([]);
	if (signupClient.ok) {
		const signed = await signupClient.value.signup("it", "it", "account", account);
		check(signed.ok, `signup with record access ${signed.ok ? "" : errorText(signed.error)}`);
		signupClient.value.close();
	}
	await signinAs({
		level: AccessLevel.Record, namespace: "it", database: "it", access: "account", variables: account,
	}, "record");

	const started = Date.now();
	const many: Promise<Result<void, SurrealError>>[] = [];
	for (let i = 0; i < 500; i += 1) many.push(db.ping());
	const pinged = await Promise.all(many);
	check(pinged.every((r: Result<void, SurrealError>) => r.ok), `500 pipelined pings in ${Date.now() - started} ms`);
	// Parked at ~/metascript/.inbox/compiler/2026-10-19-c-promise-all-over-two-class-types-reads-the-second-with-the-first-layout.md: join one result type only.
	const tables = db.select<Post>(posts);
	const record = db.selectRecord<Post>(fixed);
	const again = db.select<Post>(posts);
	const joined = await Promise.all([tables, again]);
	const single = await record;
	check(joined[0].ok && joined[1].ok && single.ok && single.value != null,
		"concurrent typed requests resolve to their own replies");

	const events: LiveAction[] = [];
	const fromCallback: string[] = [];
	const subscription = await db.liveRecords<Post>(posts, (event: Result<LiveEvent<Post>, SurrealError>) => {
		if (!event.ok) {
			console.log(`live decode error: ${errorText(event.error)}`);
			failures += 1;
			return;
		}
		const value = event.value;
		events.push(value.action);
		if (value.action == LiveAction.Create) {
			const id = value.record;
			// Parked at ~/metascript/.inbox/compiler/2026-12-24-then-callback-that-narrows-a-nullable-struct-infers-no-return-type.md: drop `: void`.
			db.selectRecord<Post>(id).then((reread: Result<Post | null, SurrealError>): void => {
				// Parked at ~/metascript/.inbox/compiler/2026-10-24-cast-of-a-null-tested-nullable-struct-field-reads-the-maybe-on-c.md: narrow a local, not reread.value.
				const found = reread.ok ? reread.value : null;
				fromCallback.push(found != null ? found.title : "error");
			});
		}
	});
	check(subscription.ok, "live select on a table");
	const liveId = recordId(posts, "live");
	await db.createRecord<Post>(liveId, post("live", 1));
	for (let i = 0; i < 50 && fromCallback.length < 1; i += 1) await sleep(20);
	await db.update<Post>(liveId, post("live", 2));
	await db.remove(liveId);
	for (let i = 0; i < 50 && events.length < 3; i += 1) await sleep(20);
	check(events.length == 3 && events[0] == LiveAction.Create && events[1] == LiveAction.Update &&
		events[2] == LiveAction.Delete, `live delivers create, update, delete (${events.length})`);
	check(fromCallback.length == 1 && fromCallback[0] == "live", "a live callback issues an RPC");

	const slow = await db.query("SLEEP 3s");
	check(!slow.ok && slow.error.kind == ErrorKind.Timeout, "a slow request times out alone");
	const afterTimeout = await db.ping();
	check(afterTimeout.ok && db.state == ConnectionState.Open, "the connection survives a request timeout");
	await sleep(1500);

	const before = states.length;
	console.log(`idle for ${IDLE_MS} ms`);
	await sleep(IDLE_MS);
	const afterIdle = await db.ping();
	check(afterIdle.ok && states.length == before, `idle ${IDLE_MS} ms without a disconnect`);

	server.kill();
	server.close();
	for (let i = 0; i < 100 && db.state == ConnectionState.Open; i += 1) await sleep(20);
	check(db.state == ConnectionState.Reconnecting, "a dead server moves the client to Reconnecting");
	const during = await db.ping();
	check(!during.ok && during.error.kind == ErrorKind.Disconnected, "a request while reconnecting fails fast");
	await sleep(300);
	server = startServer();
	const reopened = await db.ready();
	check(reopened.ok && db.state == ConnectionState.Open, "reconnects after the server restarts");
	const restoredRead = await db.selectRecord<Post>(fixed);
	check(restoredRead.ok && restoredRead.value != null, "auth and use are restored");
	const restoredParam = await db.queryRows<Post>("SELECT * FROM post WHERE views >= $minimum");
	check(restoredParam.ok && restoredParam.value.length == 2, "session params are restored");
	events.length = 0;
	await db.createRecord<Post>(recordId(posts, "after"), post("after", 1));
	for (let i = 0; i < 50 && events.length < 1; i += 1) await sleep(20);
	check(events.length == 1 && events[0] == LiveAction.Create, "the live subscription is restored");
	if (subscription.ok) {
		check((await db.kill(subscription.value)).ok, "kill");
	}
	await db.remove(recordId(posts, "after2"));

	db.close();
	const closed = await db.ping();
	check(!closed.ok && closed.error.kind == ErrorKind.Closed, "requests after close fail with Closed");
	if (server != null) {
		server.kill();
		server.close();
	}
	console.log(failures == 0 ? "ALL OK" : `${failures} FAILED`);
	finished = true;
}

run();
// Parked at ~/metascript/.inbox/compiler/2026-09-27-ws-recv-broken-from-async-context.md: awaits do not poll the I/O engine.
while (!finished) msIoRunOnce(10);
if (failures > 0) process.exit(1);
