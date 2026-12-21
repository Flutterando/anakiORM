/// LadybugDB embedded graph client for AnakiORM.
///
/// LadybugDB is a property graph database that runs inside the process and
/// keeps its data in one local file: no server, no network, no credentials.
/// It is queried with Cypher.
///
/// Unlike the SQL drivers, this package does not implement `AnakiDriver` and
/// is not used through `AnakiDb`. It provides a dedicated client with the
/// same shape:
///
/// ```dart
/// final graph = AnakiLadybug(LadybugDriver(path: 'social.lbug'));
/// await graph.open();
///
/// await graph.execute(
///   'CREATE NODE TABLE IF NOT EXISTS Person(name STRING PRIMARY KEY)',
/// );
/// await graph.execute(r'CREATE (:Person {name: $name})', {'name': 'Ana'});
///
/// final rows = await graph.query(
///   r'MATCH (p:Person {name: $name}) RETURN p',
///   {'name': 'Ana'},
/// );
/// final ana = rows.first['p'] as LadybugNode;
///
/// await graph.close();
/// ```
library anaki_ladybug;

export 'src/ladybug_client.dart';
export 'src/ladybug_codec.dart';
export 'src/ladybug_driver.dart';
export 'src/ladybug_driver_base.dart';
export 'src/ladybug_types.dart';
