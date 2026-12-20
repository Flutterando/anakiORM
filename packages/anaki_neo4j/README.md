# anaki_neo4j

Neo4j graph client for [AnakiORM](https://github.com/anaki/anaki_orm), backed by the same native Rust connector infrastructure as the SQL drivers.

Unlike the SQL drivers, this package does **not** implement `AnakiDriver` and is not used through `AnakiDb`: Neo4j speaks Cypher, not SQL. It ships a dedicated client with the same shape (`query`, `queryFirst`, `scalar`, `execute`, `executeBatch`, `transaction`).

## Usage

```dart
import 'package:anaki_neo4j/anaki_neo4j.dart';

final neo4j = AnakiNeo4j(
  Neo4jDriver(host: 'localhost', username: 'neo4j', password: 'secret'),
);
// or: Neo4jDriver.uri('bolt+s://db.example.com:7687', username: ..., password: ...)
await neo4j.open();

// Cypher with named parameters. DateTime, Duration and the Neo4j* value
// types convert automatically at the boundary.
await neo4j.execute(
  r'CREATE (:Person {name: $name, joinedAt: $now})',
  {'name': 'Ana', 'now': DateTime.now()},
);

// Rows are maps keyed by RETURN column; nodes, relationships and paths
// come back typed.
final rows = await neo4j.query(
  r'MATCH (p:Person {name: $name})-[f:FOLLOWS]->(other) RETURN other, f',
  {'name': 'Ana'},
);
for (final row in rows) {
  final other = row['other'] as Neo4jNode;
  final follows = row['f'] as Neo4jRelationship;
  print('${other['name']} since ${follows['since']}');
}

// Single value
final total = await neo4j.scalar<int>('MATCH (p:Person) RETURN count(p)');

// Typed mapping (per-call map or a client-wide RowAdapter)
final people = await neo4j.query(
  'MATCH (p:Person) RETURN p.name AS name, p.age AS age',
  null,
  PersonDTO.fromJson,
);

// Explicit transaction: commits on success, rolls back on any exception
await neo4j.transaction((tx) async {
  await tx.execute(r'MATCH (a:Account {id: $id}) SET a.balance = a.balance - 100', {'id': 1});
  await tx.execute(r'MATCH (a:Account {id: $id}) SET a.balance = a.balance + 100', {'id': 2});
});

await neo4j.close();
```

## Types

| Cypher | Dart |
|---|---|
| `INTEGER`, `FLOAT`, `STRING`, `BOOLEAN`, `NULL` | `int`, `double`, `String`, `bool`, `null` |
| `LIST`, `MAP` | `List`, `Map<String, dynamic>` |
| `NODE`, `RELATIONSHIP`, `PATH` | `Neo4jNode`, `Neo4jRelationship`, `Neo4jPath` (results only) |
| `ZONED DATETIME` | `DateTime` (UTC on the way back) |
| `LOCAL DATETIME` | `Neo4jLocalDateTime` |
| `DATE` | `Neo4jDate` |
| `ZONED TIME`, `LOCAL TIME` | `Neo4jTime` (with or without `offset`) |
| `DURATION` | `Neo4jDuration` (a Dart `Duration` is accepted as a parameter) |
| `POINT` | `Neo4jPoint` |
| byte array | `Uint8List` |

Pass `typedCodec: false` to `AnakiNeo4j` to receive and send the raw tagged maps (`{'$type': 'node', ...}`) instead.

## Semantics and limits (v1)

- **Column order is not preserved.** The keys of each row come back in alphabetical order, not in `RETURN` order. Name your columns with `AS` and read them by name; `scalar()` requires a statement with exactly one column.
- **Auto-commit outside `transaction`.** Each statement runs in its own implicit transaction, so `CALL { ... } IN TRANSACTIONS` works there (and, as Neo4j requires, not inside `transaction`).
- **`execute` returns a change count**, the total of the statement's counters (nodes and relationships created or deleted, properties set, labels added or removed, schema changes). `CREATE (:Person {name: 'Ana'})` counts 3. Zero means nothing changed.
- **`executeBatch` is all or nothing**: one transaction for every entry. For large volumes a single statement with `UNWIND $rows AS row` is faster.
- **Ids are the integer ids** of nodes and relationships (`id(n)`). The string `elementId` is not available: the connector speaks Bolt 4.4. Ids are reused after a delete, so match on a property of your own.
- **A zoned `DATETIME` keeps its instant** and loses its offset and zone name when decoded to `DateTime`. Nanoseconds truncate to microseconds in `DateTime`; the `Neo4j*` types keep them.
- **One connection per process.** As with the other AnakiORM connectors, the native library holds a single connection: opening a second `Neo4jDriver` replaces the first. Transactions do not nest.
- **Server versions:** tested against Neo4j 5.26 and 2026.11. Single instance (`bolt://`, `bolt+s://`, `bolt+ssc://`). A routed `neo4j://` URI is handed to the underlying driver, where cluster routing is experimental; it is not covered by this package's tests.
- **Errors:** `QueryException.sql` carries the Cypher text (never the parameter values) and `details` the Neo4j status code, e.g. `Neo.ClientError.Schema.ConstraintValidationFailed`.
- **Outages:** when the server is unreachable a statement fails with a `ConnectionException` after about two seconds plus the connect timeout, instead of waiting out the underlying driver's 60 seconds of retries.

## Native library

The Rust connector (crate [`neo4rs`](https://crates.io/crates/neo4rs), pinned to `0.9.0-rc.12`) is built per platform with:

```sh
./scripts/build_native.sh neo4j --local
```

Integration tests expect a local server: `docker compose up -d` from `example/shelf_neo4j_example/` (Bolt on port 7688, so it can run next to a Neo4j of your own on 7687).
