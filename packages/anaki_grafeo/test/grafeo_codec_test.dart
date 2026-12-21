import 'dart:typed_data';

import 'package:anaki_grafeo/anaki_grafeo.dart';
import 'package:test/test.dart';

void main() {
  group('grafeoEncode', () {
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
      expect(grafeoEncode(value), value);
    });

    test('a whole double stays a double', () {
      expect(grafeoEncode(2.0), isA<double>());
    });

    test('non-finite doubles are tagged', () {
      expect(grafeoEncode(double.nan), {r'$type': 'float', 'value': 'NaN'});
      expect(
        grafeoEncode(double.infinity),
        {r'$type': 'float', 'value': 'Infinity'},
      );
      expect(
        grafeoEncode(double.negativeInfinity),
        {r'$type': 'float', 'value': '-Infinity'},
      );
    });

    test('a UTC DateTime is a zoned date-time ending in Z', () {
      expect(
        grafeoEncode(DateTime.utc(2024, 1, 31, 12, 34, 56, 789)),
        {r'$type': 'dateTime', 'value': '2024-01-31T12:34:56.789Z'},
      );
    });

    test('a local DateTime carries its own offset', () {
      final local = DateTime(2024, 1, 31, 12, 34, 56);
      final encoded = grafeoEncode(local) as Map;
      expect(encoded[r'$type'], 'dateTime');
      final text = encoded['value'] as String;
      expect(text, matches(RegExp(r'^2024-01-31T12:34:56\.000[+-]\d{2}:\d{2}$')));
      // Whatever the machine's zone, the instant survives.
      expect(DateTime.parse(text).isAtSameMomentAs(local), isTrue);
    });

    test('a Duration is an exact Cypher duration', () {
      expect(
        grafeoEncode(const Duration(days: 1, seconds: 2, microseconds: 3)),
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
        grafeoEncode(const GrafeoDate(2024, 1, 31)),
        {r'$type': 'date', 'value': '2024-01-31'},
      );
      expect(
        grafeoEncode(const GrafeoTime(12, 34, 56, 789000000)),
        {r'$type': 'localTime', 'value': '12:34:56.789'},
      );
      expect(
        grafeoEncode(const GrafeoTime(1, 2, 3, 0, Duration(hours: -3))),
        {r'$type': 'time', 'value': '01:02:03', 'offsetSeconds': -10800},
      );
      expect(
        grafeoEncode(const GrafeoLocalDateTime(2024, 1, 31, 12, 34, 56, 1000)),
        {r'$type': 'localDateTime', 'value': '2024-01-31T12:34:56.000001'},
      );
      expect(
        grafeoEncode(const GrafeoDuration(months: 14, days: 3)),
        {
          r'$type': 'duration',
          'months': 14,
          'days': 3,
          'seconds': 0,
          'nanoseconds': 0,
        },
      );
      expect(
        grafeoEncode(const GrafeoPoint.cartesian(1.5, -2.5)),
        {r'$type': 'point', 'srid': 7203, 'x': 1.5, 'y': -2.5},
      );
      expect(
        grafeoEncode(
          const GrafeoPoint.geographic(longitude: 1, latitude: 2, height: 3),
        ),
        {r'$type': 'point', 'srid': 4979, 'x': 1.0, 'y': 2.0, 'z': 3.0},
      );
    });

    test('a Uint8List is a byte array, a List<int> is a list', () {
      expect(
        grafeoEncode(Uint8List.fromList([0, 1, 2, 255])),
        {r'$type': 'bytes', 'base64': 'AAEC/w=='},
      );
      expect(grafeoEncode([0, 1, 2, 255]), [0, 1, 2, 255]);
    });

    test('rejects what cannot be a parameter', () {
      expect(() => grafeoEncode(const GrafeoNode(id: 1)), throwsArgumentError);
      expect(
        () => grafeoEncode(
          const GrafeoRelationship(
            id: 1,
            type: 'T',
            startNodeId: 1,
            endNodeId: 2,
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => grafeoEncode(const GrafeoPath(nodes: [GrafeoNode(id: 1)])),
        throwsArgumentError,
      );
      expect(() => grafeoEncode({1: 'a'}), throwsArgumentError);
      expect(() => grafeoEncode({r'$type': 'date'}), throwsArgumentError);
      expect(() => grafeoEncode(Object()), throwsArgumentError);
      expect(
        () => grafeoEncode({
          'deep': [Object()],
        }),
        throwsArgumentError,
      );
    });

    test('grafeoEncodeParams accepts null and empty', () {
      expect(grafeoEncodeParams(null), isEmpty);
      expect(grafeoEncodeParams({}), isEmpty);
      expect(grafeoEncodeParams({'a': const GrafeoDate(2024, 1, 31)}), {
        'a': {r'$type': 'date', 'value': '2024-01-31'},
      });
    });
  });

  group('grafeoDecode', () {
    test('plain data passes through', () {
      final value = {
        'i': 1,
        'l': [
          1.5,
          null,
          {'k': true},
        ],
      };
      expect(grafeoDecode(value), value);
    });

    test('node', () {
      final node = grafeoDecode({
        r'$type': 'node',
        'id': 7,
        'labels': ['User', 'Admin'],
        'properties': {
          'name': 'Ana',
          'born': {r'$type': 'date', 'value': '1990-05-17'},
        },
      }) as GrafeoNode;
      expect(node.id, 7);
      expect(node.labels, ['User', 'Admin']);
      expect(node.hasLabel('Admin'), isTrue);
      expect(node['name'], 'Ana');
      expect(node['born'], const GrafeoDate(1990, 5, 17));
    });

    test(r'a property named $type is still a property', () {
      final node = grafeoDecode({
        r'$type': 'node',
        'id': 1,
        'labels': ['Odd'],
        'properties': {
          r'$type': 'date',
          'value': 'not a date',
          'on': {r'$type': 'date', 'value': '2024-01-31'},
        },
      }) as GrafeoNode;
      expect(node.properties, {
        r'$type': 'date',
        'value': 'not a date',
        'on': const GrafeoDate(2024, 1, 31),
      });
    });

    test('relationship', () {
      final rel = grafeoDecode({
        r'$type': 'relationship',
        'id': 3,
        'startNodeId': 1,
        'endNodeId': 2,
        'type': 'KNOWS',
        'properties': {'since': 2020},
      }) as GrafeoRelationship;
      expect(rel.id, 3);
      expect(rel.startNodeId, 1);
      expect(rel.endNodeId, 2);
      expect(rel.type, 'KNOWS');
      expect(rel['since'], 2020);
    });

    test('path', () {
      final path = grafeoDecode({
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
      }) as GrafeoPath;
      expect(path.length, 1);
      expect(path.start.id, 1);
      expect(path.end.id, 2);
      expect(path.relationships.single.startNodeId, 2);
    });

    test('temporal values', () {
      expect(
        grafeoDecode({r'$type': 'date', 'value': '2024-01-31'}),
        const GrafeoDate(2024, 1, 31),
      );
      expect(
        grafeoDecode({r'$type': 'localTime', 'value': '12:34:56.789'}),
        const GrafeoTime(12, 34, 56, 789000000),
      );
      expect(
        grafeoDecode({
          r'$type': 'time',
          'value': '12:34:56',
          'offsetSeconds': 3600,
        }),
        const GrafeoTime(12, 34, 56, 0, Duration(hours: 1)),
      );
      expect(
        grafeoDecode({
          r'$type': 'localDateTime',
          'value': '2024-01-31T12:34:56.000001',
        }),
        const GrafeoLocalDateTime(2024, 1, 31, 12, 34, 56, 1000),
      );
      expect(
        grafeoDecode({
          r'$type': 'duration',
          'months': 14,
          'days': 3,
          'seconds': 61,
          'nanoseconds': 5,
        }),
        const GrafeoDuration(months: 14, days: 3, seconds: 61, nanoseconds: 5),
      );
    });

    test('a zoned date-time is a UTC instant', () {
      final decoded = grafeoDecode({
        r'$type': 'dateTime',
        'value': '2024-01-31T12:34:56.789+01:00',
      }) as DateTime;
      expect(decoded.isUtc, isTrue);
      expect(decoded, DateTime.utc(2024, 1, 31, 11, 34, 56, 789));
    });

    test('nanosecond date-times truncate to microseconds', () {
      final decoded = grafeoDecode({
        r'$type': 'dateTime',
        'value': '2024-01-31T12:34:56.123456789Z',
      }) as DateTime;
      expect(decoded, DateTime.utc(2024, 1, 31, 12, 34, 56, 123, 456));
    });

    test('points, bytes and non-finite floats', () {
      expect(
        grafeoDecode({r'$type': 'point', 'srid': 7203, 'x': 1, 'y': -2.5}),
        const GrafeoPoint(7203, 1.0, -2.5),
      );
      expect(
        grafeoDecode({
          r'$type': 'point',
          'srid': 4979,
          'x': 1.5,
          'y': -2.5,
          'z': 9.0,
        }),
        const GrafeoPoint(4979, 1.5, -2.5, 9.0),
      );
      expect(
        grafeoDecode({r'$type': 'bytes', 'base64': 'AAEC/w=='}),
        Uint8List.fromList([0, 1, 2, 255]),
      );
      expect(
        (grafeoDecode({r'$type': 'float', 'value': 'NaN'}) as double).isNaN,
        isTrue,
      );
      expect(
        grafeoDecode({r'$type': 'float', 'value': '-Infinity'}),
        double.negativeInfinity,
      );
    });

    test('an unknown tag is left as a plain map', () {
      final value = {r'$type': 'something-new', 'x': 1};
      expect(grafeoDecode(value), value);
    });
  });

  group('round trip', () {
    test('every parameter type decodes back to itself', () {
      final values = <dynamic>[
        const GrafeoDate(2024, 1, 31),
        const GrafeoTime(12, 34, 56, 789000000),
        const GrafeoTime(12, 34, 56, 0, Duration(hours: -3)),
        const GrafeoLocalDateTime(2024, 1, 31, 12, 34, 56, 123456789),
        const GrafeoDuration(months: 1, days: 2, seconds: 3, nanoseconds: 4),
        const GrafeoPoint.cartesian(1, 2, 3),
        DateTime.utc(2024, 1, 31, 12, 34, 56, 789, 123),
        Uint8List.fromList([1, 2, 3]),
        double.infinity,
        {
          'nested': [const GrafeoDate(2024, 2, 29)],
        },
      ];
      for (final value in values) {
        expect(grafeoDecode(grafeoEncode(value)), value, reason: '$value');
      }
    });
  });

  group('value types', () {
    test('toString matches the Cypher literal', () {
      expect(const GrafeoDate(2024, 1, 5).toString(), '2024-01-05');
      expect(const GrafeoTime(1, 2).toString(), '01:02:00');
      expect(const GrafeoTime(1, 2, 3, 500000000).toString(), '01:02:03.500');
      expect(
        const GrafeoTime(1, 2, 3, 0, Duration(hours: 5, minutes: 30)).toString(),
        '01:02:03+05:30',
      );
      expect(
        const GrafeoTime(1, 2, 3, 0, Duration(hours: -3)).toString(),
        '01:02:03-03:00',
      );
      expect(
        const GrafeoLocalDateTime(2024, 1, 5, 6, 7, 8, 9).toString(),
        '2024-01-05T06:07:08.000000009',
      );
    });

    test('parsing rejects malformed text', () {
      expect(() => GrafeoDate.parse('31/01/2024'), throwsFormatException);
      expect(() => GrafeoTime.parse('noon'), throwsFormatException);
      expect(
        () => GrafeoLocalDateTime.parse('2024-01-31 12:00:00'),
        throwsFormatException,
      );
    });

    test('conversions to Dart types', () {
      expect(const GrafeoDate(2024, 1, 31).toDateTime(), DateTime.utc(2024, 1, 31));
      expect(
        GrafeoDate.fromDateTime(DateTime(2024, 1, 31, 23, 59)),
        const GrafeoDate(2024, 1, 31),
      );
      expect(
        const GrafeoLocalDateTime(2024, 1, 31, 12, 34, 56, 789123456)
            .toDateTime(),
        DateTime.utc(2024, 1, 31, 12, 34, 56, 789, 123),
      );
      expect(
        GrafeoLocalDateTime.fromDateTime(DateTime(2024, 1, 31, 12, 34, 56, 789)),
        const GrafeoLocalDateTime(2024, 1, 31, 12, 34, 56, 789000000),
      );
      expect(
        const GrafeoDuration(days: 1, seconds: 2, nanoseconds: 3000).toDuration(),
        const Duration(days: 1, seconds: 2, microseconds: 3),
      );
      expect(
        () => const GrafeoDuration(months: 1).toDuration(),
        throwsStateError,
      );
      expect(
        GrafeoDuration.fromDuration(const Duration(milliseconds: -1500)),
        const GrafeoDuration(seconds: -2, nanoseconds: 500000000),
      );
    });

    test('node equality ignores label order', () {
      expect(
        const GrafeoNode(id: 1, labels: ['A', 'B'], properties: {'x': [1, 2]}),
        const GrafeoNode(id: 1, labels: ['B', 'A'], properties: {'x': [1, 2]}),
      );
      expect(
        const GrafeoNode(id: 1, properties: {'x': 1}),
        isNot(const GrafeoNode(id: 1, properties: {'x': 2})),
      );
    });
  });
}
