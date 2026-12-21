/// Integration tests for anaki_ladybug, against the real engine.
///
/// There is no server to start: each group works on a database file in a
/// temporary directory.
///
///   1. Build the native library:  ./scripts/build_native.sh ladybug --local
///   2. Run:  dart test packages/anaki_ladybug/test/ladybug_integration_test.dart
///
/// Every test that touches the engine lives in this one file on purpose: the
/// native library holds a single open database per process, and the test
/// runner loads the files of a package side by side.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:anaki_ladybug/anaki_ladybug.dart';
import 'package:anaki_orm/anaki_orm.dart';
import 'package:test/test.dart';

/// Small on purpose: the engine's default is a large share of the machine's
/// memory.
const int pool = 128 * 1024 * 1024;

class PersonDTO {
  final String name;
  final int age;

  PersonDTO({required this.name, required this.age});

  factory PersonDTO.fromJson(Map<String, dynamic> json) =>
      PersonDTO(name: json['name'] as String, age: json['age'] as int);
}

const String schema = '''
CREATE NODE TABLE Person(name STRING PRIMARY KEY, age INT64, born DATE);
CREATE NODE TABLE City(name STRING PRIMARY KEY);
CREATE REL TABLE FOLLOWS(FROM Person TO Person, since INT64);
CREATE REL TABLE LIVES_IN(FROM Person TO City);
''';

const String people = '''
CREATE (:Person {name: 'Ana', age: 31, born: date('1993-04-12')});
CREATE (:Person {name: 'Bia', age: 27, born: date('1997-09-30')});
CREATE (:Person {name: 'Caio', age: 44, born: date('1980-01-05')});
CREATE (:City {name: 'Recife'});
MATCH (a:Person {name: 'Ana'}), (b:Person {name: 'Bia'}) CREATE (a)-[:FOLLOWS {since: 2020}]->(b);
MATCH (a:Person {name: 'Bia'}), (b:Person {name: 'Caio'}) CREATE (a)-[:FOLLOWS {since: 2022}]->(b);
MATCH (a:Person {name: 'Ana'}), (c:City {name: 'Recife'}) CREATE (a)-[:LIVES_IN]->(c);
''';

