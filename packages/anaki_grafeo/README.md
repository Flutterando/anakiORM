# anaki_grafeo

[Grafeo](https://github.com/GrafeoDB/grafeo) client for [AnakiORM](https://github.com/anaki/anaki_orm). Grafeo is an embedded property graph database written in Rust: the engine runs inside your process and keeps the whole graph in one local file. No server, no network, no credentials. It is queried with Cypher and, like Neo4j, needs no schema.

Unlike the SQL drivers, this package does **not** implement `AnakiDriver` and is not used through `AnakiDb`. It ships a dedicated client with the same shape as `anaki_neo4j` (`query`, `queryFirst`, `scalar`, `execute`, `executeBatch`, `transaction`).

## Usage

```dart
import 'package:anaki_grafeo/anaki_grafeo.dart';

final graph = AnakiGrafeo(
  GrafeoDriver(path: 'data/social.grafeo'), // created when it does not exist
);
// or: GrafeoDriver(path: ..., readOnly: true)
// or: GrafeoDriver.memory() for a database that is gone on close
await graph.open();

// Cypher with named parameters. DateTime, Duration and the Grafeo* value
// types convert automatically at the boundary.
await graph.execute(
  r'CREATE (:Person {name: $name, age: $age, joinedAt: $now})',
  {'name': 'Ana', 'age': 31, 'now': DateTime.now()},
);
await graph.execute(
  r'''
  MATCH (a:Person {name: $a}), (b:Person {name: $b})
  CREATE (a)-[:FOLLOWS {since: $since}]->(b)
  ''',
  {'a': 'Ana', 'b': 'Bia', 'since': const GrafeoDate(2024, 3, 1)},
);

// Rows are maps keyed by RETURN column; nodes, relationships and paths
// come back typed.
final rows = await graph.query(
  r'MATCH (p:Person {name: $name})-[f:FOLLOWS]->(other) RETURN other, f',
  {'name': 'Ana'},
);
for (final row in rows) {
  final other = row['other'] as GrafeoNode;
  final follows = row['f'] as GrafeoRelationship;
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

## No schema

Labels, relationship types and properties exist once something uses them, and a node can carry several labels. Nothing has to be declared first. What can be declared is optional:

```cypher
CREATE INDEX person_name IF NOT EXISTS FOR (p:Person) ON (p.name);
CREATE CONSTRAINT person_email IF NOT EXISTS FOR (p:Person) REQUIRE p.email IS UNIQUE;
DROP INDEX person_name;
DROP CONSTRAINT person_email;
```

To read what a graph holds:

| Statement | Columns |
|---|---|
| `CALL db.labels()` | `label` |
| `CALL db.relationshipTypes()` | `relationshipType` |
| `CALL db.propertyKeys()` | `propertyKey` |
| `SHOW INDEXES` | `name`, `type`, `label`, `property` |
| `SHOW CONSTRAINTS` | `name`, `type`, `label`, `properties` |
| `EXPLAIN <statement>` | `plan` |

The package comes with a small command that applies a `.cypher` file to a database file, in one transaction, and prints what the graph holds afterwards:

```sh
dart run anaki_grafeo:run_script data/social.grafeo seed.cypher
```

## Types

| Cypher | Dart |
|---|---|
| integer (64-bit signed) | `int` |
| float | `double`, `NaN` and the infinities included |
| string, boolean, null | `String`, `bool`, `null` |
| list | `List` |
| map | `Map<String, dynamic>` |
| node, relationship, path | `GrafeoNode`, `GrafeoRelationship`, `GrafeoPath` (results only) |
| `date` | `GrafeoDate` |
| `localtime`, `time` | `GrafeoTime` (its `offset` is `null` for a local time) |
| `localdatetime` | `GrafeoLocalDateTime` |
| `datetime` | `DateTime`, always UTC on the way back |
| `duration` | `GrafeoDuration` (a Dart `Duration` can be sent, and is an exact duration) |
| `point` | `GrafeoPoint` |
| bytes | `Uint8List` |
| vector | `List<double>` (results only) |

The value types are the same shapes as the `Neo4j*` types of `anaki_neo4j`.

Pass `typedCodec: false` to `AnakiGrafeo` to receive and send the raw tagged maps instead. They are the format of `anaki_neo4j`, value for value, so one decoder serves both:

```dart
{'$type': 'node', 'id': 12, 'labels': ['Admin', 'Person'], 'properties': {...}}
{'$type': 'relationship', 'id': 7, 'startNodeId': 12, 'endNodeId': 3,
 'type': 'FOLLOWS', 'properties': {...}}
{'$type': 'path', 'nodes': [...], 'relationships': [...]}
{'$type': 'date', 'value': '2024-01-31'}
{'$type': 'localTime', 'value': '10:30:00'}
{'$type': 'time', 'value': '10:30:00', 'offsetSeconds': -10800}
{'$type': 'localDateTime', 'value': '2024-01-31T10:30:00'}
{'$type': 'dateTime', 'value': '2024-01-31T10:30:00-03:00'}
{'$type': 'duration', 'months': 0, 'days': 2, 'seconds': 3600, 'nanoseconds': 0}
{'$type': 'point', 'srid': 4326, 'x': -34.9, 'y': -8.05}   // 'z' when 3D
{'$type': 'bytes', 'base64': '...'}
{'$type': 'float', 'value': 'NaN'}            // also 'Infinity', '-Infinity'
```

## Ids

`GrafeoNode.id`, `GrafeoRelationship.id`, `startNodeId` and `endNodeId` are integers, the ones `id(n)` and `id(r)` return, and can be sent back (`WHERE id(n) = $id`, `WHERE id(n) IN $ids`). Nodes and relationships are numbered apart, each from 0, in the order they are created.

They identify things inside one database file and say nothing about them: for a reference kept outside the database, match on a property of your own (a unique constraint makes it one).

## Who can open the file

- **One database per process.** The native library holds a single open database. Opening a second `GrafeoDriver` closes the first, and the client that lost its database throws `ConnectionException` instead of reading the other file. The limit is per process while that safeguard is per isolate, so open databases from one isolate only.
- **One writer, or several readers.** A process that opens a file for writing has it to itself: any other open of that file, read-only included, fails with a `ConnectionException` whose `details` is `GRAFEO-S004` ("held by another process"). Any number of processes can open the same file with `readOnly: true` at the same time, and while they do no process can open it for writing. The engine enforces this with a lock on the file.
- **Read-only** refuses every write, index and constraint statements included (`QueryException`, `GRAFEO-T003`), creates nothing and needs the file to exist. An in-memory database cannot be read-only.
- While a database is open for writing, a `<file>.wal` folder with the write-ahead log sits next to it; a clean `close()` folds it into the file and removes it. If the process dies instead, the folder stays and the next open replays it: what was committed is there, what was not is gone.

## Calls are synchronous

The methods return futures, but the work happens on the calling isolate, inside the FFI call: a statement that takes a second blocks that isolate for a second, and nothing else runs on it meanwhile. In an application with a UI or an event loop to keep alive, run the client in a background isolate.

A statement that runs longer than `queryTimeout` is cancelled with a `QueryException` (`GRAFEO-Q003`) and the database goes on working. Left out, the engine's limit of 30 seconds applies; `Duration.zero` lifts it.

## Memory and durability

- `memoryLimit` (bytes) is the ceiling of what the database holds in memory. Left out, the engine allows itself three quarters of the machine's memory; that is a limit, not what it takes up front. A write that would pass it is refused as a whole (`GRAFEO-S001`) and reads go on.
- By default the engine does not force every commit to disk: it does so at a commit when 100 ms have passed since the last time, or 1000 records were written. A commit survives the process dying, because the system already has it; a power cut or a system crash can cost the most recent commits. `syncOnCommit: true` forces every commit to disk instead, which is slower.

## Semantics and limits (v1)

- **Column order is preserved.** The keys of each row follow the `RETURN` clause. A column without `AS` is named after its expression (`count(p)`), and two columns of the same name are refused by the engine.
- **Properties and map keys come sorted by name**, and so do the labels of a node.
- **`execute` returns the total of what changed**: nodes and relationships created and deleted, properties set, labels added and removed. `CREATE (:Person {name: 'Ana'})` counts 3. To count one particular thing, end the statement with a `RETURN` and use `query`. An index or constraint statement answers `query` with one row, `{'result': "Created property index 'person_name'"}`.
- **Scripts.** Without parameters, the Cypher text may hold several statements separated by `;`. They run in order; the first one that fails stops the script and is the error thrown; `query` returns the rows of the last one and `execute` the total of all. Each statement commits on its own, so wrap the call in `transaction` for all or nothing. A statement with parameters must be a single statement.
- **A failed statement undoes only itself.** Inside a transaction it does not end the transaction: what ran before is still there, and the code may catch the error and carry on. Outside one, a statement is atomic too.
- **Transactions nest.** A `transaction()` inside another is a step of the outer one: when it throws, only its own work is undone. Index and constraint statements take part in transactions. `BEGIN`, `BEGIN TRANSACTION`, `START TRANSACTION`, `COMMIT` and `ROLLBACK` sent as statements of their own behave like the dedicated calls (the connector handles them; they are not part of the engine's Cypher). A script that opens a transaction with `BEGIN` and fails before its `COMMIT` leaves that transaction open: send `ROLLBACK` to end it. Closing the database discards whatever was left open.
- **`executeBatch` is all or nothing.** Inside `transaction()` a batch that fails undoes itself and leaves the rest to the transaction. For large volumes a single statement with `UNWIND $rows AS row` is faster.
- **Paths.** A path lists its nodes in the order they are walked; each relationship keeps its real start and end, whatever the direction it was walked in. A variable-length relationship (`-[r:KNOWS*1..3]->`) returned on its own is the list of its relationships.
- **Date-times keep microseconds**, times of day keep nanoseconds. A `DateTime` is stored as an instant with the offset it was sent with and read back in UTC; with `typedCodec: false` the offset is in the value. The engine has no named time zones: `datetime('...[Europe/Paris]')` gives `null`.
- **Reserved property names.** A property called `_id` or `_labels` on a node, or `_id`, `_source`, `_target` or `_type` on a relationship, is stored and can be read (`n._id`, `properties(n)`), but is missing from the `properties` of the node or relationship a query returns, where the engine uses those names for the identity.
- **Deleting a node that has relationships** is refused; use `DETACH DELETE`.
- **Errors:** `QueryException.sql` carries the Cypher text (never the parameter values) and `details` the engine's code: `GRAFEO-Q001` syntax, `GRAFEO-Q002` semantic (an unknown procedure, a parameter that was not given), `GRAFEO-Q003` timeout, `GRAFEO-Q006` execution (a division by zero), `GRAFEO-V001` a constraint, `GRAFEO-T003` a write on a read-only database. The message of a syntax error points at the place in the text.
- **File format.** The engine is young (0.6) and this package pins it exactly (0.6.4). A change of engine, and what it means for existing files, will be called out in the changelog.

## Platforms

| Platform | Architectures | Requires |
|---|---|---|
| macOS | arm64, x64 | macOS 11 or newer on arm64, 13 or newer on x64 |
| Linux | arm64, x64 | glibc 2.30 or newer (Alpine/musl is not supported) |
| Windows | x64 | Windows 10 or newer |

The native libraries depend only on what the system provides. On Android and iOS the build hook registers no native library instead of failing, and the driver cannot be opened there.

The package is about 40 MB unpacked: it carries the whole engine for five targets.

## Differences from the other graph clients

| | `anaki_neo4j` | `anaki_ladybug` | `anaki_grafeo` |
|---|---|---|---|
| Where the database is | a server, over Bolt | inside the process, one local file | inside the process, one local file |
| Opening | host, port, credentials, TLS | `path`, `readOnly` | `path`, `readOnly` |
| Schema | optional | required: tables first | optional |
| Labels per node | any number | exactly one, the table | any number |
| Node and relationship ids | `int` | `String` | `int` |
| Row key order | alphabetical | `RETURN` order | `RETURN` order |
| `execute` returns | a change count | nothing | a change count |
| Several statements in one call | no | yes, without parameters | yes, without parameters |
| A failed statement inside a transaction | the server decides | ends the transaction | undoes only itself |
| Nested `transaction()` | no | no | yes |
| Value types | `Neo4j*` | `LadybugDate`, Dart `Duration`, no times of day or points | `Grafeo*`, the same shapes as `Neo4j*` |
| Named time zones | yes | no | no |
| Reading the schema | `CALL db.labels()` and others | `CALL show_tables()` and others | `CALL db.labels()` and others |
| Concurrency | the server handles many clients | one process writes, or several read | one process writes, or several read |
| Platforms | macOS, Linux, Windows | macOS, Linux | macOS, Linux, Windows |

## Native library

The Rust connector uses the [`grafeo`](https://crates.io/crates/grafeo) crate, pinned to `0.6.4`. It is pure Rust, so it is built like the network drivers, for every platform from one machine:

```sh
./scripts/build_native.sh grafeo            # the five targets
./scripts/build_native.sh grafeo --local    # only this machine's
```

The engine needs Rust 1.100 or newer. When the default toolchain is older, the script builds this driver with a newer installed one and leaves the default alone (`rustup toolchain install 1.100.1 --profile minimal`, plus the cross targets for it).

The integration tests need nothing running: `dart test packages/anaki_grafeo` works on temporary files.

## Third-party software

The native library statically links the Grafeo engine (Apache License 2.0) and the Rust crates it depends on, each under its own license.
