import 'dart:convert';
import 'dart:typed_data';

import 'package:anaki_ladybug/anaki_ladybug.dart';
import 'package:test/test.dart';

const String type = r'$type';

void main() {
  group('ladybugEncode', () {
    test('scalars, lists and maps pass through', () {
      expect(ladybugEncode(null), isNull);
      expect(ladybugEncode(true), true);
      expect(ladybugEncode(42), 42);
      expect(ladybugEncode(1.5), 1.5);
      expect(ladybugEncode('text'), 'text');
      expect(ladybugEncode([1, 'a', null]), [1, 'a', null]);
      expect(
        ladybugEncode({
          'a': 1,
          'b': {'c': [2]},
        }),
        {
          'a': 1,
          'b': {'c': [2]},
        },
      );
    });

    test('non-finite doubles are tagged', () {
      expect(ladybugEncode(double.nan), {type: 'float', 'value': 'NaN'});
      expect(
        ladybugEncode(double.infinity),
        {type: 'float', 'value': 'Infinity'},
      );
      expect(
        ladybugEncode(double.negativeInfinity),
        {type: 'float', 'value': '-Infinity'},
      );
    });

    test('a UTC DateTime keeps its Z', () {
      expect(
        ladybugEncode(DateTime.utc(2024, 1, 31, 10, 30, 15, 123, 456)),
        {type: 'dateTime', 'value': '2024-01-31T10:30:15.123456Z'},
      );
    });

    test('a local DateTime carries its own offset', () {
      final local = DateTime(2024, 6, 15, 12);
      final encoded = ladybugEncode(local) as Map;
      expect(encoded[type], 'dateTime');
      // Whatever the zone of the machine, the text parses back to the instant.
      expect(
        DateTime.parse(encoded['value'] as String).toUtc(),
        local.toUtc(),
      );
      expect(encoded['value'], matches(RegExp(r'[+-]\d{2}:\d{2}$')));
    });

    test('a Duration becomes whole seconds plus nanoseconds', () {
      expect(
        ladybugEncode(const Duration(days: 2, hours: 3, microseconds: 7)),
        {
          type: 'duration',
          'months': 0,
          'days': 0,
          'seconds': 2 * 86400 + 3 * 3600,
          'nanoseconds': 7000,
        },
      );
    });

    test('a negative Duration keeps a non-negative fraction', () {
      expect(ladybugEncode(const Duration(milliseconds: -1500)), {
        type: 'duration',
        'months': 0,
        'days': 0,
        'seconds': -2,
        'nanoseconds': 500000000,
      });
    });

    test('date, BigInt, internal id and bytes', () {
      expect(
        ladybugEncode(const LadybugDate(2024, 2, 29)),
        {type: 'date', 'value': '2024-02-29'},
      );
      expect(
        ladybugEncode(BigInt.parse('170141183460469231731687303715884105727')),
        {type: 'bigInt', 'value': '170141183460469231731687303715884105727'},
      );
      expect(
        ladybugEncode(const LadybugInternalId(3, 14)),
        {type: 'internalId', 'value': '3:14'},
      );
      expect(
        ladybugEncode(Uint8List.fromList([0, 1, 255])),
        {type: 'bytes', 'base64': base64Encode([0, 1, 255])},
      );
    });

    test('nested values are encoded too', () {
      expect(
        ladybugEncode({
          'when': [const LadybugDate(2024, 1, 1)],
        }),
        {
          'when': [
            {type: 'date', 'value': '2024-01-01'},
          ],
        },
      );
    });

    test('graph values are refused', () {
      const node = LadybugNode(id: '0:0', labels: ['Person']);
      const rel = LadybugRelationship(
        id: '0:0>0:1:KNOWS',
        startNodeId: '0:0',
        endNodeId: '0:1',
        type: 'KNOWS',
      );
      expect(() => ladybugEncode(node), throwsArgumentError);
      expect(() => ladybugEncode(rel), throwsArgumentError);
      expect(() => ladybugEncode(const LadybugPath()), throwsArgumentError);
    });

    test('maps with odd keys and arbitrary objects are refused', () {
      expect(() => ladybugEncode({1: 'a'}), throwsArgumentError);
      expect(() => ladybugEncode({type: 'date'}), throwsArgumentError);
      expect(() => ladybugEncode(Object()), throwsArgumentError);
    });

    test('ladybugEncodeParams treats null and empty alike', () {
      expect(ladybugEncodeParams(null), isEmpty);
      expect(ladybugEncodeParams({}), isEmpty);
      expect(ladybugEncodeParams({'a': 1}), {'a': 1});
    });
  });

  group('ladybugDecode', () {
    test('plain data recurses untouched', () {
      expect(
        ladybugDecode({
          'a': [1, 'x', null],
          'b': {'c': true},
        }),
        {
          'a': [1, 'x', null],
          'b': {'c': true},
        },
      );
    });

    test('node', () {
      final node = ladybugDecode({
        type: 'node',
        'id': '2:7',
        'labels': ['Person'],
        'properties': {
          'name': 'Ana',
          'born': {type: 'date', 'value': '1990-05-17'},
        },
      }) as LadybugNode;
      expect(node.id, '2:7');
      expect(node.internalId, const LadybugInternalId(2, 7));
      expect(node.labels, ['Person']);
      expect(node.label, 'Person');
      expect(node.hasLabel('Person'), isTrue);
      expect(node['name'], 'Ana');
      expect(node['born'], const LadybugDate(1990, 5, 17));
    });

    test('relationship', () {
      final rel = ladybugDecode({
        type: 'relationship',
        'id': '0:0>0:1:FOLLOWS#00000000deadbeef',
        'startNodeId': '0:0',
        'endNodeId': '0:1',
        'type': 'FOLLOWS',
        'properties': {'since': 2020},
      }) as LadybugRelationship;
      expect(rel.id, '0:0>0:1:FOLLOWS#00000000deadbeef');
      expect(rel.startNodeId, '0:0');
      expect(rel.endNodeId, '0:1');
      expect(rel.type, 'FOLLOWS');
      expect(rel['since'], 2020);
    });

    test('path', () {
      Map<String, dynamic> node(String id) => {
            type: 'node',
            'id': id,
            'labels': ['Person'],
            'properties': <String, dynamic>{},
          };
      final path = ladybugDecode({
        type: 'path',
        'nodes': [node('0:0'), node('0:1')],
        'relationships': [
          {
            type: 'relationship',
            'id': '0:0>0:1:FOLLOWS',
            'startNodeId': '0:0',
            'endNodeId': '0:1',
            'type': 'FOLLOWS',
            'properties': <String, dynamic>{},
          },
        ],
      }) as LadybugPath;
      expect(path.nodes.map((n) => n.id), ['0:0', '0:1']);
      expect(path.relationships.single.type, 'FOLLOWS');
      expect(path.length, 1);
    });

    test('temporal values', () {
      expect(
        ladybugDecode({type: 'date', 'value': '2024-02-29'}),
        const LadybugDate(2024, 2, 29),
      );
      final instant = ladybugDecode({
        type: 'dateTime',
        'value': '2024-01-31T10:30:15.123456+00:00',
      }) as DateTime;
      expect(instant.isUtc, isTrue);
      expect(instant, DateTime.utc(2024, 1, 31, 10, 30, 15, 123, 456));
    });

    test('duration, counting a month as 30 days', () {
      expect(
        ladybugDecode({
          type: 'duration',
          'months': 0,
          'days': 2,
          'seconds': 3,
          'nanoseconds': 4000,
        }),
        const Duration(days: 2, seconds: 3, microseconds: 4),
      );
      expect(
        ladybugDecode({
          type: 'duration',
          'months': 1,
          'days': 0,
          'seconds': 0,
          'nanoseconds': 0,
        }),
        const Duration(days: 30),
      );
    });

    test('internal id, BigInt, bytes and floats', () {
      expect(
        ladybugDecode({type: 'internalId', 'value': '3:14'}),
        const LadybugInternalId(3, 14),
      );
      expect(
        ladybugDecode({type: 'bigInt', 'value': '18446744073709551615'}),
        BigInt.parse('18446744073709551615'),
      );
      expect(
        ladybugDecode({type: 'bytes', 'base64': base64Encode([9, 8, 7])}),
        Uint8List.fromList([9, 8, 7]),
      );
      expect((ladybugDecode({type: 'float', 'value': 'NaN'}) as double).isNaN,
          isTrue);
      expect(
        ladybugDecode({type: 'float', 'value': '-Infinity'}),
        double.negativeInfinity,
      );
      expect(
        () => ladybugDecode({type: 'float', 'value': 'huge'}),
        throwsFormatException,
      );
    });

    test('an unknown tag stays a map', () {
      expect(
        ladybugDecode({type: 'mystery', 'value': 1}),
        {type: 'mystery', 'value': 1},
      );
    });
  });

  group('round trip', () {
    test('what is encoded decodes to the same value', () {
      final values = <dynamic>[
        const LadybugDate(1999, 12, 31),
        DateTime.utc(2024, 3, 10, 8, 0, 0, 5),
        const Duration(hours: 49, milliseconds: 250),
        const Duration(seconds: -90),
        BigInt.from(-7),
        const LadybugInternalId(1, 2),
        Uint8List.fromList([1, 2, 3]),
        double.infinity,
      ];
      for (final value in values) {
        expect(ladybugDecode(ladybugEncode(value)), value, reason: '$value');
      }
    });
  });

  group('types', () {
    test('LadybugInternalId parses and prints table:offset', () {
      expect(LadybugInternalId.parse('12:345').table, 12);
      expect(LadybugInternalId.parse('12:345').offset, 345);
      expect(const LadybugInternalId(12, 345).toString(), '12:345');
      expect(() => LadybugInternalId.parse('12'), throwsFormatException);
      expect(() => LadybugInternalId.parse('a:b'), throwsFormatException);
    });

    test('LadybugDate parses, prints and converts', () {
      expect(LadybugDate.parse('0987-01-02').toString(), '0987-01-02');
      expect(const LadybugDate(2024, 2, 29).toDateTime(), DateTime.utc(2024, 2, 29));
      expect(
        LadybugDate.fromDateTime(DateTime(2024, 12, 25, 23, 59)),
        const LadybugDate(2024, 12, 25),
      );
      expect(() => LadybugDate.parse('2024/01/01'), throwsFormatException);
    });

    test('nodes compare by id, labels and properties', () {
      const a = LadybugNode(id: '0:0', labels: ['P'], properties: {'n': 1});
      const b = LadybugNode(id: '0:0', labels: ['P'], properties: {'n': 1});
      const c = LadybugNode(id: '0:0', labels: ['P'], properties: {'n': 2});
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
      expect(const LadybugNode(id: '0:0').label, '');
    });

    test('relationships and paths compare by value', () {
      const r1 = LadybugRelationship(
        id: 'k',
        startNodeId: '0:0',
        endNodeId: '0:1',
        type: 'T',
        properties: {'w': [1, 2]},
      );
      const r2 = LadybugRelationship(
        id: 'k',
        startNodeId: '0:0',
        endNodeId: '0:1',
        type: 'T',
        properties: {'w': [1, 2]},
      );
      expect(r1, r2);
      expect(
        const LadybugPath(relationships: [r1]),
        const LadybugPath(relationships: [r2]),
      );
    });
  });
}
