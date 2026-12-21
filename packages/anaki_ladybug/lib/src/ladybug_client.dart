import 'package:anaki_orm/anaki_orm.dart';

import 'ladybug_codec.dart';
import 'ladybug_driver_base.dart';

/// Main entry point for AnakiORM LadybugDB operations.
///
/// ```dart
/// final graph = AnakiLadybug(
///   LadybugDriver(path: 'data/social.lbug', bufferPoolSize: 256 * 1024 * 1024),
/// );
/// await graph.open();
///
/// await graph.execute('''
///   CREATE NODE TABLE IF NOT EXISTS Person(name STRING PRIMARY KEY, age INT64);
///   CREATE REL TABLE IF NOT EXISTS FOLLOWS(FROM Person TO Person, since DATE);
/// ''');
///
/// await graph.execute(
///   r'CREATE (:Person {name: $name, age: $age})',
///   {'name': 'Ana', 'age': 31},
/// );
///
/// final rows = await graph.query(
///   r'MATCH (p:Person)-[:FOLLOWS]->(f) WHERE p.name = $name RETURN f',
///   {'name': 'Ana'},
/// );
/// final followed = rows.map((r) => r['f'] as LadybugNode);
///
/// await graph.close();
/// ```
///
/// Statements are Cypher with named parameters (`$name`). Outside
/// [transaction] each one commits on its own.
///
/// The calls return futures, but the work happens on the calling isolate:
/// a statement that takes a second blocks that isolate for a second.
class AnakiLadybug {
  final LadybugDriverBase _driver;
  final RowAdapter? _adapter;
  final bool _codec;
  bool _isOpen = false;

  /// Creates the client over [driver].
  ///
  /// [typedCodec] (default true) converts graph and temporal values to and
  /// from the `Ladybug*` types, [DateTime], [Duration] and [BigInt] at the
  /// boundary; disable it to work with the raw tagged maps
  /// (`{'$type': 'node', ...}`) yourself.
  AnakiLadybug(
    LadybugDriverBase driver, {
    bool typedCodec = true,
    RowAdapter? adapter,
  })  : _driver = driver,
        _codec = typedCodec,
        _adapter = adapter;

  /// Whether the database is currently open.
  bool get isOpen => _isOpen;

  /// Opens the database, creating its file when it does not exist (unless
  /// the driver is read-only).
  ///
  /// A process holds one open database: opening closes whichever other
  /// client of this package was open, and that client's calls then fail
  /// with a [ConnectionException].
  Future<void> open() async {
    await _driver.rawOpen();
    _isOpen = true;
  }

  /// Closes the database and releases its file. A transaction left open is
  /// rolled back. Closing a client that is not open does nothing.
  Future<void> close() async {
    await _driver.rawClose();
    _isOpen = false;
  }

  /// Checks that the database answers.
  Future<bool> ping() async {
    _ensureOpen();
    return _driver.rawPing();
  }

  /// Runs [cypher] and returns its rows.
  ///
  /// Each row is a map keyed by `RETURN` column name, in the order of the
  /// `RETURN` clause; use `AS` to name expressions
  /// (`RETURN count(n) AS total`).
  ///
  /// Schema statements answer with one row holding a message
  /// (`{'result': 'Table Person has been created.'}`); statements that only
  /// write (`CREATE`, `SET`, `DELETE` without `RETURN`) answer with no rows.
  ///
  /// Rows are converted with [map] when given, otherwise with the client's
  /// [RowAdapter] when `T` is a custom type.
  Future<List<T>> query<T>(
    String cypher, [
    Map<String, dynamic>? params,
    T Function(Map<String, dynamic>)? map,
  ]) async {
    _ensureOpen();
    final rows = await _driver.rawQuery(cypher, _encode(params));
    return _mapRows(rows.map(_decodeRow).toList(), map);
  }

  /// Runs [cypher] and returns its first row, or `null` when there is none.
  ///
  /// The statement is not limited for you: add `LIMIT 1` when it could
  /// return many rows.
  Future<T?> queryFirst<T>(
    String cypher, [
    Map<String, dynamic>? params,
    T Function(Map<String, dynamic>)? map,
  ]) async {
    final rows = await query<T>(cypher, params, map);
    return rows.isEmpty ? null : rows.first;
  }

