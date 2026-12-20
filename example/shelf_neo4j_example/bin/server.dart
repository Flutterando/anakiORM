import 'dart:io';

import 'package:anaki_neo4j/anaki_neo4j.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

import 'package:shelf_neo4j_example/routes/people_routes.dart';

Future<void> main() async {
  // 1. Open the Neo4j connection (container from docker-compose, Bolt on 7688)
  final neo4j = AnakiNeo4j(
    Neo4jDriver(
      host: 'localhost',
      port: 7688,
      username: 'neo4j',
      password: 'anaki12345',
    ),
  );
  await neo4j.open();

  // 2. Ensure the schema: one Person per name
  await neo4j.execute(
    'CREATE CONSTRAINT person_name IF NOT EXISTS '
    'FOR (p:Person) REQUIRE p.name IS UNIQUE',
  );

  print('Database connected (Neo4j).');

  // 3. Create routes
  final router = createPeopleRouter(neo4j);

  // 4. Build pipeline with middleware
  final handler = const Pipeline()
      .addMiddleware(logRequests())
      .addHandler(router.call);

  // 5. Start server
  final server = await shelf_io.serve(handler, 'localhost', 8080);
  print('Server running on http://${server.address.host}:${server.port}');

  // 6. Graceful shutdown
  ProcessSignal.sigint.watch().listen((_) async {
    print('\nShutting down...');
    await neo4j.close();
    server.close();
    exit(0);
  });
}
