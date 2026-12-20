import 'dart:typed_data';

import 'package:anaki_neo4j/anaki_neo4j.dart';
import 'package:test/test.dart';

void main() {
  group('neo4jEncode', () {
    test('scalars, lists and maps pass through', () {
      final value = {
        'i': 1,
        'd': 1.5,
        's': 'x',
        'b': true,
        'n': null,
        'l': [
          1,
          {'k': 'v'},
        ],
      };
      expect(neo4jEncode(value), value);
    });

    test('a whole double stays a double', () {
      expect(neo4jEncode(2.0), isA<double>());
    });

    test('non-finite doubles are tagged', () {
      expect(neo4jEncode(double.nan), {r'$type': 'float', 'value': 'NaN'});
      expect(
        neo4jEncode(double.infinity),
        {r'$type': 'float', 'value': 'Infinity'},
      );
      expect(
        neo4jEncode(double.negativeInfinity),
        {r'$type': 'float', 'value': '-Infinity'},
      );
    });

    test('a UTC DateTime is a zoned date-time ending in Z', () {
      expect(
        neo4jEncode(DateTime.utc(2024, 1, 31, 12, 34, 56, 789)),
        {r'$type': 'dateTime', 'value': '2024-01-31T12:34:56.789Z'},
      );
    });

    test('a local DateTime carries its own offset', () {
      final local = DateTime(2024, 1, 31, 12, 34, 56);
      final encoded = neo4jEncode(local) as Map;
      expect(encoded[r'$type'], 'dateTime');
      final text = encoded['value'] as String;
      expect(text, matches(RegExp(r'^2024-01-31T12:34:56\.000[+-]\d{2}:\d{2}$')));
      // Whatever the machine's zone, the instant survives.
      expect(DateTime.parse(text).isAtSameMomentAs(local), isTrue);
    });

    test('a Duration is an exact Cypher duration', () {
      expect(
        neo4jEncode(const Duration(days: 1, seconds: 2, microseconds: 3)),
        {
          r'$type': 'duration',
          'months': 0,
          'days': 0,
          'seconds': 86402,
          'nanoseconds': 3000,
        },
      );
    });

    test('value types', () {
      expect(
        neo4jEncode(const Neo4jDate(2024, 1, 31)),
        {r'$type': 'date', 'value': '2024-01-31'},
      );
      expect(
        neo4jEncode(const Neo4jTime(12, 34, 56, 789000000)),
        {r'$type': 'localTime', 'value': '12:34:56.789'},
      );
      expect(
        neo4jEncode(const Neo4jTime(1, 2, 3, 0, Duration(hours: -3))),
        {r'$type': 'time', 'value': '01:02:03', 'offsetSeconds': -10800},
      );
      expect(
        neo4jEncode(const Neo4jLocalDateTime(2024, 1, 31, 12, 34, 56, 1000)),
        {r'$type': 'localDateTime', 'value': '2024-01-31T12:34:56.000001'},
      );
      expect(
        neo4jEncode(const Neo4jDuration(months: 14, days: 3)),
        {
          r'$type': 'duration',
          'months': 14,
          'days': 3,
          'seconds': 0,
          'nanoseconds': 0,
        },
      );
      expect(
        neo4jEncode(const Neo4jPoint.cartesian(1.5, -2.5)),
        {r'$type': 'point', 'srid': 7203, 'x': 1.5, 'y': -2.5},
      );
      expect(
        neo4jEncode(
          const Neo4jPoint.geographic(longitude: 1, latitude: 2, height: 3),
        ),
        {r'$type': 'point', 'srid': 4979, 'x': 1.0, 'y': 2.0, 'z': 3.0},
      );
    });

    test('a Uint8List is a byte array, a List<int> is a list', () {
      expect(
        neo4jEncode(Uint8List.fromList([0, 1, 2, 255])),
        {r'$type': 'bytes', 'base64': 'AAEC/w=='},
      );
      expect(neo4jEncode([0, 1, 2, 255]), [0, 1, 2, 255]);
    });

    test('rejects what cannot be a parameter', () {
      expect(() => neo4jEncode(const Neo4jNode(id: 1)), throwsArgumentError);
      expect(
        () => neo4jEncode(const Neo4jRelationship(id: 1, type: 'T')),
        throwsArgumentError,
      );
      expect(
        () => neo4jEncode(const Neo4jPath(nodes: [Neo4jNode(id: 1)])),
        throwsArgumentError,
      );
      expect(() => neo4jEncode({1: 'a'}), throwsArgumentError);
      expect(() => neo4jEncode({r'$type': 'date'}), throwsArgumentError);
      expect(() => neo4jEncode(Object()), throwsArgumentError);
      expect(
        () => neo4jEncode({
          'deep': [Object()],
        }),
        throwsArgumentError,
      );
    });

    test('neo4jEncodeParams accepts null and empty', () {
      expect(neo4jEncodeParams(null), isEmpty);
      expect(neo4jEncodeParams({}), isEmpty);
      expect(neo4jEncodeParams({'a': const Neo4jDate(2024, 1, 31)}), {
        'a': {r'$type': 'date', 'value': '2024-01-31'},
      });
    });
  });

  group('neo4jDecode', () {
    test('plain data passes through', () {
      final value = {
        'i': 1,
        'l': [
          1.5,
          null,
          {'k': true},
        ],
      };
      expect(neo4jDecode(value), value);
    });

    test('node', () {
      final node = neo4jDecode({
        r'$type': 'node',
        'id': 7,
        'labels': ['User', 'Admin'],
        'properties': {
          'name': 'Ana',
          'born': {r'$type': 'date', 'value': '1990-05-17'},
        },
      }) as Neo4jNode;
      expect(node.id, 7);
      expect(node.labels, ['User', 'Admin']);
      expect(node.hasLabel('Admin'), isTrue);
      expect(node['name'], 'Ana');
      expect(node['born'], const Neo4jDate(1990, 5, 17));
    });

    test('relationship', () {
      final rel = neo4jDecode({
        r'$type': 'relationship',
        'id': 3,
        'startNodeId': 1,
        'endNodeId': 2,
        'type': 'KNOWS',
        'properties': {'since': 2020},
      }) as Neo4jRelationship;
      expect(rel.id, 3);
      expect(rel.startNodeId, 1);
      expect(rel.endNodeId, 2);
      expect(rel.type, 'KNOWS');
      expect(rel['since'], 2020);
    });

    test('path', () {
      final path = neo4jDecode({
        r'$type': 'path',
        'nodes': [
          {r'$type': 'node', 'id': 1, 'labels': [], 'properties': {}},
          {r'$type': 'node', 'id': 2, 'labels': [], 'properties': {}},
        ],
        'relationships': [
          {
            r'$type': 'relationship',
            'id': 9,
            'startNodeId': 2,
            'endNodeId': 1,
            'type': 'KNOWS',
            'properties': {},
          },
        ],
      }) as Neo4jPath;
      expect(path.length, 1);
      expect(path.start.id, 1);
      expect(path.end.id, 2);
      expect(path.relationships.single.startNodeId, 2);
    });

    test('temporal values', () {
      expect(
        neo4jDecode({r'$type': 'date', 'value': '2024-01-31'}),
        const Neo4jDate(2024, 1, 31),
      );
      expect(
        neo4jDecode({r'$type': 'localTime', 'value': '12:34:56.789'}),
        const Neo4jTime(12, 34, 56, 789000000),
      );
      expect(
        neo4jDecode({
          r'$type': 'time',
          'value': '12:34:56',
          'offsetSeconds': 3600,
        }),
        const Neo4jTime(12, 34, 56, 0, Duration(hours: 1)),
      );
      expect(
        neo4jDecode({
          r'$type': 'localDateTime',
          'value': '2024-01-31T12:34:56.000001',
        }),
        const Neo4jLocalDateTime(2024, 1, 31, 12, 34, 56, 1000),
      );
      expect(
        neo4jDecode({
          r'$type': 'duration',
          'months': 14,
          'days': 3,
          'seconds': 61,
          'nanoseconds': 5,
        }),
        const Neo4jDuration(months: 14, days: 3, seconds: 61, nanoseconds: 5),
      );
    });

    test('a zoned date-time is a UTC instant', () {
      final decoded = neo4jDecode({
        r'$type': 'dateTime',
        'value': '2024-01-31T12:34:56.789+01:00',
        'zoneId': 'Europe/Paris',
      }) as DateTime;
      expect(decoded.isUtc, isTrue);
      expect(decoded, DateTime.utc(2024, 1, 31, 11, 34, 56, 789));
    });

    test('nanosecond date-times truncate to microseconds', () {
      final decoded = neo4jDecode({
        r'$type': 'dateTime',
        'value': '2024-01-31T12:34:56.123456789Z',
      }) as DateTime;
      expect(decoded, DateTime.utc(2024, 1, 31, 12, 34, 56, 123, 456));
    });

    test('points, bytes and non-finite floats', () {
      expect(
        neo4jDecode({r'$type': 'point', 'srid': 7203, 'x': 1, 'y': -2.5}),
        const Neo4jPoint(7203, 1.0, -2.5),
      );
      expect(
        neo4jDecode({
          r'$type': 'point',
          'srid': 4979,
          'x': 1.5,
          'y': -2.5,
          'z': 9.0,
        }),
        const Neo4jPoint(4979, 1.5, -2.5, 9.0),
      );
      expect(
        neo4jDecode({r'$type': 'bytes', 'base64': 'AAEC/w=='}),
        Uint8List.fromList([0, 1, 2, 255]),
      );
      expect(
        (neo4jDecode({r'$type': 'float', 'value': 'NaN'}) as double).isNaN,
        isTrue,
      );
      expect(
        neo4jDecode({r'$type': 'float', 'value': '-Infinity'}),
        double.negativeInfinity,
      );
    });

    test('an unknown tag is left as a plain map', () {
      final value = {r'$type': 'something-new', 'x': 1};
      expect(neo4jDecode(value), value);
    });
  });

  group('round trip', () {
    test('every parameter type decodes back to itself', () {
      final values = <dynamic>[
        const Neo4jDate(2024, 1, 31),
        const Neo4jTime(12, 34, 56, 789000000),
        const Neo4jTime(12, 34, 56, 0, Duration(hours: -3)),
        const Neo4jLocalDateTime(2024, 1, 31, 12, 34, 56, 123456789),
        const Neo4jDuration(months: 1, days: 2, seconds: 3, nanoseconds: 4),
        const Neo4jPoint.cartesian(1, 2, 3),
        DateTime.utc(2024, 1, 31, 12, 34, 56, 789, 123),
        Uint8List.fromList([1, 2, 3]),
        double.infinity,
        {
          'nested': [const Neo4jDate(2024, 2, 29)],
        },
      ];
      for (final value in values) {
        expect(neo4jDecode(neo4jEncode(value)), value, reason: '$value');
      }
    });
  });

  group('value types', () {
    test('toString matches the Cypher literal', () {
      expect(const Neo4jDate(2024, 1, 5).toString(), '2024-01-05');
      expect(const Neo4jTime(1, 2).toString(), '01:02:00');
      expect(const Neo4jTime(1, 2, 3, 500000000).toString(), '01:02:03.500');
      expect(
        const Neo4jTime(1, 2, 3, 0, Duration(hours: 5, minutes: 30)).toString(),
        '01:02:03+05:30',
      );
      expect(
        const Neo4jTime(1, 2, 3, 0, Duration(hours: -3)).toString(),
        '01:02:03-03:00',
      );
      expect(
        const Neo4jLocalDateTime(2024, 1, 5, 6, 7, 8, 9).toString(),
        '2024-01-05T06:07:08.000000009',
      );
    });

    test('parsing rejects malformed text', () {
      expect(() => Neo4jDate.parse('31/01/2024'), throwsFormatException);
      expect(() => Neo4jTime.parse('noon'), throwsFormatException);
      expect(
        () => Neo4jLocalDateTime.parse('2024-01-31 12:00:00'),
        throwsFormatException,
      );
    });

    test('conversions to Dart types', () {
      expect(const Neo4jDate(2024, 1, 31).toDateTime(), DateTime.utc(2024, 1, 31));
      expect(
        Neo4jDate.fromDateTime(DateTime(2024, 1, 31, 23, 59)),
        const Neo4jDate(2024, 1, 31),
      );
      expect(
        const Neo4jLocalDateTime(2024, 1, 31, 12, 34, 56, 789123456)
            .toDateTime(),
        DateTime.utc(2024, 1, 31, 12, 34, 56, 789, 123),
      );
      expect(
        Neo4jLocalDateTime.fromDateTime(DateTime(2024, 1, 31, 12, 34, 56, 789)),
        const Neo4jLocalDateTime(2024, 1, 31, 12, 34, 56, 789000000),
      );
      expect(
        const Neo4jDuration(days: 1, seconds: 2, nanoseconds: 3000).toDuration(),
        const Duration(days: 1, seconds: 2, microseconds: 3),
      );
      expect(
        () => const Neo4jDuration(months: 1).toDuration(),
        throwsStateError,
      );
      expect(
        Neo4jDuration.fromDuration(const Duration(milliseconds: -1500)),
        const Neo4jDuration(seconds: -2, nanoseconds: 500000000),
      );
    });

    test('node equality ignores label order', () {
      expect(
        const Neo4jNode(id: 1, labels: ['A', 'B'], properties: {'x': [1, 2]}),
        const Neo4jNode(id: 1, labels: ['B', 'A'], properties: {'x': [1, 2]}),
      );
      expect(
        const Neo4jNode(id: 1, properties: {'x': 1}),
        isNot(const Neo4jNode(id: 1, properties: {'x': 2})),
      );
    });
  });
}
