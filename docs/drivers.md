# Anaki ORM — Drivers Guide

> Detailed documentation about database drivers

---

## 1. Overview

Each driver is a separate Dart package that implements the `AnakiDriver` interface and communicates with the database via FFI to a native Rust library.

| Package | Database | Dialect | Status |
|---------|----------|---------|--------|
| `anaki_sqlite` | SQLite | `sqlite` | ✅ Ready |
| `anaki_postgres` | PostgreSQL | `generic` | ✅ Ready |
| `anaki_mysql` | MySQL | `generic` | ✅ Ready |
| `anaki_mssql` | SQL Server | `mssql` | ✅ Ready |
| `anaki_redis` | Redis (key-value) | —¹ | ✅ Ready |
| `anaki_mongodb` | MongoDB (documents) | —¹ | ✅ Ready |
| `anaki_neo4j` | Neo4j (graph) | -¹ | ✅ Ready |
| `anaki_ladybug` | LadybugDB (embedded graph) | -¹ | ✅ Ready (macOS, Linux) |
| `anaki_grafeo` | Grafeo (embedded graph) | -¹ | ✅ Ready |
| `anaki_oracle` | Oracle | — | 🔜 Deferred |

¹ Non-SQL clients: they do not implement `AnakiDriver` and are not used through `AnakiDb` — see section 6.5.

---

## 2. SQLite

### 2.1 Installation

```yaml
dependencies:
  anaki_orm: ^0.1.0
  anaki_sqlite: ^0.1.0
```

### 2.2 Usage

```dart
import 'package:anaki_orm/anaki_orm.dart';
import 'package:anaki_sqlite/anaki_sqlite.dart';

void main() async {
  // File database
  final db = AnakiDb(SqliteDriver('database.db'));
  
  // Or in-memory database
  final memDb = AnakiDb(SqliteDriver(':memory:'));
  
  await db.open();
  // ... operations
  await db.close();
}
```

### 2.3 Configuration

```dart
final driver = SqliteDriver(
  'database.db',
  poolConfig: PoolConfig(
    minConnections: 1,
    maxConnections: 10,
  ),
);
```

### 2.4 Features

| Feature | Value |
|---------|-------|
| Dialect | `SqlDialect.sqlite` |
| Auto-increment | `INTEGER PRIMARY KEY AUTOINCREMENT` |
| Pagination | `LIMIT/OFFSET` |
| Parameters | `@name` → `$1, $2, ...` |
| Rust crate | sqlx (feature `sqlite`) |

### 2.5 Use Cases

- Local development
- Integration tests
- Embedded applications
- Rapid prototyping

---

## 3. PostgreSQL

### 3.1 Installation

```yaml
dependencies:
  anaki_orm: ^0.1.0
  anaki_postgres: ^0.1.0
```

### 3.2 Usage

```dart
import 'package:anaki_orm/anaki_orm.dart';
import 'package:anaki_postgres/anaki_postgres.dart';

void main() async {
  final db = AnakiDb(PostgresDriver(
    host: 'localhost',
    port: 5432,
    database: 'myapp',
    username: 'postgres',
    password: 'secret',
  ));
  
  await db.open();
  // ... operations
  await db.close();
}
```

### 3.3 Configuration

```dart
final driver = PostgresDriver(
  host: 'localhost',
  port: 5432,
  database: 'myapp',
  username: 'postgres',
  password: 'secret',
  poolConfig: PoolConfig(
    minConnections: 2,
    maxConnections: 20,
  ),
  ssl: false, // or true for SSL connections
);
```

### 3.4 Features

| Feature | Value |
|---------|-------|
| Dialect | `SqlDialect.generic` |
| Auto-increment | `SERIAL` / `BIGSERIAL` |
| Pagination | `LIMIT/OFFSET` |
| Parameters | `@name` → `$1, $2, ...` |
| Rust crate | sqlx (feature `postgres`) |

### 3.5 Docker for Development

```yaml
# docker-compose.yml
services:
  postgres:
    image: postgres:16
    environment:
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: secret
      POSTGRES_DB: myapp
    ports:
      - "5432:5432"
```

```bash
docker compose up -d
```

---

## 4. MySQL

### 4.1 Installation

```yaml
dependencies:
  anaki_orm: ^0.1.0
  anaki_mysql: ^0.1.0
```

### 4.2 Usage

