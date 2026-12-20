/// Low-level driver contract for the Neo4j client.
///
/// Statements are plain Cypher with a map of named parameters, already
/// encoded to JSON-safe values (see `neo4jEncode`); rows come back as raw
/// JSON maps (see `neo4jDecode`). Implemented by `Neo4jDriver` (FFI) and by
/// in-memory fakes in tests.
abstract class Neo4jDriverBase {
  /// Opens the connection.
  Future<void> rawOpen();

  /// Closes the connection and releases resources.
  Future<void> rawClose();

  /// Checks if the connection is alive.
  Future<bool> rawPing();

  /// Runs [cypher] and returns its rows, keyed by `RETURN` column name.
  Future<List<Map<String, dynamic>>> rawQuery(
    String cypher,
    Map<String, dynamic> params,
  );

  /// Runs [cypher] for its effects and returns how many changes it made.
  Future<int> rawExecute(String cypher, Map<String, dynamic> params);

  /// Runs [cypher] once per entry of [paramsList], all or nothing, and
  /// returns the total number of changes.
  Future<int> rawExecuteBatch(
    String cypher,
    List<Map<String, dynamic>> paramsList,
  );

  /// Begins an explicit transaction.
  Future<void> rawBeginTransaction();

  /// Commits the current transaction.
  Future<void> rawCommit();

  /// Rolls back the current transaction.
  Future<void> rawRollback();
}
