# anaki_ladybug

[LadybugDB](https://ladybugdb.com) client for [AnakiORM](https://github.com/anaki/anaki_orm). LadybugDB is an embedded property graph database, the community continuation of Kuzu: the engine runs inside your process and keeps the whole graph in one local file. No server, no network, no credentials. It is queried with Cypher.

Unlike the SQL drivers, this package does **not** implement `AnakiDriver` and is not used through `AnakiDb`. It ships a dedicated client with the same shape as `anaki_neo4j` (`query`, `queryFirst`, `scalar`, `execute`, `executeBatch`, `transaction`).

## Usage

```dart
import 'package:anaki_ladybug/anaki_ladybug.dart';

final graph = AnakiLadybug(
  LadybugDriver(
    path: 'data/social.lbug',             // created when it does not exist
    bufferPoolSize: 256 * 1024 * 1024,    // see "Memory"
  ),
);
// or: LadybugDriver(path: ..., readOnly: true)
// or: LadybugDriver.memory() for a database that is gone on close
await graph.open();

// The schema comes first: every label is a table (see "Schema").
await graph.execute('''
  CREATE NODE TABLE IF NOT EXISTS Person(name STRING PRIMARY KEY, age INT64, joinedAt TIMESTAMP);
  CREATE REL TABLE IF NOT EXISTS FOLLOWS(FROM Person TO Person, since DATE);
''');

// Cypher with named parameters. DateTime, Duration, BigInt and the Ladybug*
// value types convert automatically at the boundary.
await graph.execute(
  r'CREATE (:Person {name: $name, age: $age, joinedAt: $now})',
  {'name': 'Ana', 'age': 31, 'now': DateTime.now()},
);

// Rows are maps keyed by RETURN column; nodes, relationships and paths
// come back typed.
final rows = await graph.query(
  r'MATCH (p:Person {name: $name})-[f:FOLLOWS]->(other) RETURN other, f',
  {'name': 'Ana'},
);
for (final row in rows) {
  final other = row['other'] as LadybugNode;
  final follows = row['f'] as LadybugRelationship;
  print('${other['name']} since ${follows['since']}');
}

// Single value
final total = await graph.scalar<int>('MATCH (p:Person) RETURN count(p)');

// Typed mapping (per-call map or a client-wide RowAdapter)
final people = await graph.query(
  'MATCH (p:Person) RETURN p.name AS name, p.age AS age',
  null,
  PersonDTO.fromJson,
);

// Explicit transaction: commits on success, rolls back on any exception
await graph.transaction((tx) async {
  await tx.execute(r'MATCH (a:Account {id: $id}) SET a.balance = a.balance - 100', {'id': 1});
  await tx.execute(r'MATCH (a:Account {id: $id}) SET a.balance = a.balance + 100', {'id': 2});
});

await graph.close();
```

## Schema

This is the main difference from Neo4j: nothing can be created before its table exists, and a property that the table does not declare is refused.

```cypher
CREATE NODE TABLE Person(name STRING PRIMARY KEY, age INT64, born DATE);
CREATE NODE TABLE City(name STRING PRIMARY KEY);
CREATE REL TABLE FOLLOWS(FROM Person TO Person, since INT64);
CREATE REL TABLE LIVES_IN(FROM Person TO City);
```

- A node table needs a `PRIMARY KEY`. It is unique and indexed, and it is the stable way to refer to a node.
- A relationship table names the node tables it connects (`FROM ... TO ...`).
- `IF NOT EXISTS` and `DROP TABLE IF EXISTS` make a schema script repeatable. `ALTER TABLE` adds, drops and renames properties.
- A node has exactly one label: its table. `LadybugNode.labels` is a list with that single entry (and `label` returns it), to keep the same shape as other graph clients.

To read the schema back:

| Statement | Columns |
|---|---|
| `CALL show_tables() RETURN *` | `id`, `name`, `type` (`NODE` or `REL`), `database name`, `comment` |
| `CALL table_info('Person') RETURN *` | `property id`, `name`, `type`, `default expression`, `primary key` |
| `CALL show_connection('FOLLOWS') RETURN *` | `source table name`, `destination table name`, and the primary key of each |
| `CALL db_version() RETURN *` | `version` (`0.24.0`) |

The package comes with a small command that applies a `.cypher` file to a database file, in one transaction, and prints what each table holds afterwards:

```sh
dart run anaki_ladybug:run_script data/social.lbug schema.cypher
```

## Types

| Ladybug | Dart |
|---|---|
| `INT8` to `INT64`, `UINT8` to `UINT32`, `SERIAL` | `int` |
| `INT128`, `UINT64` | `int` when it fits 64 signed bits, `BigInt` otherwise |
| `DOUBLE`, `FLOAT` | `double` |
| `STRING`, `BOOL`, `NULL` | `String`, `bool`, `null` |
| `LIST`, `ARRAY` | `List` |
| `STRUCT`, `MAP` | `Map<String, dynamic>` (a Dart map parameter is sent as a `STRUCT`) |
| `NODE`, `REL`, `RECURSIVE_REL` | `LadybugNode`, `LadybugRelationship`, `LadybugPath` (results only) |
| `TIMESTAMP` (every precision, with or without zone) | `DateTime`, always UTC on the way back |
| `DATE` | `LadybugDate` |
| `INTERVAL` | `Duration` |
| `BLOB` | `Uint8List` |
| `INTERNAL_ID` (what `id(n)` returns) | `LadybugInternalId` |
| `UUID`, `DECIMAL` | `String` (results only; text keeps every digit of a decimal) |

Pass `typedCodec: false` to `AnakiLadybug` to receive and send the raw tagged maps instead. They use the same format as `anaki_neo4j`, so one decoder can serve both:

```dart
{'$type': 'node', 'id': '0:12', 'labels': ['Person'], 'properties': {...}}
{'$type': 'relationship', 'id': '0:12>0:7:FOLLOWS#9f2c61d0a4b7e385',
 'startNodeId': '0:12', 'endNodeId': '0:7', 'type': 'FOLLOWS', 'properties': {...}}
{'$type': 'path', 'nodes': [...], 'relationships': [...]}
{'$type': 'date', 'value': '2024-01-31'}
{'$type': 'dateTime', 'value': '2024-01-31T10:30:00+00:00'}
{'$type': 'duration', 'months': 0, 'days': 2, 'seconds': 3600, 'nanoseconds': 0}
{'$type': 'bytes', 'base64': '...'}
{'$type': 'float', 'value': 'NaN'}            // also 'Infinity', '-Infinity'
{'$type': 'internalId', 'value': '0:12'}      // Ladybug only
{'$type': 'bigInt', 'value': '170141183460469231731687303715884105727'}  // Ladybug only
```

## Ids

- **Nodes.** The engine's internal id is a pair, the table and the position in it. It travels as text, `table:offset` (`0:12`), in `LadybugNode.id`, `LadybugRelationship.startNodeId` and `LadybugRelationship.endNodeId`: the three are the same text for the same node and can be compared directly. `id(n)` returns it as a `LadybugInternalId`, and `node.internalId` gives one to send back (`WHERE id(n) = $id`).
- **Relationships.** The engine does not expose a relationship id, so `LadybugRelationship.id` is a key built by this package: `start>end:TYPE`, followed by `#` and a digest of the properties when there are any. The same relationship has the same key in every row and every query, which is what a graph view needs to draw it once. Two parallel relationships of the same type between the same nodes with identical properties share a key, and the key changes when a property changes.
- Internal ids identify things inside one database file. They are not business keys, and the offset of a deleted node can be reused: keep the primary key when the reference has to last.

## Who can open the file

- **One database per process.** The native library holds a single open database. Opening a second `LadybugDriver` closes the first, and the client that lost its database throws `ConnectionException` instead of reading the other file. The limit is per process while that safeguard is per isolate, so open databases from one isolate only.
- **One writer per file.** A second process that opens the same file for writing fails at `open()` with a `ConnectionException` (`IO exception: Could not set lock on file ...`).
- **Many readers.** Any number of processes can open the same file with `readOnly: true` at the same time.
- **Do not mix the two.** The engine's rule is one read-write process **or** several read-only ones. It does let a read-only process open a file that another process has open for writing (and the other way round), but a reader does not follow what the writer does, and the engine documents the mix as unsupported. For a tool that inspects a database an application is using, open it read-only while the application has it closed, or work on a copy of the file taken at such a moment.
- **Read-only is not a sandbox.** It protects the database file. Statements such as `COPY ... TO` or `EXPORT DATABASE` still write wherever they are told to.
- While a database is open, what is written goes to a `.wal` file next to it; a clean `close()` folds it back and leaves only the database file. An in-memory database cannot be read-only.

## Calls are synchronous

The methods return futures, but the work happens on the calling isolate, inside the FFI call: a statement that takes a second blocks that isolate for a second, and nothing else runs on it meanwhile. In an application with a UI or an event loop to keep alive, run the client in a background isolate. `queryTimeout` bounds a runaway statement; the engine checks it between units of work, so a short limit fires late (a 50 ms limit can take over a second).

## Memory

Left alone, the engine sizes its buffer pool to a large share of the machine's memory. Set `bufferPoolSize` (bytes): 256 MiB is plenty for small and medium graphs. `maxThreads` caps the threads one statement may use (every core by default), and `maxDbSize` the address space reserved for the database.

## Semantics and limits (v1)

- **Column order is preserved.** The keys of each row follow the `RETURN` clause.
- **`execute` returns nothing.** The engine reports no change count. To learn what a statement touched, end it with a `RETURN` and use `query` (`... SET p.age = 32 RETURN count(p) AS updated`). A schema statement answers `query` with one row, `{'result': 'Table Person has been created.'}`.
- **Scripts.** Without parameters, the Cypher text may hold several statements separated by `;`. They run in order; the first one that fails stops the script and is the error thrown; `query` returns the rows of the last one. Each statement commits on its own, so wrap the call in `transaction` for all or nothing. A statement with parameters must be a single statement.
- **A failed statement ends its transaction.** Everything the transaction did is rolled back on the spot, and whatever else is attempted in it throws `TransactionException` until it is rolled back (`transaction()` does that for you and rethrows the original error). Schema statements take part in transactions. Transactions do not nest. `BEGIN TRANSACTION`, `COMMIT` and `ROLLBACK` sent as Cypher behave like the dedicated calls.
- **`executeBatch` is all or nothing**: one transaction for every entry. For large volumes a single statement with `UNWIND $rows AS row`, or `COPY ... FROM` a file, is faster.
- **Paths come in two shapes.** `MATCH p = (a)-[:KNOWS*1..3]->(b) RETURN p` holds every node of the walk, both ends included. `MATCH (a)-[e:KNOWS*1..3]->(b) RETURN e` holds only the nodes in between, so `nodes` is empty for a single hop.
- **Properties of other tables show up as null.** A pattern that can match several tables (`MATCH (n) RETURN n`, `-[r]->`) returns each node and relationship with the properties of every candidate table, the foreign ones as `null`. Relationship keys ignore that padding.
- **An interval has no months.** The engine's binding counts a month as 30 days, so `interval('1 month')` comes back as a `Duration` of 30 days.
- **Timestamps are instants.** A `DateTime` is stored as its UTC instant, whatever its zone, and read back in UTC. There is no time-of-day type and no spatial type.
- **Not sortable by id.** The engine refuses `ORDER BY` on a node or on `id(n)`; sort by a property.
- **No engine extensions.** `INSTALL`/`LOAD EXTENSION` are not supported by this build.
- **Errors:** `QueryException.sql` carries the Cypher text (never the parameter values) and `details` the kind the engine reported: `Parser exception`, `Binder exception` (unknown table or property), `Runtime exception` (for instance a duplicated primary key).
- **File format.** A database file belongs to the engine version that wrote it. This package pins the engine (0.24.0, storage version 55), and a change of engine will be called out in the changelog.

## Platforms

| Platform | Architectures | Requires |
|---|---|---|
| macOS | arm64, x64 | macOS 13.3 or newer |
| Linux | arm64, x64 | glibc 2.28 or newer and `libstdc++` (present in the usual Debian, Ubuntu and Fedora images, including `dart:stable` and `debian:bookworm-slim`; Alpine/musl is not supported) |
| Windows | not yet | see below |

Windows is not covered in this version. The engine publishes its Windows library for the MSVC toolchain only, and the AnakiORM native libraries are cross-built for the GNU one, so it needs a build on a Windows machine that this release does not have. On Windows, and on Android and iOS, the build hook registers no native library instead of failing, and `open()` throws a `ConnectionException` saying the platform is not supported.

The package is large, about 100 MB unpacked, because it carries the whole engine for four targets.

## Differences from anaki_neo4j

| | `anaki_neo4j` | `anaki_ladybug` |
|---|---|---|
| Where the database is | a server, over Bolt | inside the process, one local file |
| Opening | host, port, credentials, TLS | `path`, `readOnly` |
| Schema | optional | required: `CREATE NODE TABLE` / `CREATE REL TABLE` first |
| Labels per node | any number | exactly one, the table |
| Node id | `int` | `String`, `table:offset` |
| Relationship id | `int` | `String`, a key built by the package |
| Row key order | alphabetical | `RETURN` order |
| `execute` returns | a change count | nothing |
| Several statements in one call | no | yes, without parameters |
| A failed statement inside a transaction | the server decides | always ends the transaction |
| Durations | `Neo4jDuration` (months, days, seconds) | Dart `Duration` |
| Times of day, local date-times, points | `Neo4jTime`, `Neo4jLocalDateTime`, `Neo4jPoint` | not in the engine |
| Extra tagged values | none | `internalId`, `bigInt` |
| Concurrency | the server handles many clients | one process writes, or several read |
| Platforms | macOS, Linux, Windows | macOS, Linux |

## Native library

The Rust connector uses the [`lbug`](https://crates.io/crates/lbug) crate, pinned to `0.24.0`, and links the engine's prebuilt static library of the same version. It is built with:

```sh
./scripts/build_native.sh ladybug            # the four targets
./scripts/build_native.sh ladybug --local    # only this machine's
```

The script downloads the engine archive from the [LadybugDB releases](https://github.com/LadybugDB/ladybug/releases) and checks it against a pinned SHA-256 before linking. The macOS targets need a Mac; the Linux targets are built inside a `manylinux_2_28` container and need Docker.

The integration tests need nothing running: `dart test packages/anaki_ladybug` works on temporary files.

## Third-party software

The native library statically links the LadybugDB engine (MIT license) and OpenSSL 3.6 (Apache License 2.0), which the engine needs. The engine in turn bundles the libraries listed in the [LadybugDB repository](https://github.com/LadybugDB/ladybug) under `third_party`, each under its own license.