```dart
import 'package:anaki_orm/anaki_orm.dart';
import 'package:anaki_mysql/anaki_mysql.dart';

void main() async {
  final db = AnakiDb(MysqlDriver(
    host: 'localhost',
    port: 3306,
    database: 'myapp',
    username: 'root',
    password: 'secret',
  ));
  
  await db.open();
  // ... operations
  await db.close();
}
```

### 4.3 Configuration

```dart
final driver = MysqlDriver(
  host: 'localhost',
  port: 3306,
  database: 'myapp',
  username: 'root',
  password: 'secret',
  poolConfig: PoolConfig(
    minConnections: 2,
    maxConnections: 20,
  ),
);
```

### 4.4 Features

| Feature | Value |
|---------|-------|
| Dialect | `SqlDialect.generic` |
| Auto-increment | `AUTO_INCREMENT` |
| Pagination | `LIMIT/OFFSET` |
| Parameters | `@name` → `?, ?, ...` |
| Rust crate | sqlx (feature `mysql`) |

### 4.5 Docker for Development

```yaml
# docker-compose.yml
services:
  mysql:
    image: mysql:8
    environment:
      MYSQL_ROOT_PASSWORD: secret
      MYSQL_DATABASE: myapp
    ports:
      - "3306:3306"
```

---

## 5. SQL Server (MSSQL)

### 5.1 Installation

```yaml
dependencies:
  anaki_orm: ^0.1.0
  anaki_mssql: ^0.1.0
```

### 5.2 Usage

```dart
import 'package:anaki_orm/anaki_orm.dart';
import 'package:anaki_mssql/anaki_mssql.dart';

void main() async {
  final db = AnakiDb(MssqlDriver(
    host: 'localhost',
    port: 1433,
    database: 'myapp',
    username: 'sa',
    password: 'Anaki@Strong1',
  ));
  
  await db.open();
  // ... operations
  await db.close();
}
```

### 5.3 Configuration

```dart
final driver = MssqlDriver(
  host: 'localhost',
  port: 1433,
  database: 'myapp',
  username: 'sa',
  password: 'Anaki@Strong1',
  trustServerCertificate: true, // for development
);
```

### 5.4 Features

| Feature | Value |
|---------|-------|
| Dialect | `SqlDialect.mssql` |
| Auto-increment | `INT IDENTITY(1,1)` |
| Pagination | `OFFSET M ROWS FETCH NEXT N ROWS ONLY` |
| Parameters | `@name` → `@P1, @P2, ...` |
| Boolean | `BIT` (0/1) |
| Rust crate | tiberius 0.12 |

### 5.5 Important Differences

**Pagination requires ORDER BY:**
```dart
// ✅ Correct
final page = await db.queryPaged(
  'SELECT * FROM users ORDER BY id',
  page: 1,
  pageSize: 20,
);

// ❌ Error — MSSQL requires ORDER BY for OFFSET/FETCH
final page = await db.queryPaged(
  'SELECT * FROM users',
  page: 1,
  pageSize: 20,
);
```

**Database must be created manually:**
```sql
-- Execute in SQL Server before connecting
CREATE DATABASE myapp;
```

### 5.6 Docker for Development

```yaml
# docker-compose.yml
services:
  mssql:
    image: mcr.microsoft.com/mssql/server:2022-latest
    platform: linux/amd64  # Required for Mac ARM
    environment:
      ACCEPT_EULA: Y
      SA_PASSWORD: Anaki@Strong1
    ports:
      - "1433:1433"
```

**Note:** On ARM Macs, the container runs via Rosetta (x64 emulation).

---

## 6. Oracle (Deferred)

The Oracle driver is planned but deferred due to the complexity of Oracle Instant Client (OCI).

### 6.1 Status

- Rust: Structure prepared with `sibyl` crate
- Dart: `anaki_oracle` package created (stub)
- Blocker: Requires OCI installed on the system

### 6.2 Future Requirements

- Oracle Instant Client installed
- Environment variables configured
- Oracle licensing

---

## 6.5 Non-SQL Clients (Redis, MongoDB, Neo4j, LadybugDB & Grafeo)

Redis and MongoDB reuse the same native Rust connector infrastructure (10 FFI
functions, JSON wire, per-driver dylib) but are **not SQL databases**, so they
ship dedicated facades instead of implementing `AnakiDriver`:

