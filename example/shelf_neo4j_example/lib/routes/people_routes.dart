import 'dart:convert';

import 'package:anaki_neo4j/anaki_neo4j.dart';
import 'package:anaki_orm/anaki_orm.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

const _json = {'content-type': 'application/json'};

Map<String, dynamic> _personJson(Neo4jNode person) => {
      'name': person['name'],
      'joinedAt': (person['joinedAt'] as DateTime).toIso8601String(),
    };

Router createPeopleRouter(AnakiNeo4j neo4j) {
  final router = Router();

  // GET /people: everyone, with how many people each one follows
  router.get('/people', (Request request) async {
    final rows = await neo4j.query(
      'MATCH (p:Person) '
      'OPTIONAL MATCH (p)-[f:FOLLOWS]->() '
      'RETURN p, count(f) AS following ORDER BY p.name',
    );
    return Response.ok(
      jsonEncode([
        for (final row in rows)
          {
            ..._personJson(row['p'] as Neo4jNode),
            'following': row['following'],
          },
      ]),
      headers: _json,
    );
  });

  // POST /people, body {"name": "..."}
  router.post('/people', (Request request) async {
    final body = jsonDecode(await request.readAsString()) as Map;
    final name = body['name'];
    if (name is! String || name.isEmpty) {
      return Response.badRequest(
        body: jsonEncode({'error': '"name" is required'}),
      );
    }
    try {
      await neo4j.execute(
        r'CREATE (:Person {name: $name, joinedAt: $now})',
        {'name': name, 'now': DateTime.now()},
      );
    } on QueryException catch (e) {
      // The unique constraint on Person.name.
      if (e.details == 'Neo.ClientError.Schema.ConstraintValidationFailed') {
        return Response(409, body: jsonEncode({'error': '$name already exists'}));
      }
      rethrow;
    }
    return Response.ok(jsonEncode({'name': name}), headers: _json);
  });

  // PUT /people/<name>/follows/<other> (idempotent)
  router.put('/people/<name>/follows/<other>', (
    Request request,
    String name,
    String other,
  ) async {
    if (name == other) {
      return Response.badRequest(
        body: jsonEncode({'error': 'Nobody follows themselves'}),
      );
    }
    final matched = await neo4j.scalar<int>(
      r'MATCH (a:Person {name: $a}), (b:Person {name: $b}) '
      r'MERGE (a)-[f:FOLLOWS]->(b) '
      r'ON CREATE SET f.since = $now '
      r'RETURN count(*) AS matched',
      {'a': name, 'b': other, 'now': DateTime.now()},
    );
    if (matched == 0) {
      return Response.notFound(jsonEncode({'error': 'Person not found'}));
    }
    return Response.ok(
      jsonEncode({'follower': name, 'followed': other}),
      headers: _json,
    );
  });

  // GET /people/<name>/following
  router.get('/people/<name>/following', (Request request, String name) async {
    final rows = await neo4j.query(
      r'MATCH (:Person {name: $name})-[f:FOLLOWS]->(p:Person) '
      r'RETURN p, f ORDER BY p.name',
      {'name': name},
    );
    return Response.ok(
      jsonEncode([
        for (final row in rows)
          {
            'name': (row['p'] as Neo4jNode)['name'],
            'since': ((row['f'] as Neo4jRelationship)['since'] as DateTime)
                .toIso8601String(),
          },
      ]),
      headers: _json,
    );
  });

  // GET /people/<name>/suggestions: followed by the people <name> follows,
  // ranked by how many of them do. The kind of question a graph is for.
  router.get('/people/<name>/suggestions', (
    Request request,
    String name,
  ) async {
    final rows = await neo4j.query(
      r'MATCH (me:Person {name: $name})-[:FOLLOWS]->(friend)-[:FOLLOWS]->(s) '
      r'WHERE s <> me AND NOT (me)-[:FOLLOWS]->(s) '
      r'RETURN s.name AS name, count(friend) AS inCommon, '
      r'collect(friend.name) AS via '
      r'ORDER BY inCommon DESC, name',
      {'name': name},
    );
    return Response.ok(jsonEncode(rows), headers: _json);
  });

  // GET /people/<name>/path/<other>: shortest chain of follows between two
  router.get('/people/<name>/path/<other>', (
    Request request,
    String name,
    String other,
  ) async {
    final path = await neo4j.scalar<Neo4jPath>(
      r'MATCH p = shortestPath('
      r'(:Person {name: $a})-[:FOLLOWS*..6]->(:Person {name: $b})) RETURN p',
      {'a': name, 'b': other},
    );
    if (path == null) {
      return Response.notFound(jsonEncode({'error': 'No path'}));
    }
    return Response.ok(
      jsonEncode({
        'hops': path.length,
        'people': [for (final node in path.nodes) node['name']],
      }),
      headers: _json,
    );
  });

  // DELETE /people/<name>: the person and every follow from or to them
  router.delete('/people/<name>', (Request request, String name) async {
    final changes = await neo4j.execute(
      r'MATCH (p:Person {name: $name}) DETACH DELETE p',
      {'name': name},
    );
    if (changes == 0) {
      return Response.notFound(jsonEncode({'error': 'Person not found'}));
    }
    return Response.ok(jsonEncode({'deleted': name}), headers: _json);
  });

  return router;
}
