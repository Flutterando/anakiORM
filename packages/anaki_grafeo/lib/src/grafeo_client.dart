import 'package:anaki_orm/anaki_orm.dart';

import 'grafeo_codec.dart';
import 'grafeo_driver_base.dart';

/// Main entry point for AnakiORM Grafeo operations.
///
/// ```dart
/// final graph = AnakiGrafeo(GrafeoDriver(path: 'data/social.grafeo'));
/// await graph.open();
///
/// await graph.execute(
///   r'CREATE (:Person {name: $name, age: $age})',
///   {'name': 'Ana', 'age': 31},
/// );
/// await graph.execute(
///   r'''
///   MATCH (a:Person {name: $a}), (b:Person {name: $b})
///   CREATE (a)-[:FOLLOWS {since: $since}]->(b)
///   ''',
///   {'a': 'Ana', 'b': 'Bia', 'since': GrafeoDate(2024, 3, 1)},
/// );
///
/// final rows = await graph.query(
///   r'MATCH (p:Person)-[:FOLLOWS]->(f) WHERE p.name = $name RETURN f',
///   {'name': 'Ana'},
/// );
/// final followed = rows.map((r) => r['f'] as GrafeoNode);
///
/// await graph.close();
/// ```
///
/// Statements are Cypher with named parameters (`$name`). There is no
/// schema to declare: labels, relationship types and properties exist once
/// something uses them. Outside [transaction] each statement commits on its
/// own.
///
/// The calls return futures, but the work happens on the calling isolate:
/// a statement that takes a second blocks that isolate for a second.
class AnakiGrafeo {
  final GrafeoDriverBase _driver;
  final RowAdapter? _adapter;
  final bool _codec;
  bool _isOpen = false;

  /// Creates the client over [driver].
  ///
  /// [typedCodec] (default true) converts graph and temporal values to and
  /// from the `Grafeo*` types, [DateTime] and [Duration] at the boundary;
  /// disable it to work with the raw tagged maps (`{'$type': 'node', ...}`)
  /// yourself.
  AnakiGrafeo(
    GrafeoDriverBase driver, {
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
  /// Index and constraint statements answer with one row holding a message
  /// (`{'result': "Created property index 'person_name'"}`); statements that
  /// only write (`CREATE`, `SET`, `DELETE` without `RETURN`) answer with no
  /// rows.
  ///
  /// Without [params], [cypher] may hold several statements separated by
  /// `;`: the rows are those of the last one. See [execute].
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

  /// Runs [cypher] for its effects and returns the total of what it
  /// changed.
  ///
  /// Cypher has no single "rows affected": the number is the sum of the
  /// nodes and relationships created and deleted, the properties set and
  /// the labels added and removed. `CREATE (:Person {name: 'Ana'})` counts
  /// 3 (a node, a label, a property). It tells whether a statement did
  /// something; to count one particular thing, ask for it with `RETURN` and
  /// use [query].
  ///
  /// Without [params], [cypher] may hold several statements separated by
  /// `;`, which is how a seed script is applied in one call. They run in
  /// order and the first one that fails stops the script and is the error
  /// thrown. Each statement commits on its own, so what ran before the
  /// failure stays: wrap the call in [transaction] for all or nothing.
  /// `BEGIN`, `COMMIT` and `ROLLBACK` written as statements of a script
  /// open and end a transaction as the calls of this class do.
  Future<int> execute(String cypher, [Map<String, dynamic>? params]) async {
    _ensureOpen();
    return _driver.rawExecute(cypher, _encode(params));
  }

  /// Runs [cypher] once per entry of [paramsList] and returns the total of
  /// what the runs changed (see [execute]).
  ///
  /// All or nothing: a run that fails undoes the ones before it. Inside
  /// [transaction] the batch is a step of that transaction: its failure
  /// undoes the batch alone, and the transaction decides the rest. For
  /// large volumes a single statement with `UNWIND $rows AS row` is faster.
  Future<int> executeBatch(
    String cypher,
    List<Map<String, dynamic>> paramsList,
  ) async {
    _ensureOpen();
    if (paramsList.isEmpty) return 0;
    return _driver.rawExecuteBatch(
      cypher,
      [for (final params in paramsList) _encode(params)],
    );
  }

  /// Executes operations within an explicit transaction.
  ///
  /// If the callback completes successfully, the transaction is committed
  /// and its result returned. If an exception is thrown, the transaction is
  /// rolled back and the exception is rethrown.
  ///
  /// A statement that fails undoes only itself: the transaction stays open,
  /// so [action] may catch the failure and carry on, and what it did before
  /// is still there to be committed.
  ///
  /// A [transaction] inside another is a step of the outer one: when it
  /// throws, only its own work is undone, and when it completes, its work
  /// is kept or discarded with the outer one.
  ///
  /// The database has a single connection: do not run statements outside
  /// [action] while it is in flight, they would be part of it.
  Future<T> transaction<T>(Future<T> Function(AnakiGrafeo tx) action) async {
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
    return _codec ? grafeoEncodeParams(params) : params;
  }

  Map<String, dynamic> _decodeRow(Map<String, dynamic> row) {
    if (!_codec) return row;
    // Row keys are column names: only the values are decoded, so a column
    // that happens to be called `$type` is not mistaken for a typed value.
    return row.map((key, value) => MapEntry(key, grafeoDecode(value)));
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
