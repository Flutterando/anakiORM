/// Integration tests for anaki_grafeo, against the real engine.
///
/// There is no server to start: each test works on a database file in a
/// temporary directory.
///
///   1. Build the native library:  ./scripts/build_native.sh grafeo --local
///   2. Run:  dart test packages/anaki_grafeo/test/grafeo_integration_test.dart
///
/// Every test that touches the engine lives in this one file on purpose: the
/// native library holds a single open database per process, and the test
/// runner loads the files of a package side by side.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:anaki_grafeo/anaki_grafeo.dart';
import 'package:anaki_orm/anaki_orm.dart';
import 'package:test/test.dart';

class PersonDTO {
  final String name;
  final int age;

  PersonDTO({required this.name, required this.age});

  factory PersonDTO.fromJson(Map<String, dynamic> json) =>
      PersonDTO(name: json['name'] as String, age: json['age'] as int);
}

/// Ana follows Bia, Bia follows Caio, Ana lives in Recife and is an Admin.
const String people = '''
CREATE (:Person {name: 'Ana', age: 31, born: date('1993-04-12')});
CREATE (:Person {name: 'Bia', age: 27, born: date('1997-09-30')});
CREATE (:Person {name: 'Caio', age: 44, born: date('1980-01-05')});
MATCH (p:Person {name: 'Ana'}) SET p:Admin;
CREATE (:City {name: 'Recife'});
MATCH (a:Person {name: 'Ana'}), (b:Person {name: 'Bia'}) CREATE (a)-[:FOLLOWS {since: 2020}]->(b);
MATCH (a:Person {name: 'Bia'}), (b:Person {name: 'Caio'}) CREATE (a)-[:FOLLOWS {since: 2022}]->(b);
MATCH (a:Person {name: 'Ana'}), (c:City {name: 'Recife'}) CREATE (a)-[:LIVES_IN]->(c);
''';

