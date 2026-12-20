# Changelog

## 0.1.0

- Initial release: Neo4j client (`AnakiNeo4j`) over the AnakiORM native Rust connector, speaking Bolt 4.4.
- Cypher with named parameters: `query`, `queryFirst`, `scalar`, `execute`, `executeBatch`.
- Explicit transactions via `transaction()`; auto-commit (implicit) transactions otherwise.
- Typed graph, temporal and spatial values: `Neo4jNode`, `Neo4jRelationship`, `Neo4jPath`, `Neo4jDate`, `Neo4jTime`, `Neo4jLocalDateTime`, `Neo4jDuration`, `Neo4jPoint`, plus `DateTime`, `Duration` and `Uint8List`.
- TLS (`bolt+s`) with optional certificate verification bypass (`bolt+ssc`).
