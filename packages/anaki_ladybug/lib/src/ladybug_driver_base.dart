/// Low-level driver contract for the Ladybug client.
///
/// Statements are plain Cypher with a map of named parameters, already
/// encoded to JSON-safe values (see `ladybugEncode`); rows come back as raw
/// JSON maps (see `ladybugDecode`). Implemented by `LadybugDriver` (FFI) and
/// by in-memory fakes in tests.
abstract class LadybugDriverBase {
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

  /// Runs [cypher] for its effects. The engine reports no change count.
  Future<void> rawExecute(String cypher, Map<String, dynamic> params);

  /// Runs [cypher] once per entry of [paramsList], all or nothing.
  Future<void> rawExecuteBatch(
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
