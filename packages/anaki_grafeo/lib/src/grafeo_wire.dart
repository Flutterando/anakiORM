import 'package:anaki_orm/anaki_orm.dart';

/// Throws the appropriate exception if [response] carries an error.
///
/// [cypher] is the statement that was run and is exposed via
/// [QueryException.sql] for debugging; parameter values are never part of
/// it. For an error raised by the engine, `details` holds its code
/// (`GRAFEO-Q001` for a syntax error, `GRAFEO-T003` for a write on a
/// read-only database, `GRAFEO-S004` for a file another process holds...).
void checkWireError(Map<String, dynamic> response, {String? cypher}) {
  if (!response.containsKey('error')) return;

  final error = response['error'] as Map<String, dynamic>;
  final code = error['code'] as String;
  final message = error['message'] as String;
  final details = error['details'] as String?;

  switch (code) {
    case 'CONNECTION_ERROR':
      throw ConnectionException(message, details: details);
    case 'QUERY_ERROR':
      throw QueryException(message, sql: cypher, details: details);
    case 'TRANSACTION_ERROR':
      throw TransactionException(message, details: details);
    default:
      throw AnakiException(message, details: details);
  }
}
