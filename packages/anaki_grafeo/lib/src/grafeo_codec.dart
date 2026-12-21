import 'dart:convert';
import 'dart:typed_data';

import 'grafeo_types.dart';

const String _type = r'$type';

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
/// Scalars, lists and string-keyed maps pass through. [DateTime] becomes a
/// zoned `DATETIME` (the instant is kept, with the offset the value has),
/// [Duration] and the `Grafeo*` value types become their Cypher
/// counterparts, and a [Uint8List] becomes a byte array.
///
/// Throws [ArgumentError] for anything that is not a valid parameter: a
/// node, relationship or path, a map with a non-string or `$type` key, or an
/// arbitrary object.
dynamic grafeoEncode(dynamic value) {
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
  if (value is Duration) return grafeoEncode(GrafeoDuration.fromDuration(value));
  if (value is GrafeoDate) return {_type: 'date', 'value': value.toString()};
  if (value is GrafeoTime) {
    final offset = value.offset;
    if (offset == null) return {_type: 'localTime', 'value': value.clock};
    return {
      _type: 'time',
      'value': value.clock,
      'offsetSeconds': offset.inSeconds,
    };
  }
  if (value is GrafeoLocalDateTime) {
    return {_type: 'localDateTime', 'value': value.toString()};
  }
  if (value is GrafeoDuration) {
    return {
      _type: 'duration',
      'months': value.months,
      'days': value.days,
      'seconds': value.seconds,
      'nanoseconds': value.nanoseconds,
    };
  }
  if (value is GrafeoPoint) {
    return {
      _type: 'point',
      'srid': value.srid,
      'x': value.x,
      'y': value.y,
      if (value.z != null) 'z': value.z,
    };
  }
  // Before Iterable: a Uint8List is also a List<int>.
  if (value is Uint8List) {
    return {_type: 'bytes', 'base64': base64Encode(value)};
  }
  if (value is GrafeoNode || value is GrafeoRelationship || value is GrafeoPath) {
    throw ArgumentError(
      'A ${value.runtimeType} cannot be a Cypher parameter. '
      'Pass its id or its properties instead.',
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
      out[key] = grafeoEncode(entry.value);
    }
    return out;
  }
  if (value is Iterable) return value.map(grafeoEncode).toList();
  throw ArgumentError(
    'Cannot encode ${value.runtimeType} as a Cypher parameter. '
    'Convert it to a Map first (e.g. via RowAdapter.toJson).',
  );
}

/// Encodes a parameter map (the top level of a Cypher parameter set).
Map<String, dynamic> grafeoEncodeParams(Map<String, dynamic>? params) {
  if (params == null || params.isEmpty) return const {};
  return (grafeoEncode(params) as Map).cast<String, dynamic>();
}

double _double(dynamic value) {
  final decoded = grafeoDecode(value);
  return (decoded as num).toDouble();
}

/// The properties of a node or a relationship. The map itself is never a
/// typed value, whatever its keys: only what it holds is decoded.
Map<String, dynamic> _properties(dynamic value) => {
      for (final entry in (value as Map? ?? const {}).entries)
        entry.key as String: grafeoDecode(entry.value),
    };

GrafeoNode _node(Map<dynamic, dynamic> value) => GrafeoNode(
      id: value['id'] as int,
      labels: (value['labels'] as List? ?? const []).cast<String>().toList(),
      properties: _properties(value['properties']),
    );

GrafeoRelationship _relationship(Map<dynamic, dynamic> value) =>
    GrafeoRelationship(
      id: value['id'] as int,
      startNodeId: value['startNodeId'] as int,
      endNodeId: value['endNodeId'] as int,
      type: value['type'] as String,
      properties: _properties(value['properties']),
    );

/// Deep-converts the JSON coming from the native side to Dart values.
///
/// Tagged objects (`{"$type": "node", ...}`) become [GrafeoNode],
/// [GrafeoRelationship], [GrafeoPath], [GrafeoDate], [GrafeoTime],
/// [GrafeoLocalDateTime], [GrafeoDuration], [GrafeoPoint], [Uint8List] or a UTC
/// [DateTime]; everything else recurses as plain data.
///
/// A zoned `DATETIME` keeps its instant and loses its offset: read the raw
/// rows (`typedCodec: false`) when it matters.
dynamic grafeoDecode(dynamic value) {
  if (value is List) return value.map(grafeoDecode).toList();
  if (value is! Map) return value;

  final tag = value[_type];
  if (tag is String) {
    switch (tag) {
      case 'node':
        return _node(value);
      case 'relationship':
        return _relationship(value);
      case 'path':
        return GrafeoPath(
          nodes: [for (final n in value['nodes'] as List) _node(n as Map)],
          relationships: [
            for (final r in value['relationships'] as List)
              _relationship(r as Map),
          ],
        );
      case 'date':
        return GrafeoDate.parse(value['value'] as String);
      case 'localTime':
        return GrafeoTime.parse(value['value'] as String);
      case 'time':
        return GrafeoTime.parse(
          value['value'] as String,
          offset: Duration(seconds: value['offsetSeconds'] as int),
        );
      case 'localDateTime':
        return GrafeoLocalDateTime.parse(value['value'] as String);
      case 'dateTime':
        return DateTime.parse(value['value'] as String).toUtc();
      case 'duration':
        return GrafeoDuration(
          months: value['months'] as int,
          days: value['days'] as int,
          seconds: value['seconds'] as int,
          nanoseconds: value['nanoseconds'] as int,
        );
      case 'point':
        return GrafeoPoint(
          value['srid'] as int,
          _double(value['x']),
          _double(value['y']),
          value['z'] == null ? null : _double(value['z']),
        );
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
  return value.map((k, v) => MapEntry(k as String, grafeoDecode(v)));
}
