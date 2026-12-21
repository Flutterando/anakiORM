import 'package:anaki_grafeo/anaki_grafeo.dart';
import 'package:anaki_orm/anaki_orm.dart';
import 'package:test/test.dart';

/// In-memory fake driver capturing what the client sends.
class FakeGrafeoDriver implements GrafeoDriverBase {
  final List<String> callLog = [];
  String? lastCypher;
  Map<String, dynamic>? lastParams;
  List<Map<String, dynamic>>? lastParamsList;
  List<Map<String, dynamic>> nextRows = [];
  int nextChanges = 0;
  bool isOpen = false;
  Object? failCommitWith;
  Object? failRollbackWith;

  @override
  Future<void> rawOpen() async {
    callLog.add('open');
    isOpen = true;
  }

  @override
  Future<void> rawClose() async {
    callLog.add('close');
    isOpen = false;
  }

  @override
  Future<bool> rawPing() async {
    callLog.add('ping');
    return isOpen;
  }

  @override
  Future<List<Map<String, dynamic>>> rawQuery(
    String cypher,
    Map<String, dynamic> params,
  ) async {
    callLog.add('query');
    lastCypher = cypher;
    lastParams = params;
    return nextRows;
  }

  @override
  Future<int> rawExecute(String cypher, Map<String, dynamic> params) async {
    callLog.add('execute');
    lastCypher = cypher;
    lastParams = params;
    return nextChanges;
  }

  @override
  Future<int> rawExecuteBatch(
    String cypher,
    List<Map<String, dynamic>> paramsList,
  ) async {
    callLog.add('executeBatch:${paramsList.length}');
    lastCypher = cypher;
    lastParamsList = paramsList;
    return nextChanges;
  }

  @override
  Future<void> rawBeginTransaction() async => callLog.add('begin');

  @override
  Future<void> rawCommit() async {
    callLog.add('commit');
    final failure = failCommitWith;
    if (failure != null) throw failure;
  }

  @override
  Future<void> rawRollback() async {
    callLog.add('rollback');
    final failure = failRollbackWith;
    if (failure != null) throw failure;
  }
}

class UserDTO {
  final String name;
  final int age;

  UserDTO(this.name, this.age);

  factory UserDTO.fromJson(Map<String, dynamic> json) =>
      UserDTO(json['name'] as String, json['age'] as int);
}

