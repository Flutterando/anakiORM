# Changelog

## 0.1.0

- Initial release: LadybugDB client (`AnakiLadybug`) over the AnakiORM native Rust connector. LadybugDB is an embedded graph database (the community continuation of Kuzu): Cypher on a local file, no server.
- `LadybugDriver(path: ...)` with `readOnly`, `bufferPoolSize`, `maxThreads`, `maxDbSize`, `queryTimeout`; `LadybugDriver.memory()` for an in-memory database.
- Cypher with named parameters: `query`, `queryFirst`, `scalar`, `execute`, `executeBatch`. Without parameters a call may carry a script of several statements.
- Explicit transactions via `transaction()`, schema statements included; auto-commit otherwise.
- Typed graph and temporal values: `LadybugNode`, `LadybugRelationship`, `LadybugPath`, `LadybugDate`, `LadybugInternalId`, plus `DateTime`, `Duration`, `BigInt` and `Uint8List`. With `typedCodec: false` the raw tagged maps use the same format as `anaki_neo4j`.
- Engine 0.24.0 (storage version 55). Native libraries for macOS (arm64, x64; 13.3 or newer) and Linux (arm64, x64; glibc 2.28 or newer). Windows is not supported yet.
