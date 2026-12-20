import 'package:anaki_orm/anaki_orm.dart';

import 'neo4j_codec.dart';
import 'neo4j_driver_base.dart';

/// Main entry point for AnakiORM Neo4j operations.
///
/// ```dart
/// final neo4j = AnakiNeo4j(
///   Neo4jDriver(host: 'localhost', username: 'neo4j', password: 'secret'),
/// );
/// await neo4j.open();
///
/// await neo4j.execute(
///   r'CREATE (:User {name: $name, createdAt: $at})',
///   {'name': 'Ana', 'at': DateTime.now()},
/// );
///
/// final rows = await neo4j.query(
///   r'MATCH (u:User)-[:FOLLOWS]->(f) WHERE u.name = $name RETURN f',
///   {'name': 'Ana'},
/// );
/// final followed = rows.map((r) => r['f'] as Neo4jNode);
///
/// await neo4j.transaction((tx) async {
///   await tx.execute(r'MATCH (a:Account {id: $id}) SET a.balance = a.balance - 100', {'id': 1});
///   await tx.execute(r'MATCH (a:Account {id: $id}) SET a.balance = a.balance + 100', {'id': 2});
/// });
///
/// await neo4j.close();
/// ```
///
/// Statements are Cypher with named parameters (`$name`). Outside
/// [transaction] each one runs in its own auto-commit transaction.
class AnakiNeo4j {
  final Neo4jDriverBase _driver;
  final RowAdapter? _adapter;
  final bool _codec;
  bool _isOpen = false;

  /// Creates the client over [driver].
  ///
  /// [typedCodec] (default true) converts graph, temporal and spatial values
  /// to and from the `Neo4j*` types and [DateTime] at the boundary; disable
  /// it to work with the raw tagged maps (`{'$type': 'node', ...}`) yourself.
  AnakiNeo4j(
    Neo4jDriverBase driver, {
    bool typedCodec = true,
    RowAdapter? adapter,
  })  : _driver = driver,
        _codec = typedCodec,
        _adapter = adapter;

  /// Whether the connection is currently open.
  bool get isOpen => _isOpen;

  /// Opens the connection, checking the address, the credentials and the
  /// database.
  Future<void> open() async {
    await _driver.rawOpen();
    _isOpen = true;
  }

  /// Closes the connection. A transaction left open is rolled back.
  Future<void> close() async {
    await _driver.rawClose();
    _isOpen = false;
  }

  /// Checks if the connection is alive.
  Future<bool> ping() async {
    _ensureOpen();
    return _driver.rawPing();
  }

  /// Runs [cypher] and returns its rows.
  ///
  /// Each row is a map keyed by `RETURN` column name; use `AS` to name
  /// expressions (`RETURN count(n) AS total`). The order of the keys is
  /// alphabetical, not the order of the `RETURN` clause.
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
  /// with more there is no telling which one is "the first".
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

  /// Runs [cypher] for its effects and returns how many changes it made.
  ///
  /// The number is the total of the statement's counters: nodes and
  /// relationships created or deleted, properties set, labels added or
  /// removed, and schema changes. `CREATE (:User {name: 'Ana'})` counts 3
  /// (a node, a label, a property). Zero means nothing changed.
  Future<int> execute(String cypher, [Map<String, dynamic>? params]) async {
    _ensureOpen();
    return _driver.rawExecute(cypher, _encode(params));
  }

  /// Runs [cypher] once per entry of [paramsList] and returns the total
  /// number of changes (see [execute]).
  ///
  /// All or nothing: the entries share one transaction, which is the
  /// surrounding [transaction] when there is one. For large volumes a single
  /// statement with `UNWIND $rows AS row` is faster.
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
  /// Transactions do not nest, and the connection is shared: do not run
  /// statements outside [action] while it is in flight. Statements that
  /// Neo4j only allows in auto-commit mode (`CALL { ... } IN TRANSACTIONS`)
  /// must be run outside of it.
  Future<T> transaction<T>(Future<T> Function(AnakiNeo4j tx) action) async {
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
    return _codec ? neo4jEncodeParams(params) : params;
  }

  Map<String, dynamic> _decodeRow(Map<String, dynamic> row) {
    if (!_codec) return row;
    // Row keys are column names: only the values are decoded, so a column
    // that happens to be called `$type` is not mistaken for a typed value.
    return row.map((key, value) => MapEntry(key, neo4jDecode(value)));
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