void main() {
  late Directory dir;
  late String path;
  late AnakiLadybug graph;

  AnakiLadybug client(
    String file, {
    bool readOnly = false,
    bool typedCodec = true,
  }) =>
      AnakiLadybug(
        LadybugDriver(path: file, readOnly: readOnly, bufferPoolSize: pool),
        typedCodec: typedCodec,
      );

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('anaki-ladybug-test-');
    path = '${dir.path}/graph.lbug';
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
      await graph.execute(schema);
      await graph.execute(people);
      expect(File(path).existsSync(), isTrue);

      await graph.close();
      final names = dir.listSync().map((e) => e.uri.pathSegments.last).toList();
      expect(names, ['graph.lbug']);
    });

    test('the data is there after a reopen', () async {
      await graph.execute(schema);
      await graph.execute(people);
      await graph.close();

      graph = client(path);
      await graph.open();
      expect(
        await graph.scalar<int>('MATCH (p:Person) RETURN count(p) AS total'),
        3,
      );
    });

    test('an in-memory database leaves nothing on disk', () async {
      await graph.close();
      graph = AnakiLadybug(LadybugDriver.memory(bufferPoolSize: pool));
      await graph.open();
      await graph.execute('CREATE NODE TABLE T(id INT64 PRIMARY KEY)');
      await graph.execute(r'CREATE (:T {id: $id})', {'id': 7});
      expect(await graph.scalar<int>('MATCH (t:T) RETURN t.id AS id'), 7);
      // Only the file setUp created is there.
      final names = dir.listSync().map((e) => e.uri.pathSegments.last).toList();
      expect(names, ['graph.lbug']);
    });

    test('close can be called twice', () async {
      await graph.close();
      await graph.close();
      expect(graph.isOpen, isFalse);
      expect(graph.ping, throwsA(isA<NotConnectedException>()));
    });

    test('a directory that does not exist is a connection error', () async {
      await graph.close();
      graph = client('${dir.path}/missing/dir/graph.lbug');
      await expectLater(graph.open(), throwsA(isA<ConnectionException>()));
      expect(graph.isOpen, isFalse);
    });

    test('opening another client replaces the open database', () async {
      await graph.execute('CREATE NODE TABLE First(id INT64 PRIMARY KEY)');

      final otherPath = '${dir.path}/other.lbug';
      final other = client(otherPath);
      await other.open();
      await other.execute('CREATE NODE TABLE Second(id INT64 PRIMARY KEY)');

      Future<List<String>> tables(AnakiLadybug c) async => [
            for (final row in await c.query('CALL show_tables() RETURN name'))
              row['name'] as String,
          ];
      expect(await tables(other), ['Second']);

      // One database per process: the first client lost its database and
      // says so, instead of answering with the second file's data.
      await expectLater(
        graph.query('CALL show_tables() RETURN name'),
        throwsA(isA<ConnectionException>()),
      );
      // Closing it must not close the database that replaced it.
      await graph.close();
      expect(await tables(other), ['Second']);

      // The first file was closed cleanly and can be opened again.
      await other.close();
      graph = client(path);
      await graph.open();
      expect(await tables(graph), ['First']);
    });
  });

  group('Read-only', () {
    test('reads, and refuses writes', () async {
      await graph.execute(schema);
      await graph.execute(people);
      await graph.close();

      graph = client(path, readOnly: true);
      await graph.open();
      expect(
        await graph.scalar<int>('MATCH (p:Person) RETURN count(p) AS total'),
        3,
      );
      await expectLater(
        graph.execute("CREATE (:City {name: 'Olinda'})"),
        throwsA(
          isA<QueryException>()
              .having((e) => e.message, 'message', contains('read-only')),
        ),
      );
    });

    test('a file that does not exist cannot be opened', () async {
      await graph.close();
      graph = client('${dir.path}/absent.lbug', readOnly: true);
      await expectLater(graph.open(), throwsA(isA<ConnectionException>()));
      expect(File('${dir.path}/absent.lbug').existsSync(), isFalse);
    });
  });

  group('Schema', () {
    test('a schema statement answers with a message', () async {
      final rows = await graph.query(
        'CREATE NODE TABLE Person(name STRING PRIMARY KEY, age INT64)',
      );
      expect(rows.single.keys, ['result']);
      expect(rows.single['result'], contains('Person'));
    });

    test('several statements run from one script', () async {
      await graph.execute(schema);
      final rows = await graph.query(
        'CALL show_tables() RETURN name, type ORDER BY name',
      );
      expect(rows, [
        {'name': 'City', 'type': 'NODE'},
        {'name': 'FOLLOWS', 'type': 'REL'},
        {'name': 'LIVES_IN', 'type': 'REL'},
        {'name': 'Person', 'type': 'NODE'},
      ]);
    });

    test('table_info lists properties and the primary key', () async {
      await graph.execute(schema);
      final rows = await graph.query("CALL table_info('Person') RETURN *");
      expect(rows.map((r) => r['name']), ['name', 'age', 'born']);
      expect(rows.map((r) => r['type']), ['STRING', 'INT64', 'DATE']);
      expect(rows.map((r) => r['primary key']), [true, false, false]);
    });

    test('show_connection lists the ends of a relationship table', () async {
      await graph.execute(schema);
      final row = (await graph.query(
        "CALL show_connection('LIVES_IN') RETURN *",
      ))
          .single;
      expect(row['source table name'], 'Person');
      expect(row['destination table name'], 'City');
    });

    test('IF NOT EXISTS makes a schema script repeatable', () async {
      const script = '''
        CREATE NODE TABLE IF NOT EXISTS Person(name STRING PRIMARY KEY);
        CREATE REL TABLE IF NOT EXISTS FOLLOWS(FROM Person TO Person);
      ''';
      await graph.execute(script);
      await graph.execute(script);
      final tables = await graph.query(
        'CALL show_tables() RETURN name ORDER BY name',
      );
      expect(tables.map((t) => t['name']), ['FOLLOWS', 'Person']);

      await graph.execute('DROP TABLE IF EXISTS FOLLOWS; DROP TABLE IF EXISTS Nope;');
      expect(
        await graph.scalar<String>('CALL show_tables() RETURN name'),
        'Person',
      );
    });

    test('ALTER TABLE adds, renames and drops a property', () async {
      await graph.execute(schema);
      await graph.execute("CREATE (:City {name: 'Recife'})");
      await graph.execute('ALTER TABLE City ADD population INT64');
      await graph.execute('ALTER TABLE City RENAME population TO people');
      final city = await graph.scalar<LadybugNode>('MATCH (c:City) RETURN c');
      expect(city!.properties, {'name': 'Recife', 'people': null});
      await graph.execute('ALTER TABLE City DROP people');
      final again = await graph.scalar<LadybugNode>('MATCH (c:City) RETURN c');
      expect(again!.properties, {'name': 'Recife'});
    });

    test('a property the table does not declare is refused', () async {
      await graph.execute(schema);
      await expectLater(
        graph.execute("CREATE (:City {name: 'Recife', mayor: 'x'})"),
        throwsA(
          isA<QueryException>()
              .having((e) => e.details, 'details', 'Binder exception'),
        ),
      );
    });

    test('a SERIAL key numbers itself', () async {
      await graph.execute(
        'CREATE NODE TABLE Ticket(id SERIAL PRIMARY KEY, title STRING)',
      );
      await graph.executeBatch(r'CREATE (:Ticket {title: $title})', [
        {'title': 'a'},
        {'title': 'b'},
      ]);
      final ids = await graph.query('MATCH (t:Ticket) RETURN t.id AS id ORDER BY id');
      expect(ids.map((r) => r['id']), [0, 1]);
    });

    test('a node needs its table first', () async {
      await expectLater(
        graph.execute("CREATE (:Ghost {name: 'x'})"),
        throwsA(
          isA<QueryException>()
              .having((e) => e.details, 'details', 'Binder exception')
              .having((e) => e.message, 'message', contains('Ghost')),
        ),
      );
    });
  });

  group('Graph values', () {
    setUp(() async {
      await graph.execute(schema);
      await graph.execute(people);
    });

    test('a node carries its table, id and properties', () async {
      final node = await graph.scalar<LadybugNode>(
        r'MATCH (p:Person {name: $name}) RETURN p',
        {'name': 'Ana'},
      );
      expect(node!.labels, ['Person']);
      expect(node.label, 'Person');
      expect(node.id, matches(RegExp(r'^\d+:\d+$')));
      expect(node.properties, {
        'name': 'Ana',
        'age': 31,
        'born': const LadybugDate(1993, 4, 12),
      });
    });

    test('a relationship points at its nodes by their ids', () async {
      final row = (await graph.query(
        "MATCH (a:Person {name: 'Ana'})-[r:FOLLOWS]->(b:Person) RETURN a, r, b",
      ))
          .single;
      final a = row['a'] as LadybugNode;
      final b = row['b'] as LadybugNode;
      final r = row['r'] as LadybugRelationship;
      expect(r.type, 'FOLLOWS');
      expect(r.startNodeId, a.id);
      expect(r.endNodeId, b.id);
      expect(r.properties, {'since': 2020});
      expect(r.id, startsWith('${a.id}>${b.id}:FOLLOWS#'));
    });

    test('a relationship keeps its key from one query to the next', () async {
      Future<String> key(String cypher) async =>
          (await graph.scalar<LadybugRelationship>(cypher))!.id;

      final single = await key(
        "MATCH (:Person {name: 'Ana'})-[r:FOLLOWS]->() RETURN r",
      );
      // A pattern over every relationship table pads the properties with
      // those of the other tables; the key does not move.
      final any = await key(
        "MATCH (:Person {name: 'Ana'})-[r]->(:Person) RETURN r",
      );
      expect(any, single);

      final keys = await graph.query('MATCH ()-[r]->() RETURN r');
      expect(
        keys.map((row) => (row['r'] as LadybugRelationship).id).toSet(),
        hasLength(3),
      );
    });

    test('a relationship without properties has a plain key', () async {
      final r = await graph.scalar<LadybugRelationship>(
        'MATCH (:Person)-[r:LIVES_IN]->(:City) RETURN r',
      );
      expect(r!.id, '${r.startNodeId}>${r.endNodeId}:LIVES_IN');
      expect(r.properties, isEmpty);
    });

    test('a named path holds every node of the walk', () async {
      final path = await graph.scalar<LadybugPath>(
        "MATCH p = (:Person {name: 'Ana'})-[:FOLLOWS*2..2]->(:Person) RETURN p",
      );
      expect(path!.nodes.map((n) => n['name']), ['Ana', 'Bia', 'Caio']);
      expect(path.relationships.map((r) => r['since']), [2020, 2022]);
      expect(path.length, 2);
      expect(path.relationships.first.startNodeId, path.nodes.first.id);
      expect(path.relationships.last.endNodeId, path.nodes.last.id);
    });

    test('a recursive relationship holds only the nodes in between', () async {
      final path = await graph.scalar<LadybugPath>(
        "MATCH (:Person {name: 'Ana'})-[e:FOLLOWS*2..2]->(:Person) RETURN e",
      );
      expect(path!.nodes.map((n) => n['name']), ['Bia']);
      expect(path.relationships, hasLength(2));
    });

    test('id(n) is an internal id that can be sent back', () async {
      final ana = (await graph.scalar<LadybugNode>(
        "MATCH (p:Person {name: 'Ana'}) RETURN p",
      ))!;
      final id = await graph.scalar<LadybugInternalId>(
        "MATCH (p:Person {name: 'Ana'}) RETURN id(p) AS id",
      );
      expect(id, ana.internalId);
      expect(id.toString(), ana.id);

      expect(
        await graph.scalar<String>(
          r'MATCH (p:Person) WHERE id(p) = $id RETURN p.name AS name',
          {'id': ana.internalId},
        ),
        'Ana',
      );
    });

    test('typedCodec: false returns the tagged maps', () async {
      await graph.close();
      graph = client(path, typedCodec: false);
      await graph.open();

      final row = (await graph.query(
        "MATCH (a:Person {name: 'Ana'})-[r:LIVES_IN]->(c:City) "
        'RETURN a, r, c, a.born AS born, id(a) AS id',
      ))
          .single;
      final a = row['a'] as Map<String, dynamic>;
      final r = row['r'] as Map<String, dynamic>;
      final c = row['c'] as Map<String, dynamic>;

      expect(a[r'$type'], 'node');
      expect(a['labels'], ['Person']);
      expect(a['properties'], {
        'name': 'Ana',
        'age': 31,
        'born': {r'$type': 'date', 'value': '1993-04-12'},
      });
      expect(r, {
        r'$type': 'relationship',
        'id': '${a['id']}>${c['id']}:LIVES_IN',
        'startNodeId': a['id'],
        'endNodeId': c['id'],
        'type': 'LIVES_IN',
        'properties': <String, dynamic>{},
      });
      expect(row['born'], {r'$type': 'date', 'value': '1993-04-12'});
      expect(row['id'], {r'$type': 'internalId', 'value': a['id']});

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
    setUp(() async {
      await graph.execute(schema);
      await graph.execute(people);
    });

    test('a pattern over every table pads properties with nulls', () async {
      final rows = await graph.query('MATCH (n) RETURN n');
      final city = rows
          .map((r) => r['n'] as LadybugNode)
          .firstWhere((n) => n.label == 'City');
      expect(city['name'], 'Recife');
      expect(city.properties.keys, containsAll(['name', 'age', 'born']));
      expect(city['age'], isNull);
    });

    test('the engine does not sort by node or by internal id', () async {
      await expectLater(
        graph.query('MATCH (p:Person) RETURN p ORDER BY p'),
        throwsA(isA<QueryException>()),
      );
      await expectLater(
        graph.query('MATCH (p:Person) RETURN p.name AS name ORDER BY id(p)'),
        throwsA(isA<QueryException>()),
      );
    });

    test('columns keep the order of the RETURN clause', () async {
      final row = (await graph.query(
        "MATCH (p:Person {name: 'Ana'}) RETURN p.name AS zeta, p.age AS alpha, 1 AS mid",
      ))
          .single;
      expect(row.keys, ['zeta', 'alpha', 'mid']);
    });

    test('a write without RETURN yields no rows', () async {
      expect(await graph.query("CREATE (:City {name: 'Olinda'})"), isEmpty);
    });

    test('a script returns the rows of its last statement', () async {
      final rows = await graph.query(
        "CREATE (:City {name: 'Olinda'}); "
        "CREATE (:City {name: 'Natal; RN'}); // the ; above is text\n"
        'MATCH (c:City) RETURN c.name AS name ORDER BY name;',
      );
      expect(rows.map((r) => r['name']), ['Natal; RN', 'Olinda', 'Recife']);
    });

    test('a script stops at the statement that fails and says which', () async {
      await expectLater(
        graph.execute(
          "CREATE (:City {name: 'Olinda'}); "
          "CREATE (:Ghost {name: 'x'}); "
          "CREATE (:City {name: 'Natal'});",
        ),
        throwsA(
          isA<QueryException>()
              .having((e) => e.message, 'message', contains('Ghost')),
        ),
      );
      // Each statement commits on its own: the first stays, the third never
      // ran.
      final names = await graph.query(
        'MATCH (c:City) RETURN c.name AS name ORDER BY name',
      );
      expect(names.map((r) => r['name']), ['Olinda', 'Recife']);
    });

    test('a script inside a transaction is all or nothing', () async {
      await expectLater(
        graph.transaction(
          (tx) => tx.execute(
            "CREATE (:City {name: 'Olinda'}); CREATE (:Ghost {name: 'x'});",
          ),
        ),
        throwsA(isA<QueryException>()),
      );
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        1,
      );
    });

    test('a write with RETURN says what it touched', () async {
      final updated = await graph.scalar<int>(
        r'MATCH (p:Person) WHERE p.age > $min SET p.age = p.age + 1 '
        'RETURN count(p) AS updated',
        {'min': 30},
      );
      expect(updated, 2);
    });

    test('rows map to objects', () async {
      final found = await graph.query(
        'MATCH (p:Person) RETURN p.name AS name, p.age AS age ORDER BY name',
        null,
        PersonDTO.fromJson,
      );
      expect(found.map((p) => '${p.name}:${p.age}'), [
        'Ana:31',
        'Bia:27',
        'Caio:44',
      ]);
    });

    test('queryFirst and scalar', () async {
      expect(
        await graph.queryFirst(
          'MATCH (p:Person) RETURN p.name AS name ORDER BY name',
        ),
        {'name': 'Ana'},
      );
      expect(
        await graph.queryFirst("MATCH (p:Person {name: 'Nobody'}) RETURN p"),
        isNull,
      );
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        1,
      );
    });
  });

  group('Values', () {
    Future<dynamic> echo(dynamic value) =>
        graph.scalar<dynamic>(r'RETURN $v AS v', {'v': value});

    test('scalars', () async {
      expect(await echo(42), 42);
      expect(await echo(-7), -7);
      expect(await echo(1.5), 1.5);
      expect(await echo(true), true);
      expect(await echo('olá, grafo'), 'olá, grafo');
    });

    test('lists and structs', () async {
      expect(await echo([1, 2, 3]), [1, 2, 3]);
      expect(await echo(['a', 'b']), ['a', 'b']);
      expect(await echo([1, 2.5]), [1.0, 2.5]);
      expect(
        await echo({
          'name': 'Ana',
          'tags': ['x', 'y'],
        }),
        {
          'name': 'Ana',
          'tags': ['x', 'y'],
        },
      );
    });

    test('temporal values', () async {
      expect(await echo(const LadybugDate(2024, 2, 29)),
          const LadybugDate(2024, 2, 29));

      final instant = DateTime.utc(2024, 1, 31, 10, 30, 15, 123, 456);
      expect(await echo(instant), instant);

      // A local DateTime is stored as its instant and comes back in UTC.
      final local = DateTime(2024, 6, 15, 12, 0, 1);
      final back = await echo(local) as DateTime;
      expect(back.isUtc, isTrue);
      expect(back, local.toUtc());

      const span = Duration(days: 3, hours: 4, milliseconds: 250);
      expect(await echo(span), span);
    });

    test('an interval with a month counts it as 30 days', () async {
      expect(
        await graph.scalar<Duration>("RETURN interval('1 month 2 days') AS v"),
        const Duration(days: 32),
      );
    });

    test('bytes, wide integers and special floats', () async {
      final bytes = Uint8List.fromList([0, 1, 2, 254, 255]);
      expect(await echo(bytes), bytes);

      final wide = BigInt.parse('170141183460469231731687303715884105727');
      expect(await echo(wide), wide);
      // A wide integer that fits 64 bits comes back as an int.
      expect(await echo(BigInt.from(12)), 12);

      expect((await echo(double.nan) as double).isNaN, isTrue);
      expect(await echo(double.infinity), double.infinity);
    });

    test('engine-side types without a Dart class come as text', () async {
      final row = (await graph.query(
        "RETURN uuid('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11') AS id, "
        "CAST('12.50' AS DECIMAL(10, 2)) AS price",
      ))
          .single;
      expect(row['id'], 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11');
      expect(row['price'], '12.50');
    });

    test('null is null', () async {
      await graph.execute(schema);
      await graph.execute(r'CREATE (:Person {name: $name})', {'name': 'Zé'});
      final node = await graph.scalar<LadybugNode>(
        "MATCH (p:Person {name: 'Zé'}) RETURN p",
      );
      expect(node!.properties, {'name': 'Zé', 'age': null, 'born': null});
    });

    test('values survive a trip through a table', () async {
      await graph.execute(
        'CREATE NODE TABLE Event(id INT64 PRIMARY KEY, at TIMESTAMP, '
        'day DATE, took INTERVAL, payload BLOB, tags STRING[], score DOUBLE)',
      );
      final at = DateTime.utc(2025, 3, 9, 14, 5, 6, 789);
      await graph.execute(
        r'CREATE (:Event {id: $id, at: $at, day: $day, took: $took, '
        r'payload: $payload, tags: $tags, score: $score})',
        {
          'id': 1,
          'at': at,
          'day': const LadybugDate(2025, 3, 9),
          'took': const Duration(minutes: 90),
          'payload': Uint8List.fromList([7, 7, 7]),
          'tags': ['a', 'b'],
          'score': 9.75,
        },
      );
      final event = await graph.scalar<LadybugNode>('MATCH (e:Event) RETURN e');
      expect(event!.properties, {
        'id': 1,
        'at': at,
        'day': const LadybugDate(2025, 3, 9),
        'took': const Duration(minutes: 90),
        'payload': Uint8List.fromList([7, 7, 7]),
        'tags': ['a', 'b'],
        'score': 9.75,
      });
    });
  });

  group('Errors', () {
    test('a syntax error keeps the statement and the kind', () async {
      await expectLater(
        graph.query('MATCH (n RETURN n'),
        throwsA(
          isA<QueryException>()
              .having((e) => e.details, 'details', 'Parser exception')
              .having((e) => e.sql, 'sql', 'MATCH (n RETURN n'),
        ),
      );
    });

    test('a duplicated primary key is a runtime exception', () async {
      await graph.execute(schema);
      await graph.execute("CREATE (:City {name: 'Recife'})");
      await expectLater(
        graph.execute("CREATE (:City {name: 'Recife'})"),
        throwsA(
          isA<QueryException>()
              .having((e) => e.details, 'details', 'Runtime exception')
              .having((e) => e.message, 'message', contains('primary key')),
        ),
      );
    });

    test('a parameter the engine cannot take is refused', () async {
      await expectLater(
        graph.query(r'RETURN $v AS v', {
          'v': {r'$type': 'point', 'srid': 4326, 'x': 1, 'y': 2},
        }),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('the database works after an error', () async {
      await expectLater(graph.query('NOT CYPHER'), throwsA(isA<QueryException>()));
      expect(await graph.scalar<int>('RETURN 1 AS ok'), 1);
    });
  });

  group('executeBatch', () {
    setUp(() => graph.execute(schema));

    test('runs once per entry', () async {
      await graph.executeBatch(r'CREATE (:City {name: $name})', [
        {'name': 'Recife'},
        {'name': 'Olinda'},
        {'name': 'Natal'},
      ]);
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        3,
      );
    });

    test('UNWIND takes a list of maps in one statement', () async {
      await graph.execute(
        r'UNWIND $rows AS row CREATE (:City {name: row.name})',
        {
          'rows': [
            {'name': 'Recife'},
            {'name': 'Olinda'},
          ],
        },
      );
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        2,
      );
    });

    test('is all or nothing', () async {
      await expectLater(
        graph.executeBatch(r'CREATE (:City {name: $name})', [
          {'name': 'Recife'},
          {'name': 'Olinda'},
          {'name': 'Recife'},
        ]),
        throwsA(isA<QueryException>()),
      );
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        0,
      );
    });
  });

  group('transaction', () {
    setUp(() => graph.execute(schema));

    test('commits', () async {
      final result = await graph.transaction((tx) async {
        await tx.execute("CREATE (:City {name: 'Recife'})");
        await tx.execute("CREATE (:City {name: 'Olinda'})");
        return 'done';
      });
      expect(result, 'done');
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        2,
      );
    });

    test('rolls back data and schema', () async {
      await expectLater(
        graph.transaction((tx) async {
          await tx.execute("CREATE (:City {name: 'Recife'})");
          await tx.execute('CREATE NODE TABLE Temp(id INT64 PRIMARY KEY)');
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        0,
      );
      final tables = await graph.query('CALL show_tables() RETURN name');
      expect(tables.map((t) => t['name']), isNot(contains('Temp')));
    });

    test('a failed statement rolls back and its error comes out', () async {
      await graph.execute("CREATE (:City {name: 'Recife'})");
      await expectLater(
        graph.transaction((tx) async {
          await tx.execute("CREATE (:City {name: 'Olinda'})");
          await tx.execute("CREATE (:City {name: 'Recife'})");
        }),
        throwsA(
          isA<QueryException>()
              .having((e) => e.details, 'details', 'Runtime exception'),
        ),
      );
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        1,
      );
    });

    test('nothing runs in a transaction after a statement failed', () async {
      Object? later;
      await expectLater(
        graph.transaction((tx) async {
          await tx.execute("CREATE (:City {name: 'Olinda'})");
          try {
            await tx.execute("CREATE (:Ghost {name: 'x'})");
          } on QueryException {
            // Swallowed on purpose: the transaction is over all the same.
          }
          try {
            await tx.execute("CREATE (:City {name: 'Natal'})");
          } catch (e) {
            later = e;
          }
        }),
        // The commit reports that nothing was kept.
        throwsA(
          isA<TransactionException>().having(
            (e) => e.message,
            'message',
            contains('nothing was committed'),
          ),
        ),
      );
      expect(later, isA<TransactionException>());
      // Neither city is there: the second create did not slip through on
      // its own.
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        0,
      );
    });

    test('BEGIN and COMMIT typed as Cypher work like the calls', () async {
      await graph.execute('BEGIN TRANSACTION');
      await graph.execute("CREATE (:City {name: 'Recife'})");
      // The call sees the transaction that was opened as text.
      await expectLater(
        graph.transaction((tx) async {}),
        throwsA(isA<TransactionException>()),
      );
      await graph.execute('ROLLBACK');
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        0,
      );
    });

    test('does not nest', () async {
      await expectLater(
        graph.transaction((tx) async {
          await tx.transaction((inner) async {});
        }),
        throwsA(isA<TransactionException>()),
      );
      // The outer transaction was rolled back and a new one can start.
      await graph.transaction((tx) async {
        await tx.execute("CREATE (:City {name: 'Natal'})");
      });
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        1,
      );
    });

    test('a batch joins the surrounding transaction', () async {
      await expectLater(
        graph.transaction((tx) async {
          await tx.executeBatch(r'CREATE (:City {name: $name})', [
            {'name': 'Recife'},
            {'name': 'Olinda'},
          ]);
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        0,
      );
    });

    test('closing rolls back what was left open', () async {
      // A begin with no commit.
      await graph.query('BEGIN TRANSACTION');
      await graph.execute("CREATE (:City {name: 'Recife'})");
      await graph.close();

      graph = client(path);
      await graph.open();
      expect(
        await graph.scalar<int>('MATCH (c:City) RETURN count(c) AS total'),
        0,
      );
    });
  });
}
