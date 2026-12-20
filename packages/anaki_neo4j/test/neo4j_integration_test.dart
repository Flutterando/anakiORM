/// Integration tests for anaki_neo4j.
///
/// Prerequisites:
///   1. Start Neo4j:
///        cd example/shelf_neo4j_example && docker compose up -d
///      (Bolt on localhost:7688, so it does not clash with a Neo4j of your
///      own on the default 7687.)
///   2. Build the native library:  ./scripts/build_native.sh neo4j --local
///   3. Run:  dart test packages/anaki_neo4j/test/neo4j_integration_test.dart
///
/// Another server can be targeted with ANAKI_NEO4J_URI, ANAKI_NEO4J_USER and
/// ANAKI_NEO4J_PASSWORD.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:anaki_neo4j/anaki_neo4j.dart';
import 'package:anaki_orm/anaki_orm.dart';
import 'package:test/test.dart';

final String uri =
    Platform.environment['ANAKI_NEO4J_URI'] ?? 'bolt://localhost:7688';
final String user = Platform.environment['ANAKI_NEO4J_USER'] ?? 'neo4j';
final String password =
    Platform.environment['ANAKI_NEO4J_PASSWORD'] ?? 'anaki12345';

/// Every node these tests create carries this label, so cleaning up never
/// touches anything else in the database.
const String label = 'AnakiDartTest';

class UserDTO {
  final String name;
  final int age;

  UserDTO({required this.name, required this.age});

  factory UserDTO.fromJson(Map<String, dynamic> json) =>
      UserDTO(name: json['name'] as String, age: json['age'] as int);
}

