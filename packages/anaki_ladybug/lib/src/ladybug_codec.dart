import 'dart:convert';
import 'dart:typed_data';

import 'ladybug_types.dart';

const String _type = r'$type';

const int _microsPerSecond = 1000000;

String _two(int n) => n.toString().padLeft(2, '0');

/// RFC 3339 with the offset of [value] itself: `Z` for a UTC [DateTime], the
/// local offset otherwise. Either way the instant is exact.
String _rfc3339(DateTime value) {
  final iso = value.toIso8601String();
  if (value.isUtc) return iso;
  final offset = value.timeZoneOffset;
  final minutes = offset.inMinutes.abs();
  final sign = offset.isNegative ? '-' : '+';
  return '$iso$sign${_two(minutes ~/ 60)}:${_two(minutes % 60)}';
}

/// Deep-converts Dart values to the JSON the native side expects for Cypher
/// parameters.
///
/// Scalars and lists pass through, and a string-keyed map becomes a
/// `STRUCT`. [DateTime] becomes a `TIMESTAMP` (the instant is kept, in UTC),
/// [Duration] an `INTERVAL`, [LadybugDate] a `DATE`, [BigInt] an `INT128`,
/// [LadybugInternalId] an internal id and a [Uint8List] a `BLOB`.
///
/// Throws [ArgumentError] for anything that is not a valid parameter: a
/// node, relationship or path, a map with a non-string or `$type` key, or an
/// arbitrary object.
dynamic ladybugEncode(dynamic value) {
  if (value == null || value is bool || value is String || value is int) {
    return value;
  }
  if (value is double) {
    if (value.isFinite) return value;
    // JSON has no NaN/Infinity.
    final text = value.isNaN
        ? 'NaN'
        : value.isNegative
            ? '-Infinity'
            : 'Infinity';
    return {_type: 'float', 'value': text};
  }
  if (value is DateTime) return {_type: 'dateTime', 'value': _rfc3339(value)};
  if (value is Duration) {
    // Floor division, so the sub-second part is never negative.
    final micros = value.inMicroseconds;
    final fraction = micros % _microsPerSecond;
    return {
      _type: 'duration',
      'months': 0,
      'days': 0,
      'seconds': (micros - fraction) ~/ _microsPerSecond,
      'nanoseconds': fraction * 1000,
    };
  }
  if (value is LadybugDate) return {_type: 'date', 'value': value.toString()};
  if (value is BigInt) return {_type: 'bigInt', 'value': value.toString()};
  if (value is LadybugInternalId) {
    return {_type: 'internalId', 'value': value.toString()};
  }
  // Before Iterable: a Uint8List is also a List<int>.
  if (value is Uint8List) {
    return {_type: 'bytes', 'base64': base64Encode(value)};
  }
  if (value is LadybugNode ||
      value is LadybugRelationship ||
      value is LadybugPath) {
    throw ArgumentError(
      'A ${value.runtimeType} cannot be a Cypher parameter. '
      'Pass its primary key or its properties instead.',
    );
  }
  if (value is Map) {
    final out = <String, dynamic>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw ArgumentError('Cypher map keys must be strings, got: $key');
      }
      if (key == _type) {
        throw ArgumentError(
          'A map with a "\$type" key cannot be a Cypher parameter: '
          'the key is reserved for typed values.',
        );
      }
      out[key] = ladybugEncode(entry.value);
    }
    return out;
  }
  if (value is Iterable) return value.map(ladybugEncode).toList();
  throw ArgumentError(
    'Cannot encode ${value.runtimeType} as a Cypher parameter. '
    'Convert it to a Map first (e.g. via RowAdapter.toJson).',
  );
}

/// Encodes a parameter map (the top level of a Cypher parameter set).
Map<String, dynamic> ladybugEncodeParams(Map<String, dynamic>? params) {
  if (params == null || params.isEmpty) return const {};
  return (ladybugEncode(params) as Map).cast<String, dynamic>();
}

Map<String, dynamic> _properties(dynamic value) =>
    (ladybugDecode(value ?? const <String, dynamic>{}) as Map)
        .cast<String, dynamic>();

LadybugNode _node(Map<dynamic, dynamic> value) => LadybugNode(
      id: value['id'] as String,
      labels: (value['labels'] as List? ?? const []).cast<String>().toList(),
      properties: _properties(value['properties']),
    );

LadybugRelationship _relationship(Map<dynamic, dynamic> value) =>
    LadybugRelationship(
      id: value['id'] as String,
      startNodeId: value['startNodeId'] as String,
      endNodeId: value['endNodeId'] as String,
      type: value['type'] as String,
      properties: _properties(value['properties']),
    );

/// Deep-converts the JSON coming from the native side to Dart values.
///
/// Tagged objects (`{"$type": "node", ...}`) become [LadybugNode],
/// [LadybugRelationship], [LadybugPath], [LadybugDate], [LadybugInternalId],
/// [Duration], [BigInt], [Uint8List] or a UTC [DateTime]; everything else
/// recurses as plain data.
///
/// An `INTERVAL` comes back as a fixed span: the engine's binding counts a
/// month as 30 days, so `interval('1 month')` is a [Duration] of 30 days.
dynamic ladybugDecode(dynamic value) {
  if (value is List) return value.map(ladybugDecode).toList();
  if (value is! Map) return value;

  final tag = value[_type];
  if (tag is String) {
    switch (tag) {
      case 'node':
        return _node(value);
      case 'relationship':
        return _relationship(value);
      case 'path':
        return LadybugPath(
          nodes: [
            for (final n in value['nodes'] as List? ?? const [])
              _node(n as Map),
          ],
          relationships: [
            for (final r in value['relationships'] as List? ?? const [])
              _relationship(r as Map),
          ],
        );
      case 'date':
        return LadybugDate.parse(value['value'] as String);
      case 'dateTime':
        return DateTime.parse(value['value'] as String).toUtc();
      case 'duration':
        final months = value['months'] as int? ?? 0;
        final days = value['days'] as int? ?? 0;
        final seconds = value['seconds'] as int? ?? 0;
        final nanoseconds = value['nanoseconds'] as int? ?? 0;
        return Duration(
          days: months * 30 + days,
          seconds: seconds,
          microseconds: nanoseconds ~/ 1000,
        );
      case 'internalId':
        return LadybugInternalId.parse(value['value'] as String);
      case 'bigInt':
        return BigInt.parse(value['value'] as String);
      case 'bytes':
        return base64Decode(value['base64'] as String);
      case 'float':
        return switch (value['value']) {
          'NaN' => double.nan,
          'Infinity' => double.infinity,
          '-Infinity' => double.negativeInfinity,
          final other => throw FormatException('Invalid float: $other'),
        };
    }
  }
  return value.map((k, v) => MapEntry(k as String, ladybugDecode(v)));
}