| | `anaki_redis` | `anaki_mongodb` |
|---|---|---|
| Entry point | `AnakiRedis` | `AnakiMongoDb` + `MongoCollection` |
| Command wire | JSON array (`["SET","k","v"]`) | JSON envelope (`{"op":"find",...}`) |
| Transactions | ✗ (atomic `pipeline()` = MULTI/EXEC) | ✓ real sessions — **requires replica set** |
| Pagination | — | `findPaged` (skip/limit + countDocuments) |
| Reused from `anaki_orm` | exceptions, `PoolConfig`, `RowAdapter` | exceptions, `PoolConfig`, `RowAdapter`, `PagedResult` |
| Escape hatch | `command([...])` | `runCommand({...})` |
| Rust crate | redis (feature `redis`) | mongodb (feature `mongodb`) |

```dart
// Redis
final redis = AnakiRedis(host: 'localhost', password: 'secret');
await redis.open();
await redis.set('k', 'v', ttl: Duration(minutes: 5));
await redis.pipeline((p) { p.incr('visits'); p.expire('visits', Duration(days: 1)); });

// MongoDB
final mongo = AnakiMongoDb(MongoDriver(host: 'localhost', database: 'app'));
await mongo.open();
final id = await mongo.collection('users').insertOne({'name': 'Ana', 'createdAt': DateTime.now()});
final ana = await mongo.collection('users').findOne({'_id': id});
await mongo.transaction((tx) async { /* multi-document, replica set required */ });
```

Notes:

- MongoDB documents cross the FFI boundary as relaxed extended JSON; the Dart
  facade converts `{"$oid"}`/`{"$date"}` to `ObjectId`/`DateTime` automatically
  (opt out with `extendedJsonCodec: false`).
- `insertOne` returns the `_id`, generating a client-side `ObjectId` when absent.
- Redis v1 cuts: pub/sub, blocking commands, WATCH, TLS. MongoDB v1 cuts:
  findOneAndUpdate, mixed bulkWrite, change streams, GridFS.
- Integration environments live in `example/shelf_redis_example/` (redis:7 with
  `requirepass`) and `example/shelf_mongodb_example/` (mongo:7 single-node
  replica set — the compose healthcheck runs `rs.initiate`).

### Neo4j

`anaki_neo4j` follows the same rule (dedicated facade, no `AnakiDriver`, no
`SqlDialect`), but it is the non-SQL client closest to the SQL ones: Cypher is
a text language with named parameters, tabular results and real transactions.

| | `anaki_neo4j` |
|---|---|
| Entry point | `AnakiNeo4j` (`query`, `queryFirst`, `scalar`, `execute`, `executeBatch`, `transaction`) |
| Command wire | the Cypher text as is in the `sql` argument; `params` is a JSON **object** of named parameters |
| Value wire | tagged objects for what JSON lacks: `{"$type":"node",...}`, `{"$type":"dateTime",...}` |
| Transactions | ✓ explicit (`transaction()`); auto-commit implicit transactions otherwise |
| `execute` result | total of the statement's counters (nodes/relationships created or deleted, properties set, ...) |
| Reused from `anaki_orm` | exceptions, `PoolConfig`, `RowAdapter` |
| Rust crate | neo4rs `=0.9.0-rc.12`, Bolt 4.4 (feature `neo4j`) |

```dart
final neo4j = AnakiNeo4j(
  Neo4jDriver(host: 'localhost', username: 'neo4j', password: 'secret'),
);
await neo4j.open();
await neo4j.execute(r'CREATE (:Person {name: $name})', {'name': 'Ana'});
final rows = await neo4j.query(r'MATCH (p:Person {name: $name}) RETURN p', {'name': 'Ana'});
final ana = rows.first['p'] as Neo4jNode;
await neo4j.transaction((tx) async { /* commit on success, rollback on throw */ });
```

Notes:

- Row keys come back in alphabetical order, not in `RETURN` order (the Rust
  driver stores a record in a `HashMap`). Read columns by name.
- Node and relationship ids are the integer ids; `elementId` needs Bolt 5,
  which the Rust driver does not speak yet.
- The Rust crate is pinned to an exact release candidate on purpose: the
  stable 0.8 line only speaks Bolt 4.0/4.1 and exposes neither column names
  nor write counters. Bump it deliberately and rerun the live tests in
  `rust/src/neo4j.rs` (`ANAKI_NEO4J_TEST_URI=bolt://... cargo test --features neo4j`).