  /// Runs [cypher] and returns the single value of its first row, or `null`
  /// when there is no row.
  ///
  /// The statement must return exactly one column (`RETURN count(n)`):
  /// with more there is no telling which one is meant.
  Future<T?> scalar<T>(String cypher, [Map<String, dynamic>? params]) async {
    final row = await queryFirst<Map<String, dynamic>>(cypher, params);
    if (row == null) return null;
    if (row.length != 1) {
      throw StateError(
        'scalar() needs a statement with exactly one RETURN column, '
        'got ${row.length}: ${row.keys.join(', ')}',
      );
    }
    return row.values.first as T?;
  }

  /// Runs [cypher] for its effects.
  ///
  /// Nothing is returned because the engine reports no change count. To
  /// learn what a statement touched, ask it: end it with a `RETURN` and use
  /// [query] (`... SET p.age = 32 RETURN count(p) AS updated`).
  ///
  /// Without [params], [cypher] may hold several statements separated by
  /// `;`, which is how a schema or a seed script is applied in one call.
  /// They run in order and the first one that fails stops the script and is
  /// the error thrown. Each statement commits on its own, so what ran before
  /// the failure stays: wrap the call in [transaction] for all or nothing.
  /// ([query] takes a script too, and returns the rows of its last
  /// statement.)
  Future<void> execute(String cypher, [Map<String, dynamic>? params]) async {
    _ensureOpen();
    await _driver.rawExecute(cypher, _encode(params));
  }

  /// Runs [cypher] once per entry of [paramsList].
  ///
  /// All or nothing: the entries share one transaction, which is the
  /// surrounding [transaction] when there is one. For large volumes a single
  /// statement with `UNWIND $rows AS row`, or `COPY ... FROM` a file, is
  /// faster.
  Future<void> executeBatch(
    String cypher,
    List<Map<String, dynamic>> paramsList,
  ) async {
    _ensureOpen();
    if (paramsList.isEmpty) return;
    await _driver.rawExecuteBatch(
      cypher,
      [for (final params in paramsList) _encode(params)],
    );
  }

  /// Executes operations within an explicit transaction.
  ///
  /// If the callback completes successfully, the transaction is committed
  /// and its result returned. If an exception is thrown, the transaction is
  /// rolled back and the exception is rethrown. Schema statements take part
  /// in it: a `CREATE NODE TABLE` rolled back leaves no table.
  ///
  /// A statement that fails ends the transaction on the spot: everything it
  /// did is rolled back, and any statement [action] still tries to run in it
  /// throws a [TransactionException]. Catching the failure inside [action]
  /// and carrying on is therefore not possible; let it propagate.
  ///
  /// Transactions do not nest, and the database has a single connection: do
  /// not run statements outside [action] while it is in flight.
  Future<T> transaction<T>(Future<T> Function(AnakiLadybug tx) action) async {
    _ensureOpen();
    await _driver.rawBeginTransaction();
    final T result;
    try {
      result = await action(this);
    } catch (e) {
      try {
        await _driver.rawRollback();
      } catch (rollbackError) {
        throw TransactionException(
          'Transaction rollback failed',
          details: 'Original error: $e\nRollback error: $rollbackError',
        );
      }
      rethrow;
    }
    // Outside the try: a commit that fails has already ended the
    // transaction, so there is nothing left to roll back.
    await _driver.rawCommit();
    return result;
  }

  void _ensureOpen() {
    if (!_isOpen) {
      throw const NotConnectedException();
    }
  }

  Map<String, dynamic> _encode(Map<String, dynamic>? params) {
    if (params == null) return const {};
    return _codec ? ladybugEncodeParams(params) : params;
  }

  Map<String, dynamic> _decodeRow(Map<String, dynamic> row) {
    if (!_codec) return row;
    // Row keys are column names: only the values are decoded, so a column
    // that happens to be called `$type` is not mistaken for a typed value.
    return row.map((key, value) => MapEntry(key, ladybugDecode(value)));
  }

  List<T> _mapRows<T>(
    List<Map<String, dynamic>> rows,
    T Function(Map<String, dynamic>)? map,
  ) {
    if (map != null) return rows.map(map).toList();
    final adapter = _adapter;
    if (adapter != null && T != dynamic && T != Map<String, dynamic>) {
      return rows.map((r) => adapter.fromJson<T>(r)).toList();
    }
    return rows as List<T>;
  }
}
