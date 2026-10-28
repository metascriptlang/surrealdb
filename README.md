# surreal

A SurrealDB client for MetaScript. It speaks the WebSocket and CBOR RPC protocol of SurrealDB 3 and runs on the native (C) backend only.

```ms
import { msIoRunOnce } from "std/net";
import { RecordId, Surreal, Table, AccessLevel, SurrealError, connect, signin, use, select, close, toString } from "../surreal/src/index";

struct Post { id: RecordId | null; title: string; views: int32; }

async function listPosts(db: Surreal): Promise<Result<Post[], SurrealError>> {
	try await db.signin({ level: AccessLevel.Root, username: "root", password: "root" });
	try await db.use("app", "app");
	return await db.select<Post>("post" as Table);
}

let done = false;
async function main(): Promise<void> {
	const opened = await connect("ws://127.0.0.1:8000/rpc");
	if (opened.ok) {
		const posts = await listPosts(opened.value);
		console.log(posts.ok ? `${posts.value.length} posts` : toString(posts.error));
		opened.value.close();
	}
	done = true;
}
main();
while (!done) msIoRunOnce(10);
```

Import the package by relative path (`../surreal/src/index`). `src/index.ms` lists the whole public API.

## Drive the I/O engine yourself

On msc v0.3.4, an `await` on a socket does not poll the runtime I/O engine. Until
`~/metascript/.inbox/compiler/2026-09-27-ws-recv-broken-from-async-context.md` lands, the host
program has to call `msIoRunOnce(ms)` in a loop, as the example above does. A window or app loop can call it once per frame instead. Without that loop, `connect` never resolves.

## Behaviour a reader cannot infer from the signatures

- **One thread.** The client, its reader, its timers and every callback run on the thread
  and loop that called `connect`. Nothing crosses threads. A `Surreal` value must stay on
  that thread.
- **Writes are synchronous.** Each request is written with a blocking send, because the I/O
  engine holds one pending request per socket. An async send would drop the reader's
  pending receive (`~/metascript/.inbox/compiler/2026-10-28-io-engine-holds-one-request-per-fd.md`).
  A very large request on a full socket buffer therefore blocks the thread until the server reads it.
- **Lifetime.** An open connection keeps itself alive through its pending read and its
  timers, as a JavaScript socket does, so a program does not exit until it calls `close()`.
  Close on the error paths too, as the example does. A small lease closes the socket's fd if
  the client is dropped while no read is pending.
- **Timeouts and liveness are separate.** `requestTimeoutMs` fails only the request that ran
  out of time. A late reply to that request is dropped quietly. Liveness is checked by a ping
  once nothing has arrived for `keepaliveMs`; a ping that times out counts as a lost connection.
- **Reconnect.** After a connection is lost, every request in flight fails with
  `Disconnected`, and new requests fail fast with `Disconnected` until `ready()` resolves. The
  client reconnects with exponential backoff, from `backoffInitialMs` up to `backoffMaxMs`.
  It then restores the session in this order: signin with the stored credentials (or
  authenticate with the stored token), `use`, every `setParam`, then every live
  subscription. A `Subscription` keeps its handler, and its `id` changes to the new live
  id. Credentials are kept in memory for this.
- **Live callbacks never run inside the reader.** Notifications are queued and delivered from
  a zero-delay timer, so a handler can issue requests. A notification for an unknown live
  id goes to `onWarning`. So do an undecodable frame and a reply to an unknown request.
- **Strict decode.** A typed read fails with a `Decode` error naming the field path. That
  happens when a field is missing or repeated, has the wrong kind, or is out of its
  integer range. Text is never parsed into a number, and a text record id is not accepted
  where a record id is expected. Keys the struct does not declare are ignored. A
  `T | null` field accepts null, NONE or absence. Writes leave out a field that is null.
  A `uint64` field is refused when the program is built, because SurrealDB integers are
  signed 64-bit.
- **Statement errors are errors.** `query` returns one value per statement, or the first
  failing statement as a `Query` error with its index.

## Server setting for live bursts

SurrealDB 3.3.4 closes a WebSocket when one transaction produces more live notifications
than its response channel holds. The server log then says "Closing a WebSocket whose client
stopped reading its notifications". The client had already read every byte (`netstat` showed
`Recv-Q 0`). With the default channel, a 200-row `UPDATE` under a live query closed the
connection after about 86 notifications. The client then reconnects and restores the
subscription, but the rest of that burst is lost. Starting the server with
`SURREAL_WEBSOCKET_RESPONSE_CHANNEL_SIZE=20000` delivered all 10000 notifications of a
10000-row `UPDATE`.

## Measured

Taken on tree `4463304b9` with `msc build test/bench.ms --release`. The Mac had a load average of about 48 at the time, so treat
these as rough numbers. Server: SurrealDB 3.3.4 on 127.0.0.1, in memory,
`SURREAL_WEBSOCKET_RESPONSE_CHANNEL_SIZE=20000`. Each line is 10000 operations:

| operation | rate |
|---|---|
| sequential `ping` | 4808/s |
| pipelined `ping` | 64103/s |
| sequential `createRecord<Row>` | 3411/s |
| sequential `selectRecord<Row>` | 2939/s |
| pipelined `selectRecord<Row>` | 16077/s |
| `select<Row>` of 10000 rows, decoded | 65 ms |
| live update notifications, decoded | 20704/s |

On a `surrealkv` store, sequential `createRecord` ran at 105/s, so the server's disk dominated that number.

## Limits

- No `wss://`, because std websocket has no TLS.
- No `--target=js`: `std/net` and `std/core/websocket` are native-only (`Cannot resolve module 'std/net'`).
- Credentials for reconnect stay in process memory.

## Tests

- `msc test src/index.ms`, `msc test test/decode.ms` and `msc test test/encode.ms` need no server.
- `msc run test/integration.ms` starts its own server (`SURREAL_DB_BIN`, by default
  `~/.surrealdb/components/db/3.3.4/surreal-db`) on 127.0.0.1:18001 with a store under
  `/tmp/surrealWork/itdb`. It idles 65 s, which `SURREAL_IDLE_MS` shortens, then kills and
  restarts the server to check reconnect.
- `test/bench.ms` reads `SURREAL_URL`, `SURREAL_COUNT` and `SURREAL_PUMP_MS`.