- Tested against Neo4j 5.26 and 2026.11, single instance. Cluster routing
  (`neo4j://`) is passed through but untested.
- Integration environment: `example/shelf_neo4j_example/` (neo4j:5, Bolt
  published on 7688).

### LadybugDB

`anaki_ladybug` is the second Cypher client, for [LadybugDB](https://ladybugdb.com)
(the community continuation of Kuzu). The difference from every other driver
is where the database lives: the engine is **embedded**, linked into the
driver's native library, and the graph is one local file. There is no server,
no network and no pool.

| | `anaki_ladybug` |
|---|---|
| Entry point | `AnakiLadybug` (`query`, `queryFirst`, `scalar`, `execute`, `executeBatch`, `transaction`) |
| Opening | `LadybugDriver(path: ..., readOnly: ..., bufferPoolSize: ...)` or `LadybugDriver.memory()` |
| Command wire | the Cypher text as is in the `sql` argument; `params` is a JSON **object** of named parameters. Without parameters the text may be a script of several statements |
| Value wire | the same tagged objects as `anaki_neo4j` (`node`, `relationship`, `path`, `date`, `dateTime`, `duration`, `bytes`, `float`), plus `internalId` and `bigInt` |
| Transactions | ✓ explicit (`transaction()`), schema statements included; auto-commit otherwise |
| `execute` result | none: the engine reports no change count |
| Reused from `anaki_orm` | exceptions, `RowAdapter` |
| Rust crate | lbug `=0.24.0`, linking the engine's prebuilt static library (feature `ladybug`) |
| Platforms | macOS 13.3+ and Linux glibc 2.28+, arm64 and x64. No Windows yet |

```dart
final graph = AnakiLadybug(LadybugDriver(path: 'social.lbug'));
await graph.open();
await graph.execute('CREATE NODE TABLE IF NOT EXISTS Person(name STRING PRIMARY KEY)');
await graph.execute(r'CREATE (:Person {name: $name})', {'name': 'Ana'});
final rows = await graph.query(r'MATCH (p:Person {name: $name}) RETURN p', {'name': 'Ana'});
final ana = rows.first['p'] as LadybugNode;
await graph.close();
```

Notes:

- The schema comes first: `CREATE NODE TABLE` (with a `PRIMARY KEY`) and
  `CREATE REL TABLE (FROM ... TO ...)` before any data. A node has exactly
  one label, its table.
- Node ids are the engine's internal id as text, `table:offset`. The engine
  exposes no relationship id, so the connector builds a stable key
  (`start>end:TYPE` plus a digest of the properties).
- Row keys keep the order of the `RETURN` clause.
- One process holds one open database, and one process at a time may open a
  file for writing; any number may open it read-only. Calls are synchronous:
  they block the calling isolate.
- A statement that fails inside a transaction ends it. The engine rolls the
  transaction back and would run whatever comes next in auto-commit mode, so
  the connector refuses further statements until the transaction is rolled
  back.
- The engine version is pinned (crate, `rust/.cargo/config.toml` and
  `scripts/build_native.sh` move together) because the file format follows
  it. The build is different from the other drivers: see
  [build.md](./build.md), section 2.4.
- Tests need nothing running: `cargo test --features ladybug` in `rust/` and
  `dart test packages/anaki_ladybug`. A seed for the Cockpit test
  environment is in `dbtest/init/ladybug/seed.cypher`.

### Grafeo

`anaki_grafeo` is the third Cypher client, for
[Grafeo](https://github.com/GrafeoDB/grafeo), an embedded property graph
database written in Rust. Like LadybugDB the engine is linked into the
driver's native library and the graph is one local file; like Neo4j it needs
no schema, a node can carry several labels and ids are integers. Being pure
Rust, it is built for every platform the network drivers are, Windows
included.

| | `anaki_grafeo` |
|---|---|
| Entry point | `AnakiGrafeo` (`query`, `queryFirst`, `scalar`, `execute`, `executeBatch`, `transaction`) |
| Opening | `GrafeoDriver(path: ..., readOnly: ..., memoryLimit: ..., queryTimeout: ..., syncOnCommit: ...)` or `GrafeoDriver.memory()` |
| Command wire | the Cypher text as is in the `sql` argument; `params` is a JSON **object** of named parameters. Without parameters the text may be a script of several statements |
| Value wire | exactly the tagged objects of `anaki_neo4j` (`node`, `relationship`, `path`, `date`, `localTime`, `time`, `localDateTime`, `dateTime`, `duration`, `point`, `bytes`, `float`), with integer ids |
| Transactions | ✓ explicit (`transaction()`), nestable; auto-commit otherwise |
| `execute` result | the total of what changed (nodes and relationships created and deleted, properties set, labels added and removed) |
| Reused from `anaki_orm` | exceptions, `RowAdapter` |
| Rust crate | grafeo `=0.6.4`, pure Rust (feature `grafeo`) |
| Platforms | macOS, Linux (glibc 2.30+) and Windows, like the network drivers |

```dart
final graph = AnakiGrafeo(GrafeoDriver(path: 'social.grafeo'));
await graph.open();
await graph.execute(r'CREATE (:Person {name: $name})', {'name': 'Ana'});
final rows = await graph.query(r'MATCH (p:Person {name: $name}) RETURN p', {'name': 'Ana'});
final ana = rows.first['p'] as GrafeoNode;
await graph.close();
```

Notes:

- No schema. `CREATE INDEX` and `CREATE CONSTRAINT` are optional;
  `CALL db.labels()`, `CALL db.relationshipTypes()`, `CALL db.propertyKeys()`,
  `SHOW INDEXES` and `SHOW CONSTRAINTS` say what a graph holds.
- The engine hands nodes and relationships over as maps and tells them apart
  by the type of the result column. The connector follows that type, at the
  top of a column or inside a list or a map, so a map a query builds is never
  mistaken for a node.
- Row keys keep the order of the `RETURN` clause; properties, map keys and
  labels come sorted by name.
- One process holds one open database. Across processes a file has one
  writer or several readers, never both: the engine locks the file and the
  open that loses fails with `GRAFEO-S004`. Calls are synchronous: they block
  the calling isolate.
- A statement that fails inside a transaction undoes only itself and the
  transaction goes on. A transaction begun inside another is a savepoint of
  the outer one, which is what `executeBatch` uses inside `transaction()`.
- The engine's Cypher takes one statement per call and has no `BEGIN` or
  `COMMIT` statements. The connector splits scripts (the splitter is shared
  with the Ladybug connector, `rust/src/cypher_script.rs`) and routes
  `BEGIN`, `COMMIT` and `ROLLBACK` to the session.
- Errors carry the engine's code in `details` (`GRAFEO-Q001`, `GRAFEO-T003`,
  `GRAFEO-S004`...).
- The engine version is pinned: it is at 0.x, and it needs Rust 1.100 or
  newer, more than the other drivers. See [build.md](./build.md),
  section 2.5.
- Tests need nothing running: `cargo +1.100.1 test --features grafeo` in
  `rust/` (plain `cargo test` when the default toolchain is new enough) and
  `dart test packages/anaki_grafeo`. A seed for the Cockpit test environment
  is in `dbtest/init/grafeo/seed.cypher`.

---

## 7. AnakiDriver Interface

All drivers implement this interface:

```dart
abstract class AnakiDriver {
  SqlDialect get dialect => SqlDialect.generic;
  
  Future<void> rawOpen();
  Future<void> rawClose();
  Future<List<Map<String, dynamic>>> rawQuery(String sql, Map<String, dynamic>? params);
  Future<int> rawExecute(String sql, Map<String, dynamic>? params);
  Future<int> rawExecuteBatch(String sql, List<Map<String, dynamic>> paramsList);
  Future<void> rawBeginTransaction();
  Future<void> rawCommit();
  Future<void> rawRollback();
  Future<bool> rawPing();
}
```

---

## 8. Creating a New Driver

### 8.1 Checklist

- [ ] Implement `DatabaseConnector` trait in Rust
- [ ] Add feature flag in `Cargo.toml`
- [ ] Register in `lib.rs` with `#[cfg(feature = "...")]`
- [ ] Create Dart package `anaki_<driver>/`
- [ ] Implement `AnakiDriver` in Dart
- [ ] Create FFI bindings
- [ ] Add to build script
- [ ] Write integration tests
- [ ] Compile binaries for all platforms

### 8.2 Rust Structure

```rust
// rust/src/newdb.rs
use crate::connector::DatabaseConnector;
use crate::error::AnakiError;

pub struct NewDbConnector {
    // ...
}

#[async_trait::async_trait]
impl DatabaseConnector for NewDbConnector {
    async fn open(config_json: &str) -> Result<Self, AnakiError> { ... }
    async fn close(&self) -> Result<(), AnakiError> { ... }
    async fn query(&self, sql: &str, params_json: &str) -> Result<Vec<...>, AnakiError> { ... }
    async fn execute(&self, sql: &str, params_json: &str) -> Result<u64, AnakiError> { ... }
    async fn execute_batch(&self, sql: &str, params_list_json: &str) -> Result<u64, AnakiError> { ... }
    async fn begin_transaction(&self) -> Result<(), AnakiError> { ... }
    async fn commit(&self) -> Result<(), AnakiError> { ... }
    async fn rollback(&self) -> Result<(), AnakiError> { ... }
    async fn ping(&self) -> Result<bool, AnakiError> { ... }
}
```

### 8.3 Dart Structure

```dart
// packages/anaki_newdb/lib/src/newdb_driver.dart
class NewDbDriver implements AnakiDriver {
  @override
  SqlDialect get dialect => SqlDialect.generic;  // ... or specific
  
  @override
  Future<void> rawOpen() async { ... }
  
  @override
  Future<void> rawClose() async { ... }
  
  // ... other methods
}
```

---

## 9. Native Binaries

### 9.1 Location

Each driver package contains pre-compiled binaries in `native_libs/`:

```
anaki_sqlite/native_libs/
├── libanaki_sqlite-darwin-arm64.dylib  # macOS ARM
├── libanaki_sqlite-darwin-x64.dylib    # macOS Intel
├── libanaki_sqlite-linux-x64.so        # Linux x64
└── anaki_sqlite-windows-x64.dll        # Windows x64
```

### 9.2 Compilation

```bash
# Specific driver (local)
./scripts/build_native.sh sqlite --local

# Specific driver (all platforms)
./scripts/build_native.sh sqlite

# All drivers
./scripts/build_native.sh all
```

### 9.3 Loading

The driver attempts to load the native library from multiple locations:

1. Next to the executable
2. Current directory
3. `native_libs/` (platform-specific name)
4. `native_libs/` (generic name)
5. Package path (for `path:` dependencies)
6. System default

---

## 10. Dialect Comparison

| Feature | SQLite | PostgreSQL | MySQL | MSSQL |
|---------|--------|------------|-------|-------|
| Auto-increment | `INTEGER PRIMARY KEY AUTOINCREMENT` | `SERIAL` | `AUTO_INCREMENT` | `IDENTITY(1,1)` |
| Pagination | `LIMIT/OFFSET` | `LIMIT/OFFSET` | `LIMIT/OFFSET` | `OFFSET/FETCH` |
| Boolean | `INTEGER` (0/1) | `BOOLEAN` | `TINYINT(1)` | `BIT` |
| String concat | `\|\|` | `\|\|` | `CONCAT()` | `+` |
| Current time | `CURRENT_TIMESTAMP` | `NOW()` | `NOW()` | `GETDATE()` |
| IF NOT EXISTS | ✅ | ✅ | ✅ | ❌ (use `IF NOT EXISTS (SELECT...)`) |

---

## 11. Troubleshooting

### 11.1 Library not found

```
ConnectionException: Failed to load native library: libanaki_sqlite.dylib
```

**Solutions:**
1. Check if the binary exists in `native_libs/`
2. Run `./scripts/build_native.sh sqlite --local`
3. For AOT, copy the binary next to the executable

### 11.2 Connection refused

```
ConnectionException: Connection refused
```

**Solutions:**
1. Check if the database is running
2. Confirm host/port
3. Check firewall/network

### 11.3 MSSQL: ORDER BY mandatory

```
QueryException: ORDER BY is mandatory for OFFSET/FETCH
```

**Solution:** Add `ORDER BY` to paginated queries for MSSQL.

### 11.4 MSSQL: Database does not exist

```
ConnectionException: Cannot open database "myapp"
```

**Solution:** Create the database manually before connecting:
```sql
CREATE DATABASE myapp;
```

---

## 12. References

- [Specification (SDD)](./spec.md)
- [Architecture](./architecture.md)
- [API Reference](./api.md)
- [Docker AOT Deployment](./docker-aot.md)
