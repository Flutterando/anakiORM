/// Neo4j graph client for AnakiORM.
///
/// Unlike the SQL drivers, this package does not implement `AnakiDriver` and
/// is not used through `AnakiDb`: Neo4j speaks Cypher, not SQL. It provides a
/// dedicated client with the same shape:
///
/// ```dart
/// final neo4j = AnakiNeo4j(
///   Neo4jDriver(host: 'localhost', username: 'neo4j', password: 'secret'),
/// );
/// await neo4j.open();
///
/// await neo4j.execute(r'CREATE (:User {name: $name})', {'name': 'Ana'});
/// final rows = await neo4j.query(
///   r'MATCH (u:User {name: $name}) RETURN u',
///   {'name': 'Ana'},
/// );
/// final ana = rows.first['u'] as Neo4jNode;
///
/// await neo4j.close();
/// ```
library anaki_neo4j;

export 'src/neo4j_client.dart';
export 'src/neo4j_codec.dart';
export 'src/neo4j_driver.dart';
export 'src/neo4j_driver_base.dart';
export 'src/neo4j_types.dart';
