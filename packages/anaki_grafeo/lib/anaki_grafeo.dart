/// Grafeo embedded graph client for AnakiORM.
///
/// Grafeo is a property graph database that runs inside the process and
/// keeps its data in one local file: no server, no network, no credentials.
/// It is queried with Cypher and needs no schema.
///
/// Unlike the SQL drivers, this package does not implement `AnakiDriver` and
/// is not used through `AnakiDb`. It provides a dedicated client with the
/// same shape:
///
/// ```dart
/// final graph = AnakiGrafeo(GrafeoDriver(path: 'social.grafeo'));
/// await graph.open();
///
/// await graph.execute(r'CREATE (:Person {name: $name})', {'name': 'Ana'});
///
/// final rows = await graph.query(
///   r'MATCH (p:Person {name: $name}) RETURN p',
///   {'name': 'Ana'},
/// );
/// final ana = rows.first['p'] as GrafeoNode;
///
/// await graph.close();
/// ```
library anaki_grafeo;

export 'src/grafeo_client.dart';
export 'src/grafeo_codec.dart';
export 'src/grafeo_driver.dart';
export 'src/grafeo_driver_base.dart';
export 'src/grafeo_types.dart';
