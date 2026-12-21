/// Low-level driver contract for the Grafeo client.
///
/// Statements are plain Cypher with a map of named parameters, already
/// encoded to JSON-safe values (see `grafeoEncode`); rows come back as raw
/// JSON maps (see `grafeoDecode`). Implemented by `GrafeoDriver` (FFI) and
/// by in-memory fakes in tests.
abstract class GrafeoDriverBase {
  /// Opens the database.
  Future<void> rawOpen();

  /// Closes the database and releases its file.
  Future<void> rawClose();

  /// Checks that the database answers.
  Future<bool> rawPing();

  /// Runs [cypher] and returns its rows, keyed by `RETURN` column name.
  /// Without parameters it may be a script of several statements; the rows
  /// are those of the last one.
  Future<List<Map<String, dynamic>>> rawQuery(
    String cypher,
    Map<String, dynamic> params,
  );

  /// Runs [cypher] and returns the total of what it changed (nodes and
  /// relationships created and deleted, properties set, labels added and
  /// removed).
  Future<int> rawExecute(String cypher, Map<String, dynamic> params);

  /// Runs [cypher] once per entry of [paramsList], all or nothing, and
  /// returns the total of what the runs changed.
  Future<int> rawExecuteBatch(
    String cypher,
    List<Map<String, dynamic>> paramsList,
  );

  /// Begins an explicit transaction; inside one, a nested one.
  Future<void> rawBeginTransaction();

  /// Commits the current transaction.
  Future<void> rawCommit();

  /// Rolls back the current transaction.
  Future<void> rawRollback();
}