void main() {
  late FakeGrafeoDriver driver;
  late AnakiGrafeo graph;

  setUp(() async {
    driver = FakeGrafeoDriver();
    graph = AnakiGrafeo(driver);
    await graph.open();
  });

  group('Lifecycle', () {
    test('open/close flip isOpen', () async {
      expect(graph.isOpen, isTrue);
      await graph.close();
      expect(graph.isOpen, isFalse);
      expect(driver.callLog, ['open', 'close']);
    });

    test('ping delegates to the driver', () async {
      expect(await graph.ping(), isTrue);
    });

    test('everything throws NotConnectedException before open', () async {
      final closed = AnakiGrafeo(FakeGrafeoDriver());
      expect(closed.ping, throwsA(isA<NotConnectedException>()));
      expect(
        () => closed.query('RETURN 1'),
        throwsA(isA<NotConnectedException>()),
      );
      expect(
        () => closed.execute('RETURN 1'),
        throwsA(isA<NotConnectedException>()),
      );
      expect(
        () => closed.executeBatch('RETURN 1', [{}]),
        throwsA(isA<NotConnectedException>()),
      );
      expect(
        () => closed.transaction((tx) async {}),
        throwsA(isA<NotConnectedException>()),
      );
    });
  });

  group('query', () {
    test('sends the Cypher as is and encodes the parameters', () async {
      await graph.query(r'MATCH (p:Person) WHERE p.born = $born RETURN p', {
        'born': const GrafeoDate(1990, 5, 17),
        'tags': ['a', 'b'],
      });
      expect(
        driver.lastCypher,
        r'MATCH (p:Person) WHERE p.born = $born RETURN p',
      );
      expect(driver.lastParams, {
        'born': {r'$type': 'date', 'value': '1990-05-17'},
        'tags': ['a', 'b'],
      });
    });

    test('no parameters is an empty map', () async {
      await graph.query('RETURN 1 AS x');
      expect(driver.lastParams, isEmpty);
    });

    test('decodes typed values in the rows', () async {
      driver.nextRows = [
        {
          'p': {
            r'$type': 'node',
            'id': 7,
            'labels': ['Admin', 'Person'],
            'properties': {'name': 'Ana'},
          },
          'total': 3,
        },
      ];
      final rows = await graph.query('MATCH (p) RETURN p, count(*) AS total');
      final node = rows.single['p'] as GrafeoNode;
      expect(node.id, 7);
      expect(node.labels, ['Admin', 'Person']);
      expect(node['name'], 'Ana');
      expect(rows.single['total'], 3);
    });

    test(r'a column named $type is not mistaken for a typed value', () async {
      driver.nextRows = [
        {r'$type': 'node', 'id': 1},
      ];
      final rows = await graph.query(r'RETURN "node" AS `$type`, 1 AS id');
      expect(rows.single, {r'$type': 'node', 'id': 1});
    });

    test('maps rows with the per-call function', () async {
      driver.nextRows = [
        {'name': 'Ana', 'age': 30},
        {'name': 'Bia', 'age': 25},
      ];
      final users = await graph.query(
        'MATCH (p:Person) RETURN p.name AS name, p.age AS age',
        null,
        UserDTO.fromJson,
      );
      expect(users.map((u) => u.name), ['Ana', 'Bia']);
    });

    test('maps rows with the client RowAdapter', () async {
      final adapted = AnakiGrafeo(
        driver,
        adapter: RowAdapter(
          <T>(row) => UserDTO.fromJson(row) as T,
          <T>(entity) => <String, dynamic>{},
        ),
      );
      await adapted.open();
      driver.nextRows = [
        {'name': 'Ana', 'age': 30},
      ];
      final users = await adapted.query<UserDTO>('MATCH (p) RETURN p');
      expect(users.single.age, 30);
    });

    test('typedCodec: false leaves parameters and rows raw', () async {
      final raw = AnakiGrafeo(driver, typedCodec: false);
      await raw.open();
      final node = {
        r'$type': 'node',
        'id': 7,
        'labels': ['Person'],
        'properties': <String, dynamic>{},
      };
      driver.nextRows = [
        {'p': node},
      ];
      final params = {
        'born': {r'$type': 'date', 'value': '1990-05-17'},
      };
      final rows = await raw.query('MATCH (p) RETURN p', params);
      expect(driver.lastParams, params);
      expect(rows.single['p'], node);
    });
  });

  group('queryFirst and scalar', () {
    test('queryFirst returns the first row or null', () async {
      expect(await graph.queryFirst('MATCH (p) RETURN p'), isNull);
      driver.nextRows = [
        {'x': 1},
        {'x': 2},
      ];
      expect(await graph.queryFirst('UNWIND [1, 2] AS x RETURN x'), {'x': 1});
    });

    test('scalar returns the single value', () async {
      driver.nextRows = [
        {'total': 42},
      ];
      expect(await graph.scalar<int>('MATCH (n) RETURN count(n) AS total'), 42);
    });

    test('scalar returns null without rows', () async {
      expect(await graph.scalar<int>('MATCH (n:Nope) RETURN n.x'), isNull);
    });

    test('scalar refuses more than one column', () async {
      driver.nextRows = [
        {'a': 1, 'b': 2},
      ];
      expect(() => graph.scalar('RETURN 1 AS a, 2 AS b'), throwsStateError);
    });
  });

  group('execute', () {
    test('returns what the driver counted', () async {
      driver.nextChanges = 3;
      expect(await graph.execute("CREATE (:Person {name: 'Ana'})"), 3);
    });

    test('encodes parameters', () async {
      await graph.execute(
        r'CREATE (:Person {name: $name, at: $at})',
        {'name': 'Ana', 'at': DateTime.utc(2024, 1, 31)},
      );
      expect(driver.lastParams, {
        'name': 'Ana',
        'at': {r'$type': 'dateTime', 'value': '2024-01-31T00:00:00.000Z'},
      });
    });

    test('an invalid parameter never reaches the driver', () async {
      expect(
        () => graph.execute(r'CREATE (:X {v: $v})', {'v': Object()}),
        throwsArgumentError,
      );
      expect(driver.callLog, ['open']);
    });
  });

  group('executeBatch', () {
    test('encodes every entry', () async {
      await graph.executeBatch(r'CREATE (:D {on: $on})', [
        {'on': const GrafeoDate(2024, 1, 1)},
        {'on': const GrafeoDate(2024, 1, 2)},
      ]);
      expect(driver.lastParamsList, [
        {
          'on': {r'$type': 'date', 'value': '2024-01-01'},
        },
        {
          'on': {r'$type': 'date', 'value': '2024-01-02'},
        },
      ]);
    });

    test('returns what the driver counted', () async {
      driver.nextChanges = 6;
      expect(
        await graph.executeBatch(r'CREATE (:D {n: $n})', [
          {'n': 1},
          {'n': 2},
        ]),
        6,
      );
      expect(driver.callLog, ['open', 'executeBatch:2']);
    });

    test('an empty list does not reach the driver', () async {
      expect(await graph.executeBatch('CREATE (:X)', []), 0);
      expect(driver.callLog, ['open']);
    });
  });

  group('transaction', () {
    test('commits and returns the callback result', () async {
      final result = await graph.transaction((tx) async {
        await tx.execute('CREATE (:X)');
        return 7;
      });
      expect(result, 7);
      expect(driver.callLog, ['open', 'begin', 'execute', 'commit']);
    });

    test('rolls back and rethrows when the callback throws', () async {
      await expectLater(
        graph.transaction((tx) async {
          await tx.execute('CREATE (:X)');
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(driver.callLog, ['open', 'begin', 'execute', 'rollback']);
    });

    test('one inside another begins and ends its own level', () async {
      await graph.transaction((outer) async {
        await outer.execute('CREATE (:X)');
        await expectLater(
          outer.transaction((inner) async {
            await inner.execute('CREATE (:Y)');
            throw StateError('boom');
          }),
          throwsStateError,
        );
        await outer.transaction((inner) => inner.execute('CREATE (:Z)'));
      });
      expect(driver.callLog, [
        'open',
        'begin',
        'execute',
        'begin',
        'execute',
        'rollback',
        'begin',
        'execute',
        'commit',
        'commit',
      ]);
    });

    test('a failed commit is reported as is, without a rollback', () async {
      driver.failCommitWith = const TransactionException('commit failed');
      await expectLater(
        graph.transaction((tx) async {}),
        throwsA(
          isA<TransactionException>()
              .having((e) => e.message, 'message', 'commit failed'),
        ),
      );
      expect(driver.callLog, ['open', 'begin', 'commit']);
    });

    test('a failed rollback keeps the original error in the details', () async {
      driver.failRollbackWith = const TransactionException('rollback failed');
      await expectLater(
        graph.transaction((tx) async => throw StateError('boom')),
        throwsA(
          isA<TransactionException>()
              .having((e) => e.message, 'message', 'Transaction rollback failed')
              .having((e) => e.details, 'details', contains('boom'))
              .having((e) => e.details, 'details', contains('rollback failed')),
        ),
      );
    });
  });
}
