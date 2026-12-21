# Changelog

## 0.1.0

- Initial release: Grafeo client (`AnakiGrafeo`) over the AnakiORM native Rust connector. Grafeo is an embedded property graph database written in Rust: Cypher on a local file, no server, no schema to declare.
- `GrafeoDriver(path: ...)` with `readOnly`, `memoryLimit`, `queryTimeout`, `syncOnCommit`; `GrafeoDriver.memory()` for an in-memory database.
- Cypher with named parameters: `query`, `queryFirst`, `scalar`, `execute`, `executeBatch`. `execute` returns the total of what changed. Without parameters a call may carry a script of several statements.
- Explicit transactions via `transaction()`; one inside another is a step of the outer one. Auto-commit otherwise.
- Typed graph and temporal values, the same shapes as `anaki_neo4j`: `GrafeoNode`, `GrafeoRelationship`, `GrafeoPath`, `GrafeoDate`, `GrafeoTime`, `GrafeoLocalDateTime`, `GrafeoDuration`, `GrafeoPoint`, plus `DateTime` and `Uint8List`. With `typedCodec: false` the raw tagged maps use the same format as `anaki_neo4j`.
- Engine 0.6.4. Native libraries for macOS (arm64, x64), Linux (arm64, x64; glibc 2.30 or newer) and Windows (x64).