void main() {
  late AnakiNeo4j neo4j;

  Future<void> wipe() => neo4j.execute('MATCH (n:$label) DETACH DELETE n');

  Future<int> count() async =>
      (await neo4j.scalar<int>('MATCH (n:$label) RETURN count(n) AS c'))!;

  setUpAll(() async {
    neo4j = AnakiNeo4j(Neo4jDriver.uri(uri, username: user, password: password));
    await neo4j.open();
  });

  setUp(wipe);

  tearDownAll(() async {
    await wipe();
    await neo4j.close();
  });

  group('Connection', () {
    test('ping', () async {
      expect(await neo4j.ping(), isTrue);
    });

    test('host/port constructor', () async {
      final parsed = Uri.parse(uri);
      final other = AnakiNeo4j(
        Neo4jDriver(
          host: parsed.host,
          port: parsed.port,
          username: user,
          password: password,
        ),
      );
      // The native connector is one per process: opening again replaces the
      // connection, which is fine for a check that it can be established.
      await other.open();
      expect(await other.scalar<int>('RETURN 1 AS x'), 1);
      await neo4j.open();
    });

    test('wrong password is a ConnectionException', () async {
      final bad = AnakiNeo4j(
        Neo4jDriver.uri(uri, username: user, password: 'definitely-wrong'),
      );
      await expectLater(bad.open(), throwsA(isA<ConnectionException>()));
      await neo4j.open();
    });

    test('unreachable server fails within the connect timeout', () async {
      final dead = AnakiNeo4j(
        Neo4jDriver(
          host: '127.0.0.1',
          port: 1,
          connectTimeout: const Duration(seconds: 2),
        ),
      );
      final watch = Stopwatch()..start();
      await expectLater(dead.open(), throwsA(isA<ConnectionException>()));
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      await neo4j.open();
    });
  });

  group('Values', () {
    test('scalars, lists and maps', () async {
      final row = await neo4j.queryFirst<Map<String, dynamic>>(
        "RETURN 1 AS i, 1.5 AS f, 2.0 AS whole, 'x' AS s, true AS b, "
        'null AS n, [1, [2, 3]] AS l, {k: {deep: [true]}} AS m, '
        '9007199254740993 AS big',
      );
      expect(row, {
        'b': true,
        'big': 9007199254740993,
        'f': 1.5,
        'i': 1,
        'l': [
          1,
          [2, 3],
        ],
        'm': {
          'k': {
            'deep': [true],
          },
        },
        'n': null,
        's': 'x',
        'whole': 2.0,
      });
      expect(row!['i'], isA<int>());
      expect(row['whole'], isA<double>());
      // Columns come back in alphabetical order, not in RETURN order.
      expect(row.keys, ['b', 'big', 'f', 'i', 'l', 'm', 'n', 's', 'whole']);
    });

    test('server-side temporal and spatial values decode', () async {
      final row = await neo4j.queryFirst<Map<String, dynamic>>(
        "RETURN date('2024-01-31') AS d, "
        "localtime('12:34:56.789') AS lt, "
        "time('12:34:56+01:00') AS t, "
        "localdatetime('2024-01-31T12:34:56.000001') AS ldt, "
        "datetime('2024-01-31T12:34:56.789+01:00') AS dt, "
        "datetime('2024-07-01T12:00:00[Europe/Paris]') AS zdt, "
        "duration('P14M3DT61.000000005S') AS dur, "
        'point({x: 1.5, y: -2.5}) AS p2, '
        'point({longitude: 1.5, latitude: -2.5, height: 9.0}) AS p3',
      );
      expect(row!['d'], const Neo4jDate(2024, 1, 31));
      expect(row['lt'], const Neo4jTime(12, 34, 56, 789000000));
      expect(row['t'], const Neo4jTime(12, 34, 56, 0, Duration(hours: 1)));
      expect(row['ldt'], const Neo4jLocalDateTime(2024, 1, 31, 12, 34, 56, 1000));
      expect(row['dt'], DateTime.utc(2024, 1, 31, 11, 34, 56, 789));
      expect(row['zdt'], DateTime.utc(2024, 7, 1, 10));
      expect(
        row['dur'],
        const Neo4jDuration(months: 14, days: 3, seconds: 61, nanoseconds: 5),
      );
      expect(row['p2'], const Neo4jPoint.cartesian(1.5, -2.5));
      expect(
        row['p3'],
        const Neo4jPoint.geographic(longitude: 1.5, latitude: -2.5, height: 9),
      );
    });

    test('every parameter type round-trips through the server', () async {
      final values = <dynamic>[
        42,
        -1.25,
        2.0,
        'ação ✓',
        true,
        [
          1,
          [2, 3],
          {'k': null},
        ],
        {
          'nested': {
            'list': [true, false],
          },
        },
        const Neo4jDate(2024, 1, 31),
        const Neo4jTime(12, 34, 56, 789000000),
        const Neo4jTime(12, 34, 56, 0, Duration(hours: -3)),
        const Neo4jLocalDateTime(2024, 1, 31, 12, 34, 56, 123456789),
        const Neo4jDuration(months: 14, days: 3, seconds: 61, nanoseconds: 5),
        const Neo4jPoint.cartesian(1.5, -2.5),
        const Neo4jPoint.cartesian(1.5, -2.5, 9),
        const Neo4jPoint.geographic(longitude: 12.5, latitude: 41.9),
        DateTime.utc(2024, 1, 31, 12, 34, 56, 789, 123),
        Uint8List.fromList([0, 1, 2, 255]),
        double.infinity,
        double.negativeInfinity,
      ];
      for (final value in values) {
        expect(
          await neo4j.scalar(r'RETURN $p AS p', {'p': value}),
          value,
          reason: '$value (${value.runtimeType})',
        );
      }
      final nan = await neo4j.scalar<double>(r'RETURN $p AS p', {'p': double.nan});
      expect(nan!.isNaN, isTrue);
    });

    test('a local DateTime keeps its instant', () async {
      final local = DateTime(2024, 6, 15, 9, 30, 15, 250);
      final back = await neo4j.scalar<DateTime>(r'RETURN $p AS p', {'p': local});
      expect(back!.isUtc, isTrue);
      expect(back.isAtSameMomentAs(local), isTrue);
    });

    test('a Dart Duration is a Cypher duration the server can add', () async {
      final later = await neo4j.scalar<DateTime>(
        r'RETURN $at + $d AS later',
        {
          'at': DateTime.utc(2024, 1, 31, 23, 0),
          'd': const Duration(hours: 2, milliseconds: 500),
        },
      );
      expect(later, DateTime.utc(2024, 2, 1, 1, 0, 0, 500));
    });

    test('the server sees real types, not strings', () async {
      final row = await neo4j.queryFirst<Map<String, dynamic>>(
        r'RETURN $d.year AS year, $at.epochMillis AS ms, $dur.months AS months, '
        r'size($bytes) AS size, $p.x AS x',
        {
          'd': const Neo4jDate(2024, 1, 31),
          'at': DateTime.utc(1970, 1, 1, 0, 0, 1),
          'dur': const Neo4jDuration(months: 14),
          'bytes': Uint8List.fromList([1, 2, 3]),
          'p': const Neo4jPoint.cartesian(1.5, 2),
        },
      );
      expect(row, {'months': 14, 'ms': 1000, 'size': 3, 'x': 1.5, 'year': 2024});
    });
  });

  group('Graph', () {
    test('nodes and relationships', () async {
      final row = await neo4j.queryFirst<Map<String, dynamic>>(
        'CREATE (a:$label:Person {name: \$a, born: \$born})'
        '-[r:KNOWS {since: 2020}]->'
        '(b:$label {name: \$b}) RETURN a, r, b',
        {'a': 'Ana', 'b': 'Bia', 'born': const Neo4jDate(1990, 5, 17)},
      );
      final a = row!['a'] as Neo4jNode;
      final b = row['b'] as Neo4jNode;
      final r = row['r'] as Neo4jRelationship;

      expect(a.labels, unorderedEquals([label, 'Person']));
      expect(a.hasLabel('Person'), isTrue);
      expect(a['name'], 'Ana');
      expect(a['born'], const Neo4jDate(1990, 5, 17));
      expect(b.properties, {'name': 'Bia'});
      expect(r.type, 'KNOWS');
      expect(r['since'], 2020);
      expect(r.startNodeId, a.id);
      expect(r.endNodeId, b.id);
    });

    test('paths keep relationship direction whichever way they are walked',
        () async {
      await neo4j.execute(
        "CREATE (:$label {name: 'a'})-[:NEXT]->(:$label {name: 'b'})"
        "-[:NEXT]->(:$label {name: 'c'})",
      );
      final forward = await neo4j.scalar<Neo4jPath>(
        "MATCH p = (:$label {name: 'a'})-[:NEXT*2]->(:$label {name: 'c'}) "
        'RETURN p',
      );
      final backward = await neo4j.scalar<Neo4jPath>(
        "MATCH p = (:$label {name: 'c'})<-[:NEXT*2]-(:$label {name: 'a'}) "
        'RETURN p',
      );

      expect(forward!.length, 2);
      expect(forward.nodes.map((n) => n['name']), ['a', 'b', 'c']);
      expect(backward!.nodes.map((n) => n['name']), ['c', 'b', 'a']);
      expect(backward.start['name'], 'c');
      expect(backward.end['name'], 'a');

      // Both walks describe the same two relationships, a->b and b->c.
      Set<String> edges(Neo4jPath path) {
        final names = {for (final n in path.nodes) n.id: n['name']};
        return {
          for (final r in path.relationships)
            '${names[r.startNodeId]}->${names[r.endNodeId]}',
        };
      }

      expect(edges(forward), {'a->b', 'b->c'});
      expect(edges(backward), {'a->b', 'b->c'});
    });

    test('a path of a single node has no relationships', () async {
      await neo4j.execute("CREATE (:$label {name: 'solo'})");
      final path = await neo4j.scalar<Neo4jPath>(
        "MATCH p = (:$label {name: 'solo'}) RETURN p",
      );
      expect(path!.length, 0);
      expect(path.start, path.end);
    });

    test('collections of nodes decode deeply', () async {
      await neo4j.execute(
        'UNWIND range(1, 3) AS i CREATE (:$label {i: i})',
      );
      final nodes = await neo4j.scalar<List<dynamic>>(
        'MATCH (n:$label) WITH n ORDER BY n.i RETURN collect(n) AS nodes',
      );
      expect(nodes!.cast<Neo4jNode>().map((n) => n['i']), [1, 2, 3]);
    });
  });

  group('Query mapping', () {
    test('per-call map function', () async {
      await neo4j.execute(
        'UNWIND \$rows AS row CREATE (:$label {name: row.name, age: row.age})',
        {
          'rows': [
            {'name': 'Ana', 'age': 30},
            {'name': 'Bia', 'age': 25},
          ],
        },
      );
      final users = await neo4j.query(
        'MATCH (u:$label) RETURN u.name AS name, u.age AS age ORDER BY name',
        null,
        UserDTO.fromJson,
      );
      expect(users.map((u) => '${u.name}:${u.age}'), ['Ana:30', 'Bia:25']);
    });

    test('many rows cross the fetch size', () async {
      final rows = await neo4j.query('UNWIND range(1, 1000) AS i RETURN i');
      expect(rows.length, 1000);
      expect(rows.last['i'], 1000);
    });

    test('queryFirst and scalar return null without rows', () async {
      expect(await neo4j.queryFirst('MATCH (n:$label) RETURN n'), isNull);
      expect(await neo4j.scalar('MATCH (n:$label) RETURN n.name'), isNull);
    });
  });

  group('execute', () {
    test('counts the changes a statement made', () async {
      // A node, a label and a property.
      expect(
        await neo4j.execute('CREATE (:$label {name: \$name})', {'name': 'x'}),
        3,
      );
      expect(await neo4j.execute('MATCH (n:$label) SET n.age = 1'), 1);
      expect(await neo4j.execute('MATCH (n:$label) RETURN n'), 0);
      expect(await neo4j.execute('MATCH (n:$label) DETACH DELETE n'), 1);
    });

    test('executeBatch is all or nothing', () async {
      final create = 'CREATE (:$label {v: \$v})';
      expect(
        await neo4j.executeBatch(create, [
          {'v': 1},
          {'v': 2},
          {'v': 3},
        ]),
        9,
      );
      expect(await count(), 3);

      // A map is not a valid property value: the third entry fails.
      await expectLater(
        neo4j.executeBatch(create, [
          {'v': 10},
          {'v': 11},
          {
            'v': {'a': 1},
          },
        ]),
        throwsA(isA<QueryException>()),
      );
      expect(await count(), 3);
    });

    test('CALL { } IN TRANSACTIONS runs outside a transaction', () async {
      await neo4j.execute(
        'UNWIND range(1, 10) AS i '
        'CALL { WITH i CREATE (:$label {i: i}) } IN TRANSACTIONS OF 3 ROWS',
      );
      expect(await count(), 10);
    });
  });

  group('Transactions', () {
    test('commit keeps the changes and returns the result', () async {
      final created = await neo4j.transaction((tx) async {
        await tx.execute('CREATE (:$label {name: \$n})', {'n': 'a'});
        await tx.execute('CREATE (:$label {name: \$n})', {'n': 'b'});
        // Visible inside the transaction before the commit.
        return tx.scalar<int>('MATCH (n:$label) RETURN count(n) AS c');
      });
      expect(created, 2);
      expect(await count(), 2);
    });

    test('an exception rolls everything back', () async {
      await expectLater(
        neo4j.transaction((tx) async {
          await tx.execute('CREATE (:$label)');
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(await count(), 0);
    });

    test('a failing statement rolls back and leaves the client usable',
        () async {
      await expectLater(
        neo4j.transaction((tx) async {
          await tx.execute('CREATE (:$label)');
          await tx.query('THIS IS NOT CYPHER');
        }),
        throwsA(isA<QueryException>()),
      );
      expect(await count(), 0);
      expect(await neo4j.ping(), isTrue);
    });

    test('executeBatch joins the surrounding transaction', () async {
      await expectLater(
        neo4j.transaction((tx) async {
          await tx.executeBatch('CREATE (:$label {v: \$v})', [
            {'v': 1},
            {'v': 2},
          ]);
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(await count(), 0);
    });

    test('transactions do not nest', () async {
      await expectLater(
        neo4j.transaction((tx) async {
          await tx.transaction((inner) async {});
        }),
        throwsA(isA<TransactionException>()),
      );
      expect(await neo4j.ping(), isTrue);
    });
  });

  group('Errors', () {
    test('a syntax error carries the statement and the Neo4j code', () async {
      await expectLater(
        neo4j.query('RETURN'),
        throwsA(
          isA<QueryException>()
              .having((e) => e.sql, 'sql', 'RETURN')
              .having(
                (e) => e.details,
                'details',
                'Neo.ClientError.Statement.SyntaxError',
              ),
        ),
      );
      // The connection is still good afterwards.
      expect(await neo4j.scalar<int>('RETURN 1 AS x'), 1);
    });

    test('a missing parameter is a QueryException', () async {
      await expectLater(
        neo4j.query(r'RETURN $missing AS x'),
        throwsA(isA<QueryException>()),
      );
    });

    test('an unknown database is a ConnectionException', () async {
      final wrongDb = AnakiNeo4j(
        Neo4jDriver.uri(
          uri,
          username: user,
          password: password,
          database: 'anaki-no-such-database',
        ),
      );
      await expectLater(wrongDb.open(), throwsA(isA<ConnectionException>()));
      await neo4j.open();
    });
  });
}