void main() {
  late Directory dir;
  late String path;
  late AnakiGrafeo graph;

  AnakiGrafeo client(
    String file, {
    bool readOnly = false,
    bool typedCodec = true,
  }) =>
      AnakiGrafeo(
        GrafeoDriver(path: file, readOnly: readOnly),
        typedCodec: typedCodec,
      );

  List<String> files() =>
      dir.listSync().map((e) => e.uri.pathSegments.lastWhere((s) => s.isNotEmpty)).toList()
        ..sort();

  Future<int?> count(String label, [AnakiGrafeo? on]) =>
      (on ?? graph).scalar<int>('MATCH (n:$label) RETURN count(n) AS total');

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('anaki-grafeo-test-');
    path = '${dir.path}/graph.grafeo';
    graph = client(path);
    await graph.open();
  });

  tearDown(() async {
    await graph.close();
    dir.deleteSync(recursive: true);
  });

  group('Database file', () {
    test('ping', () async {
      expect(await graph.ping(), isTrue);
    });

    test('open creates the file and close leaves only that file', () async {
      await graph.execute(people);
      expect(File(path).existsSync(), isTrue);
      // While it is open the write-ahead log sits beside it.
      expect(files(), ['graph.grafeo', 'graph.grafeo.wal']);

      await graph.close();
      expect(files(), ['graph.grafeo']);
    });

    test('the data is there after a reopen', () async {
      await graph.execute(people);
      await graph.close();

      graph = client(path);
      await graph.open();
      expect(await count('Person'), 3);
      expect(
        await graph.scalar<int>('MATCH ()-[r]->() RETURN count(r) AS total'),
        3,
      );
    });

    test('an in-memory database leaves nothing on disk', () async {
      await graph.close();
      graph = AnakiGrafeo(GrafeoDriver.memory());
      await graph.open();
      await graph.execute(r'CREATE (:T {id: $id})', {'id': 7});
      expect(await graph.scalar<int>('MATCH (t:T) RETURN t.id AS id'), 7);
      // Only the file setUp created is there.
      expect(files(), ['graph.grafeo']);

      // And nothing outlives the close.
      await graph.close();
      graph = AnakiGrafeo(GrafeoDriver.memory());
      await graph.open();
      expect(await count('T'), 0);
    });

    test('close can be called twice', () async {
      await graph.close();
      await graph.close();
      expect(graph.isOpen, isFalse);
      expect(graph.ping, throwsA(isA<NotConnectedException>()));
    });

    test('missing folders are created, and the name is free', () async {
      await graph.close();
      final odd = '${dir.path}/pasta nova/mais uma/grafo ação.db';
      graph = client(odd);
      await graph.open();
      await graph.execute("CREATE (:Thing {name: 'x'})");
      await graph.close();
      expect(File(odd).existsSync(), isTrue);

      graph = client(odd, readOnly: true);
      await graph.open();
      expect(await count('Thing'), 1);
    });

    test('a file that is something else is refused and left alone', () async {
      await graph.close();
      final notes = File('${dir.path}/notes.txt')..writeAsStringSync('hello');
      graph = client(notes.path);
      await expectLater(
        graph.open(),
        throwsA(
          isA<ConnectionException>()
              .having((e) => e.details, 'details', 'GRAFEO-X002')
              .having((e) => e.message, 'message', contains('notes.txt')),
        ),
      );
      expect(graph.isOpen, isFalse);
      expect(notes.readAsStringSync(), 'hello');
    });

    test('opening another client replaces the open database', () async {
      await graph.execute('CREATE (:First)');

      final other = client('${dir.path}/other.grafeo');
      await other.open();
      await other.execute('CREATE (:Second)');

      Future<List<String>> labels(AnakiGrafeo c) async => [
            for (final row in await c.query('CALL db.labels()'))
              row['label'] as String,
          ];
      expect(await labels(other), ['Second']);

      // One database per process: the first client lost its database and
      // says so, instead of answering with the second file's data.
      await expectLater(
        graph.query('CALL db.labels()'),
        throwsA(isA<ConnectionException>()),
      );
      // Closing it must not close the database that replaced it.
      await graph.close();
      expect(await labels(other), ['Second']);

      // The first file was closed cleanly and can be opened again.
      await other.close();
      graph = client(path);
      await graph.open();
      expect(await labels(graph), ['First']);
    });
  });

  group('Read-only', () {
    test('reads, and refuses writes', () async {
      await graph.execute(people);
      await graph.close();

      graph = client(path, readOnly: true);
      await graph.open();
      expect(await count('Person'), 3);
      for (final write in [
        "CREATE (:City {name: 'Olinda'})",
        'MATCH (p:Person) SET p.age = 1',
        'CREATE INDEX person_name FOR (n:Person) ON (n.name)',
      ]) {
        await expectLater(
          graph.execute(write),
          throwsA(
            isA<QueryException>()
                .having((e) => e.details, 'details', 'GRAFEO-T003')
                .having((e) => e.sql, 'sql', write),
          ),
          reason: write,
        );
      }
      // A transaction that only reads is fine.
      expect(await graph.transaction((tx) => count('City', tx)), 1);
      // Reading leaves nothing beside the file.
      await graph.close();
      expect(files(), ['graph.grafeo']);
    });

    test('a file that does not exist cannot be opened', () async {
      await graph.close();
      graph = client('${dir.path}/absent.grafeo', readOnly: true);
      await expectLater(graph.open(), throwsA(isA<ConnectionException>()));
      expect(File('${dir.path}/absent.grafeo').existsSync(), isFalse);
    });
  });

  group('Graph values', () {
    setUp(() => graph.execute(people));

    test('a node carries its id, labels and properties', () async {
      final ana = (await graph.query(
        "MATCH (p:Person {name: 'Ana'}) RETURN p",
      ))
          .single['p'] as GrafeoNode;
      expect(ana.labels, ['Admin', 'Person']);
      expect(ana.hasLabel('Admin'), isTrue);
      expect(ana.properties, {
        'age': 31,
        'born': const GrafeoDate(1993, 4, 12),
        'name': 'Ana',
      });
      expect(ana['name'], 'Ana');
      expect(ana.id, isA<int>());
    });

    test('a relationship points at its nodes by their ids', () async {
      final row = (await graph.query(
        "MATCH (a:Person {name: 'Ana'})-[r:FOLLOWS]->(b) RETURN a, r, b",
      ))
          .single;
      final a = row['a'] as GrafeoNode;
      final b = row['b'] as GrafeoNode;
      final r = row['r'] as GrafeoRelationship;
      expect(r.type, 'FOLLOWS');
      expect(r.properties, {'since': 2020});
      expect(r.startNodeId, a.id);
      expect(r.endNodeId, b.id);

      // Walked against its direction it still starts where it starts.
      final back = (await graph.query(
        "MATCH (b:Person {name: 'Bia'})<-[r:FOLLOWS]-(a) RETURN r",
      ))
          .single['r'] as GrafeoRelationship;
      expect(back, r);
    });

    test('the ids are the ones id() gives and can be sent back', () async {
      final row = (await graph.query(
        "MATCH (a:Person {name: 'Ana'})-[r:LIVES_IN]->(c) "
        'RETURN a, r, id(a) AS node, id(r) AS rel',
      ))
          .single;
      final a = row['a'] as GrafeoNode;
      final r = row['r'] as GrafeoRelationship;
      expect(row['node'], a.id);
      expect(row['rel'], r.id);

      expect(
        await graph.scalar<String>(
          r'MATCH (n) WHERE id(n) = $id RETURN n.name AS name',
          {'id': a.id},
        ),
        'Ana',
      );
      expect(
        await graph.scalar<String>(
          r'MATCH ()-[r]->() WHERE id(r) = $id RETURN type(r) AS type',
          {'id': r.id},
        ),
        'LIVES_IN',
      );
      final names = await graph.query(
        r'MATCH (n) WHERE id(n) IN $ids RETURN n.name AS name ORDER BY name',
        {
          'ids': [a.id, r.endNodeId],
        },
      );
      expect(names.map((n) => n['name']), ['Ana', 'Recife']);
    });

    test('a named path holds every node and relationship of the walk',
        () async {
      final p = (await graph.query(
        "MATCH p = (:Person {name: 'Ana'})-[:FOLLOWS*2]->() RETURN p",
      ))
          .single['p'] as GrafeoPath;
      expect(p.length, 2);
      expect(p.nodes.map((n) => n['name']), ['Ana', 'Bia', 'Caio']);
      expect(p.start['name'], 'Ana');
      expect(p.end['name'], 'Caio');
      expect(p.relationships.map((r) => r['since']), [2020, 2022]);
      expect(p.relationships[0].endNodeId, p.nodes[1].id);

      // Against the direction: the nodes as walked, the relationship as
      // stored.
      final back = (await graph.query(
        "MATCH p = (:Person {name: 'Bia'})<-[:FOLLOWS]-() RETURN p",
      ))
          .single['p'] as GrafeoPath;
      expect(back.nodes.map((n) => n['name']), ['Bia', 'Ana']);
      expect(back.relationships.single.startNodeId, back.end.id);
    });

    test('nodes inside lists and maps are nodes too', () async {
      final row = (await graph.query(
        'MATCH (p:Person) WITH p ORDER BY p.name '
        'RETURN collect(p) AS everyone, {first: head(collect(p))} AS m',
      ))
          .single;
      final everyone = (row['everyone'] as List).cast<GrafeoNode>();
      expect(everyone.map((p) => p['name']), ['Ana', 'Bia', 'Caio']);
      expect((row['m'] as Map)['first'], everyone.first);

      final hops = (await graph.query(
        "MATCH (:Person {name: 'Ana'})-[r:FOLLOWS*2]->() RETURN r",
      ))
          .single['r'] as List;
      expect(hops, hasLength(2));
      expect(hops.first, isA<GrafeoRelationship>());
    });

    test('nothing matched is null, and a map of the query stays a map',
        () async {
      final row = (await graph.query(
        "MATCH (c:Person {name: 'Caio'}) OPTIONAL MATCH (c)-[r:FOLLOWS]->(x) "
        "RETURN c.name AS name, r, x, {_id: 1, _labels: ['x']} AS m",
      ))
          .single;
      expect(row, {
        'name': 'Caio',
        'r': null,
        'x': null,
        'm': {
          '_id': 1,
          '_labels': ['x'],
        },
      });
    });

    test('typedCodec: false returns the tagged maps', () async {
      await graph.close();
      graph = client(path, typedCodec: false);
      await graph.open();

      final row = (await graph.query(
        "MATCH p = (a:Person {name: 'Ana'})-[r:LIVES_IN]->(c:City) "
        'RETURN a, r, c, p, a.born AS born, id(a) AS id',
      ))
          .single;
      final a = row['a'] as Map<String, dynamic>;
      final r = row['r'] as Map<String, dynamic>;
      final c = row['c'] as Map<String, dynamic>;

      expect(a, {
        r'$type': 'node',
        'id': row['id'],
        'labels': ['Admin', 'Person'],
        'properties': {
          'age': 31,
          'born': {r'$type': 'date', 'value': '1993-04-12'},
          'name': 'Ana',
        },
      });
      expect(a['id'], isA<int>());
      expect(r, {
        r'$type': 'relationship',
        'id': r['id'],
        'startNodeId': a['id'],
        'endNodeId': c['id'],
        'type': 'LIVES_IN',
        'properties': <String, dynamic>{},
      });
      expect(r['id'], isA<int>());
      expect(row['p'], {
        r'$type': 'path',
        'nodes': [a, c],
        'relationships': [r],
      });
      expect(row['born'], {r'$type': 'date', 'value': '1993-04-12'});

      // Raw parameters go through untouched as well.
      expect(
        await graph.scalar<String>(
          r'MATCH (p:Person) WHERE p.born = $born RETURN p.name AS name',
          {
            'born': {r'$type': 'date', 'value': '1997-09-30'},
          },
        ),
        'Bia',
      );
    });
  });

  group('Rows', () {
    setUp(() => graph.execute(people));

    test('columns keep the order of the RETURN clause', () async {
      final row = (await graph.query(
        'RETURN 1 AS zebra, 2 AS apple, 3 AS mango',
      ))
          .single;
      expect(row.keys, ['zebra', 'apple', 'mango']);
    });

    test('a column without AS is named after its expression', () async {
      final row = (await graph.query('MATCH (p:Person) RETURN count(p)')).single;
      expect(row.keys.single, 'count(p)');
    });

    test('a write without RETURN yields no rows', () async {
      expect(await graph.query("CREATE (:City {name: 'Olinda'})"), isEmpty);
    });

    test('a write with RETURN says what it touched', () async {
      final rows = await graph.query(
        'MATCH (p:Person) WHERE p.age > 30 SET p.senior = true '
        'RETURN p.name AS name ORDER BY name',
      );
      expect(rows.map((r) => r['name']), ['Ana', 'Caio']);
    });

    test('a script returns the rows of its last statement', () async {
      final rows = await graph.query('''
        // a note; with a semicolon
        CREATE (:City {name: 'Olinda; PE'});
        MATCH (c:City) RETURN c.name AS name ORDER BY name;
      ''');
      expect(rows.map((r) => r['name']), ['Olinda; PE', 'Recife']);
    });

    test('a script stops at the statement that fails', () async {
      await expectLater(
        graph.execute('''
          CREATE (:City {name: 'Olinda'});
          CREATE (:City {name: 1 / 0});
          CREATE (:City {name: 'Caruaru'});
        '''),
        throwsA(isA<QueryException>()),
      );
      // What ran before the failure stays; what came after never ran.
      final names = await graph.query(
        'MATCH (c:City) RETURN c.name AS name ORDER BY name',
      );
      expect(names.map((r) => r['name']), ['Olinda', 'Recife']);
    });

    test('a script inside a transaction is all or nothing', () async {
      await expectLater(
        graph.transaction(
          (tx) => tx.execute('''
            CREATE (:City {name: 'Olinda'});
            CREATE (:City {name: 1 / 0});
          '''),
        ),
        throwsA(isA<QueryException>()),
      );
      expect(await count('City'), 1);
    });

    test('rows map to objects', () async {
      final users = await graph.query(
        'MATCH (p:Person) RETURN p.name AS name, p.age AS age ORDER BY name',
        null,
        PersonDTO.fromJson,
      );
      expect(users.map((u) => '${u.name}:${u.age}'), [
        'Ana:31',
        'Bia:27',
        'Caio:44',
      ]);
    });

    test('queryFirst and scalar', () async {
      final first = await graph.queryFirst(
        'MATCH (p:Person) RETURN p.name AS name ORDER BY name',
      );
      expect(first, {'name': 'Ana'});
      expect(await graph.queryFirst('MATCH (p:Nobody) RETURN p'), isNull);
      expect(await count('Person'), 3);
      expect(
        await graph.scalar<int>("MATCH (p:Person {name: 'X'}) RETURN p.age"),
        isNull,
      );
    });
  });

  group('execute', () {
    test('returns the total of what changed', () async {
      // A node, its label, two properties.
      expect(await graph.execute("CREATE (:C {a: 1, b: 2})"), 4);
      expect(await graph.execute('MATCH (n:C) SET n.a = 5, n:D'), 2);
      expect(await graph.execute('MATCH (n:C) REMOVE n.b'), 1);
      // A node with its label, and the relationship.
      expect(await graph.execute('MATCH (n:C) CREATE (n)-[:R]->(:E)'), 3);
      // Two nodes and the relationship between them.
      expect(await graph.execute('MATCH (n) DETACH DELETE n'), 3);
      expect(await graph.execute('MATCH (n:Nope) DELETE n'), 0);
      expect(await graph.execute('RETURN 1 AS x'), 0);
    });

    test('a script adds its statements up', () async {
      expect(await graph.execute(people), greaterThan(10));
      expect(await count('Person'), 3);
    });
  });

  group('Values', () {
    Future<dynamic> echo(dynamic value) async =>
        (await graph.query(r'RETURN $v AS v', {'v': value})).single['v'];

    test('scalars', () async {
      expect(await echo(42), 42);
      expect(await echo(-9223372036854775808), -9223372036854775808);
      expect(await echo(9223372036854775807), 9223372036854775807);
      expect(await echo(1.5), 1.5);
      expect(await echo(2.0), isA<double>());
      expect(await echo(true), true);
      expect(await echo('ação "x" \\ 😀'), 'ação "x" \\ 😀');
      expect(await echo(null), isNull);
    });

    test('lists and maps', () async {
      final value = {
        'list': [
          1,
          'a',
          [true, 1.5],
        ],
        'map': {
          'k': null,
          'on': const GrafeoDate(2020, 1, 1),
        },
      };
      expect(await echo(value), value);
    });

    test('temporal values', () async {
      expect(await echo(const GrafeoDate(2024, 2, 29)), const GrafeoDate(2024, 2, 29));
      expect(
        await echo(const GrafeoTime(13, 45, 10, 123456789)),
        const GrafeoTime(13, 45, 10, 123456789),
      );
      expect(
        await echo(const GrafeoTime(13, 45, 10, 0, Duration(hours: -3))),
        const GrafeoTime(13, 45, 10, 0, Duration(hours: -3)),
      );
      // A date-time keeps microseconds.
      expect(
        await echo(const GrafeoLocalDateTime(2024, 2, 29, 13, 45, 10, 123456789)),
        const GrafeoLocalDateTime(2024, 2, 29, 13, 45, 10, 123456000),
      );
      expect(
        await echo(const GrafeoDuration(months: 14, days: 3, seconds: 61, nanoseconds: 5)),
        const GrafeoDuration(months: 14, days: 3, seconds: 61, nanoseconds: 5),
      );
      // A Dart Duration is sent as an exact one and comes back as the
      // engine's type.
      expect(
        await echo(const Duration(milliseconds: -1500)),
        const GrafeoDuration(seconds: -2, nanoseconds: 500000000),
      );
    });

    test('a DateTime is an instant, whatever its zone', () async {
      final utc = DateTime.utc(2024, 1, 31, 12, 34, 56, 789, 123);
      expect(await echo(utc), utc);

      final local = DateTime(2024, 1, 31, 12, 34, 56);
      final back = await echo(local) as DateTime;
      expect(back.isUtc, isTrue);
      expect(back.isAtSameMomentAs(local), isTrue);

      // What the engine computes comes back the same way.
      final row = (await graph.query(
        "RETURN datetime('2024-01-31T12:34:56+01:00') AS zoned, "
        "localdatetime('2024-01-31T12:34:56') AS wall",
      ))
          .single;
      expect(row['zoned'], DateTime.utc(2024, 1, 31, 11, 34, 56));
      expect(row['wall'], const GrafeoLocalDateTime(2024, 1, 31, 12, 34, 56));
    });

    test('points, bytes and special floats', () async {
      expect(
        await echo(const GrafeoPoint.cartesian(1.5, 2.5)),
        const GrafeoPoint.cartesian(1.5, 2.5),
      );
      expect(
        await echo(const GrafeoPoint.cartesian(1, 2, 3)),
        const GrafeoPoint.cartesian(1, 2, 3),
      );
      const recife = GrafeoPoint.geographic(longitude: -34.9, latitude: -8.05);
      expect(await echo(recife), recife);
      expect(
        (await graph.query(
          'RETURN point({longitude: -34.9, latitude: -8.05}) AS p',
        ))
            .single['p'],
        recife,
      );

      final bytes = Uint8List.fromList([0, 1, 2, 255]);
      expect(await echo(bytes), bytes);
      expect(await echo(bytes), isA<Uint8List>());

      expect((await echo(double.nan) as double).isNaN, isTrue);
      expect(await echo(double.infinity), double.infinity);
      expect(await echo(double.negativeInfinity), double.negativeInfinity);
    });

    test('values survive a trip through the file', () async {
      final at = DateTime.utc(2024, 1, 31, 12, 34, 56, 789);
      final values = <String, dynamic>{
        'date': const GrafeoDate(2024, 2, 29),
        'time': const GrafeoTime(13, 45, 10, 500000000),
        'zoned': const GrafeoTime(13, 45, 10, 0, Duration(hours: 1)),
        'wall': const GrafeoLocalDateTime(2024, 2, 29, 13, 45, 10),
        'at': at,
        'span': const GrafeoDuration(months: 1, days: 2, seconds: 3, nanoseconds: 4),
        'place': const GrafeoPoint.geographic(longitude: -34.9, latitude: -8.05),
        'bytes': Uint8List.fromList([9, 8, 7]),
        'tags': ['a', 'b'],
        'nested': {
          'n': 1,
          'list': [1.5, true],
        },
        'big': 9223372036854775807,
        'text': 'ação',
      };
      final fields = values.keys.map((k) => '$k: \$$k').join(', ');
      await graph.execute('CREATE (:Sample {$fields})', values);
      await graph.close();

      graph = client(path, readOnly: true);
      await graph.open();
      final node = (await graph.query('MATCH (s:Sample) RETURN s')).single['s']
          as GrafeoNode;
      expect(node.properties, values);
      // And each one can be matched on.
      expect(
        await graph.scalar<int>(
          r'MATCH (s:Sample) WHERE s.date = $date AND s.at = $at '
          'RETURN count(s) AS total',
          {'date': values['date'], 'at': at},
        ),
        1,
      );
    });
  });

  group('What the graph holds', () {
    setUp(() => graph.execute(people));

    test('labels, relationship types and property keys', () async {
      expect(
        (await graph.query('CALL db.labels()')).map((r) => r['label']),
        ['Admin', 'City', 'Person'],
      );
      expect(
        (await graph.query('CALL db.relationshipTypes()'))
            .map((r) => r['relationshipType']),
        ['FOLLOWS', 'LIVES_IN'],
      );
      expect(
        (await graph.query('CALL db.propertyKeys()')).map((r) => r['propertyKey']),
        ['age', 'born', 'name', 'since'],
      );
    });

    test('nothing has to be declared before it is used', () async {
      await graph.execute(
        "MATCH (p:Person {name: 'Bia'}) "
        "SET p.nickname = 'B', p:Reviewer "
        "CREATE (p)-[:REVIEWED {stars: 5}]->(:Book {title: 'Grafos'})",
      );
      final row = (await graph.query(
        "MATCH (p:Person {name: 'Bia'})-[r:REVIEWED]->(b:Book) "
        'RETURN labels(p) AS labels, p.nickname AS nick, r.stars AS stars, '
        'b.title AS title, p.missing AS missing',
      ))
          .single;
      expect(row, {
        'labels': ['Person', 'Reviewer'],
        'nick': 'B',
        'stars': 5,
        'title': 'Grafos',
        'missing': null,
      });
    });

    test('an index statement answers with a message', () async {
      final rows = await graph.query(
        'CREATE INDEX person_name FOR (n:Person) ON (n.name)',
      );
      expect(rows.single['result'], contains('person_name'));
      // Repeatable.
      await graph.execute(
        'CREATE INDEX person_name IF NOT EXISTS FOR (n:Person) ON (n.name)',
      );
      final indexes = await graph.query('SHOW INDEXES');
      expect(indexes.single['name'], 'person_name');
      expect(indexes.single['label'], 'Person');
      expect(indexes.single['property'], 'name');
      await graph.execute('DROP INDEX person_name');
      expect(await graph.query('SHOW INDEXES'), isEmpty);
    });

    test('a unique constraint refuses a second node', () async {
      await graph.execute(
        'CREATE CONSTRAINT city_name FOR (c:City) REQUIRE c.name IS UNIQUE',
      );
      expect((await graph.query('SHOW CONSTRAINTS')).single['name'], 'city_name');
      await expectLater(
        graph.execute("CREATE (:City {name: 'Recife'})"),
        throwsA(
          isA<QueryException>()
              .having((e) => e.details, 'details', 'GRAFEO-V001')
              .having((e) => e.message, 'message', contains('UNIQUE')),
        ),
      );
      expect(await count('City'), 1);
    });

    test('MERGE creates once', () async {
      const merge = r'MERGE (c:City {name: $name}) '
          'ON CREATE SET c.visits = 1 ON MATCH SET c.visits = c.visits + 1 '
          'RETURN c.visits AS visits';
      expect(await graph.scalar<int>(merge, {'name': 'Olinda'}), 1);
      expect(await graph.scalar<int>(merge, {'name': 'Olinda'}), 2);
      expect(await count('City'), 2);
    });
  });

  group('Errors', () {
    test('a syntax error keeps the statement and the code', () async {
      const bad = 'MATCH (p:Person RETURN p';
      await expectLater(
        graph.query(bad),
        throwsA(
          isA<QueryException>()
              .having((e) => e.sql, 'sql', bad)
              .having((e) => e.details, 'details', 'GRAFEO-Q001')
              .having((e) => e.message, 'message', startsWith('syntax error')),
        ),
      );
    });

    test('a parameter that was not given', () async {
      await expectLater(
        graph.query(r'RETURN $missing AS x'),
        throwsA(
          isA<QueryException>().having((e) => e.details, 'details', 'GRAFEO-Q002'),
        ),
      );
    });

    test('a node that still has relationships cannot be deleted', () async {
      await graph.execute(people);
      await expectLater(
        graph.execute("MATCH (p:Person {name: 'Ana'}) DELETE p"),
        throwsA(
          isA<QueryException>()
              .having((e) => e.message, 'message', contains('DETACH DELETE')),
        ),
      );
      expect(await count('Person'), 3);
      await graph.execute("MATCH (p:Person {name: 'Ana'}) DETACH DELETE p");
      expect(await count('Person'), 2);
    });

    test('a value that cannot be a parameter never reaches the engine',
        () async {
      expect(
        () => graph.query(r'RETURN $v AS v', {'v': Object()}),
        throwsArgumentError,
      );
    });

    test('the database works after an error', () async {
      await expectLater(graph.query('NOT CYPHER'), throwsA(isA<QueryException>()));
      expect(await graph.ping(), isTrue);
      expect(await graph.scalar<int>('RETURN 1 + 1 AS two'), 2);
    });
  });

  group('executeBatch', () {
    const insert = r'CREATE (:B {n: $n, half: 10 / $n})';

    test('runs once per entry and adds up what changed', () async {
      expect(
        await graph.executeBatch(insert, [
          {'n': 1},
          {'n': 2},
          {'n': 5},
        ]),
        12,
      );
      expect(await count('B'), 3);
    });

    test('UNWIND takes a list of maps in one statement', () async {
      await graph.execute(
        r'UNWIND $rows AS row CREATE (:B {n: row.n, on: row.on})',
        {
          'rows': [
            {'n': 1, 'on': const GrafeoDate(2024, 1, 1)},
            {'n': 2, 'on': const GrafeoDate(2024, 1, 2)},
          ],
        },
      );
      expect(
        await graph.scalar<int>(
          r'MATCH (b:B) WHERE b.on > $after RETURN b.n AS n',
          {'after': const GrafeoDate(2024, 1, 1)},
        ),
        2,
      );
    });

    test('is all or nothing', () async {
      await expectLater(
        graph.executeBatch(insert, [
          {'n': 1},
          {'n': 2},
          {'n': 0},
        ]),
        throwsA(isA<QueryException>()),
      );
      expect(await count('B'), 0);
      // No transaction was left open behind it.
      await graph.execute('CREATE (:B {n: 9})');
      await graph.close();
      graph = client(path);
      await graph.open();
      expect(await count('B'), 1);
    });
  });

  group('transaction', () {
    test('commits', () async {
      final total = await graph.transaction((tx) async {
        await tx.execute("CREATE (:T {name: 'a'})");
        await tx.execute("CREATE (:T {name: 'b'})");
        // Its own writes are visible to it.
        return count('T', tx);
      });
      expect(total, 2);
      expect(await count('T'), 2);
    });

    test('rolls back when the callback throws', () async {
      await expectLater(
        graph.transaction((tx) async {
          await tx.execute("CREATE (:T {name: 'a'})");
          await tx.execute('CREATE INDEX t_name FOR (n:T) ON (n.name)');
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(await count('T'), 0);
    });

    test('a failed statement rolls back and its error comes out', () async {
      await expectLater(
        graph.transaction((tx) async {
          await tx.execute("CREATE (:T {name: 'a'})");
          await tx.execute('CREATE (:T {name: 1 / 0})');
        }),
        throwsA(isA<QueryException>()),
      );
      expect(await count('T'), 0);
    });

    test('a failure that is caught does not end the transaction', () async {
      await graph.transaction((tx) async {
        await tx.execute("CREATE (:T {name: 'a'})");
        await expectLater(
          tx.execute('UNWIND [1, 0] AS d CREATE (:T {name: 10 / d})'),
          throwsA(isA<QueryException>()),
        );
        await tx.execute("CREATE (:T {name: 'b'})");
      });
      // The failed statement undid only itself.
      final names = await graph.query(
        'MATCH (t:T) RETURN t.name AS name ORDER BY name',
      );
      expect(names.map((r) => r['name']), ['a', 'b']);
    });

    test('one inside another is a step of the outer one', () async {
      await graph.transaction((outer) async {
        await outer.execute("CREATE (:T {name: 'outer'})");
        await expectLater(
          outer.transaction((inner) async {
            await inner.execute("CREATE (:T {name: 'undone'})");
            throw StateError('boom');
          }),
          throwsStateError,
        );
        await outer.transaction(
          (inner) => inner.execute("CREATE (:T {name: 'kept'})"),
        );
      });
      final names = await graph.query(
        'MATCH (t:T) RETURN t.name AS name ORDER BY name',
      );
      expect(names.map((r) => r['name']), ['kept', 'outer']);

      // The outer rollback takes the inner work with it.
      await expectLater(
        graph.transaction((outer) async {
          await outer.transaction(
            (inner) => inner.execute("CREATE (:T {name: 'gone'})"),
          );
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(await count('T'), 2);
    });

    test('BEGIN and COMMIT typed as Cypher work like the calls', () async {
      await graph.execute('BEGIN');
      await graph.execute("CREATE (:T {name: 'a'})");
      await graph.execute('ROLLBACK');
      expect(await count('T'), 0);

      await graph.execute(
        "BEGIN TRANSACTION; CREATE (:T {name: 'b'}); COMMIT;",
      );
      expect(await count('T'), 1);

      await expectLater(
        graph.execute('COMMIT'),
        throwsA(isA<TransactionException>()),
      );
    });

    test('a batch joins the surrounding transaction', () async {
      const insert = r'CREATE (:B {n: $n, half: 10 / $n})';
      await expectLater(
        graph.transaction((tx) async {
          await tx.executeBatch(insert, [
            {'n': 1},
            {'n': 2},
          ]);
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(await count('B'), 0);

      // A batch that fails undoes itself and leaves the rest to the
      // transaction.
      await graph.transaction((tx) async {
        await tx.execute('CREATE (:B {n: 100})');
        await expectLater(
          tx.executeBatch(insert, [
            {'n': 1},
            {'n': 0},
          ]),
          throwsA(isA<QueryException>()),
        );
      });
      expect(await count('B'), 1);
    });

    test('closing rolls back what was left open', () async {
      await graph.execute("CREATE (:T {name: 'kept'})");
      await graph.execute('BEGIN');
      await graph.execute("CREATE (:T {name: 'lost'})");
      await graph.close();

      graph = client(path);
      await graph.open();
      expect(await count('T'), 1);
    });
  });

  group('Limits', () {
    test('a statement that runs past the time limit is cancelled', () async {
      await graph.close();
      graph = AnakiGrafeo(
        GrafeoDriver.memory(queryTimeout: const Duration(milliseconds: 40)),
      );
      await graph.open();
      await expectLater(
        graph.query(
          'UNWIND range(1, 5000) AS a UNWIND range(1, 5000) AS b '
          'RETURN count(*) AS c',
        ),
        throwsA(
          isA<QueryException>().having((e) => e.details, 'details', 'GRAFEO-Q003'),
        ),
      );
      // The database goes on.
      expect(await graph.scalar<int>('RETURN 1 AS x'), 1);
    });

    test('a write that would pass the memory limit is refused whole',
        () async {
      await graph.close();
      graph = AnakiGrafeo(GrafeoDriver.memory(memoryLimit: 4 * 1024 * 1024));
      await graph.open();
      await expectLater(
        graph.execute(
          'UNWIND range(1, 200000) AS i '
          "CREATE (:Big {i: i, s: 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'})",
        ),
        throwsA(
          isA<QueryException>().having((e) => e.details, 'details', 'GRAFEO-S001'),
        ),
      );
      expect(await count('Big'), 0);
    });

    test('syncOnCommit keeps the data like any other open', () async {
      await graph.close();
      AnakiGrafeo synced() =>
          AnakiGrafeo(GrafeoDriver(path: path, syncOnCommit: true));
      graph = synced();
      await graph.open();
      await graph.execute('CREATE (:Durable)');
      await graph.close();
      graph = synced();
      await graph.open();
      expect(await count('Durable'), 1);
    });
  });
}
