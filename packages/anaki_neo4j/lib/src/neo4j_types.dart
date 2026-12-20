/// Value types of the Neo4j graph model that have no Dart equivalent.
///
/// Instants ([DateTime]), byte arrays (`Uint8List`), lists, maps and scalars
/// use the plain Dart types; everything else is one of the classes below.
library;

bool _mapEquals(Map<String, dynamic> a, Map<String, dynamic> b) {
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    if (!b.containsKey(entry.key) || !_deepEquals(entry.value, b[entry.key])) {
      return false;
    }
  }
  return true;
}

bool _listEquals(List<dynamic> a, List<dynamic> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!_deepEquals(a[i], b[i])) return false;
  }
  return true;
}

bool _deepEquals(dynamic a, dynamic b) {
  if (a is Map<String, dynamic> && b is Map<String, dynamic>) {
    return _mapEquals(a, b);
  }
  if (a is List && b is List) return _listEquals(a, b);
  return a == b;
}

String _two(int n) => n.toString().padLeft(2, '0');

/// Fraction of a second as Neo4j prints it: nothing, or 3, 6 or 9 digits.
String _fraction(int nanosecond) {
  if (nanosecond == 0) return '';
  final digits = nanosecond.toString().padLeft(9, '0');
  if (digits.endsWith('000000')) return '.${digits.substring(0, 3)}';
  if (digits.endsWith('000')) return '.${digits.substring(0, 6)}';
  return '.$digits';
}

int _parseNanos(String? fraction) {
  if (fraction == null || fraction.isEmpty) return 0;
  final digits = fraction.length > 9 ? fraction.substring(0, 9) : fraction;
  return int.parse(digits.padRight(9, '0'));
}

/// A node of the graph, as returned by `RETURN n`.
class Neo4jNode {
  /// The server's internal id. Stable inside a transaction, reused after the
  /// node is deleted: do not store it, match on a property of your own.
  final int id;

  /// The node labels (`:User:Admin`), in no particular order.
  final List<String> labels;

  /// The node properties, already decoded.
  final Map<String, dynamic> properties;

  const Neo4jNode({
    required this.id,
    this.labels = const [],
    this.properties = const {},
  });

  /// Shorthand for `properties[key]`.
  dynamic operator [](String key) => properties[key];

  /// Whether the node carries [label].
  bool hasLabel(String label) => labels.contains(label);

  @override
  bool operator ==(Object other) =>
      other is Neo4jNode &&
      other.id == id &&
      _listEquals([...other.labels]..sort(), [...labels]..sort()) &&
      _mapEquals(other.properties, properties);

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() {
    final head = labels.isEmpty ? '' : ':${labels.join(':')}';
    return '($id$head $properties)';
  }
}

/// A relationship of the graph, as returned by `RETURN r` or inside a path.
class Neo4jRelationship {
  /// The server's internal id. See [Neo4jNode.id] for its caveats.
  final int id;

  /// Id of the node the relationship starts at.
  final int? startNodeId;

  /// Id of the node the relationship points to.
  final int? endNodeId;

  /// The relationship type (`KNOWS`).
  final String type;

  /// The relationship properties, already decoded.
  final Map<String, dynamic> properties;

  const Neo4jRelationship({
    required this.id,
    required this.type,
    this.startNodeId,
    this.endNodeId,
    this.properties = const {},
  });

  /// Shorthand for `properties[key]`.
  dynamic operator [](String key) => properties[key];

  @override
  bool operator ==(Object other) =>
      other is Neo4jRelationship &&
      other.id == id &&
      other.startNodeId == startNodeId &&
      other.endNodeId == endNodeId &&
      other.type == type &&
      _mapEquals(other.properties, properties);

  @override
  int get hashCode => Object.hash(id, type);

  @override
  String toString() => '($startNodeId)-[$id:$type $properties]->($endNodeId)';
}

/// A path through the graph, as returned by `MATCH p = (a)-[*]->(b) RETURN p`.
class Neo4jPath {
  /// The nodes in the order they are walked; `nodes.length` is always
  /// `relationships.length + 1`.
  final List<Neo4jNode> nodes;

  /// The relationships in the order they are walked. `relationships[i]`
  /// connects `nodes[i]` and `nodes[i + 1]`, in either direction: its
  /// [Neo4jRelationship.startNodeId] says which.
  final List<Neo4jRelationship> relationships;

  const Neo4jPath({required this.nodes, this.relationships = const []});

  /// The first node of the path.
  Neo4jNode get start => nodes.first;

  /// The last node of the path.
  Neo4jNode get end => nodes.last;

  /// The number of relationships in the path.
  int get length => relationships.length;

  @override
  bool operator ==(Object other) =>
      other is Neo4jPath &&
      _listEquals(other.nodes, nodes) &&
      _listEquals(other.relationships, relationships);

  @override
  int get hashCode => Object.hash(nodes.length, relationships.length);

  @override
  String toString() => 'Neo4jPath(${nodes.map((n) => n.id).join(' - ')})';
}

/// A calendar date without time or zone (Cypher `DATE`).
class Neo4jDate {
  final int year;
  final int month;
  final int day;

  const Neo4jDate(this.year, this.month, this.day);

  /// The date part of [dateTime], in whatever zone it is expressed.
  Neo4jDate.fromDateTime(DateTime dateTime)
      : year = dateTime.year,
        month = dateTime.month,
        day = dateTime.day;

  /// Parses `YYYY-MM-DD`.
  factory Neo4jDate.parse(String text) {
    final match = RegExp(r'^([+-]?\d{4,})-(\d{2})-(\d{2})$').firstMatch(text);
    if (match == null) throw FormatException('Invalid date', text);
    return Neo4jDate(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
  }

  /// Midnight UTC of this date.
  DateTime toDateTime() => DateTime.utc(year, month, day);

  @override
  bool operator ==(Object other) =>
      other is Neo4jDate &&
      other.year == year &&
      other.month == month &&
      other.day == day;

  @override
  int get hashCode => Object.hash(year, month, day);

  @override
  String toString() =>
      '${year.toString().padLeft(4, '0')}-${_two(month)}-${_two(day)}';
}

/// A time of day, with an offset from UTC (Cypher `ZONED TIME`) or without
/// one (`LOCAL TIME`).
class Neo4jTime {
  final int hour;
  final int minute;
  final int second;
  final int nanosecond;

  /// Offset from UTC; `null` for a local time.
  final Duration? offset;

  const Neo4jTime(
    this.hour,
    this.minute, [
    this.second = 0,
    this.nanosecond = 0,
    this.offset,
  ]);

  /// Parses `HH:MM:SS[.fraction]`; [offset] is given apart.
  factory Neo4jTime.parse(String text, {Duration? offset}) {
    final match =
        RegExp(r'^(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d+))?)?$').firstMatch(text);
    if (match == null) throw FormatException('Invalid time', text);
    return Neo4jTime(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3] ?? '0'),
      _parseNanos(match[4]),
      offset,
    );
  }

  /// `HH:MM:SS[.fraction]`, without the offset.
  String get clock =>
      '${_two(hour)}:${_two(minute)}:${_two(second)}${_fraction(nanosecond)}';

  @override
  bool operator ==(Object other) =>
      other is Neo4jTime &&
      other.hour == hour &&
      other.minute == minute &&
      other.second == second &&
      other.nanosecond == nanosecond &&
      other.offset == offset;

  @override
  int get hashCode => Object.hash(hour, minute, second, nanosecond, offset);

  @override
  String toString() {
    final offset = this.offset;
    if (offset == null) return clock;
    final total = offset.inSeconds.abs();
    final sign = offset.isNegative ? '-' : '+';
    final seconds = total % 60 == 0 ? '' : ':${_two(total % 60)}';
    return '$clock$sign${_two(total ~/ 3600)}:${_two(total % 3600 ~/ 60)}$seconds';
  }
}

/// A date and time without zone (Cypher `LOCAL DATETIME`): a wall clock
/// reading, not an instant.
///
/// A Dart [DateTime] is always an instant and is sent as a zoned `DATETIME`;
/// wrap it in this class to send its fields as a wall clock instead.
class Neo4jLocalDateTime {
  final int year;
  final int month;
  final int day;
  final int hour;
  final int minute;
  final int second;
  final int nanosecond;

  const Neo4jLocalDateTime(
    this.year,
    this.month,
    this.day, [
    this.hour = 0,
    this.minute = 0,
    this.second = 0,
    this.nanosecond = 0,
  ]);

  /// The calendar fields of [dateTime] as they read, ignoring its zone.
  Neo4jLocalDateTime.fromDateTime(DateTime dateTime)
      : year = dateTime.year,
        month = dateTime.month,
        day = dateTime.day,
        hour = dateTime.hour,
        minute = dateTime.minute,
        second = dateTime.second,
        nanosecond =
            dateTime.millisecond * 1000000 + dateTime.microsecond * 1000;

  /// Parses `YYYY-MM-DDTHH:MM:SS[.fraction]`.
  factory Neo4jLocalDateTime.parse(String text) {
    final parts = text.split('T');
    if (parts.length != 2) throw FormatException('Invalid local date-time', text);
    final date = Neo4jDate.parse(parts[0]);
    final time = Neo4jTime.parse(parts[1]);
    return Neo4jLocalDateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
      time.second,
      time.nanosecond,
    );
  }

  /// The same wall clock as a UTC [DateTime], truncated to microseconds.
  DateTime toDateTime() => DateTime.utc(
        year,
        month,
        day,
        hour,
        minute,
        second,
        0,
        nanosecond ~/ 1000,
      );

  @override
  bool operator ==(Object other) =>
      other is Neo4jLocalDateTime &&
      other.year == year &&
      other.month == month &&
      other.day == day &&
      other.hour == hour &&
      other.minute == minute &&
      other.second == second &&
      other.nanosecond == nanosecond;

  @override
  int get hashCode =>
      Object.hash(year, month, day, hour, minute, second, nanosecond);

  @override
  String toString() =>
      '${Neo4jDate(year, month, day)}T${Neo4jTime(hour, minute, second, nanosecond).clock}';
}

/// A Cypher `DURATION`: months, days, seconds and nanoseconds are kept apart
/// because a month or a day has no fixed length.
class Neo4jDuration {
  final int months;
  final int days;
  final int seconds;
  final int nanoseconds;

  const Neo4jDuration({
    this.months = 0,
    this.days = 0,
    this.seconds = 0,
    this.nanoseconds = 0,
  });

  /// An exact duration: no months or days, only elapsed time.
  ///
  /// Normalized the way Neo4j does it: [nanoseconds] is never negative, so
  /// -1.5s is -2 seconds plus 500ms.
  Neo4jDuration.fromDuration(Duration duration)
      : months = 0,
        days = 0,
        seconds = (duration.inMicroseconds -
                duration.inMicroseconds % Duration.microsecondsPerSecond) ~/
            Duration.microsecondsPerSecond,
        nanoseconds =
            duration.inMicroseconds % Duration.microsecondsPerSecond * 1000;

  /// The elapsed time, counting a day as 24 hours and truncating to
  /// microseconds. Throws when [months] is not zero: a month is not a fixed
  /// amount of time.
  Duration toDuration() {
    if (months != 0) {
      throw StateError('A duration with months has no fixed length: $this');
    }
    return Duration(
      days: days,
      seconds: seconds,
      microseconds: nanoseconds ~/ 1000,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is Neo4jDuration &&
      other.months == months &&
      other.days == days &&
      other.seconds == seconds &&
      other.nanoseconds == nanoseconds;

  @override
  int get hashCode => Object.hash(months, days, seconds, nanoseconds);

  @override
  String toString() =>
      'Neo4jDuration(months: $months, days: $days, seconds: $seconds, '
      'nanoseconds: $nanoseconds)';
}

/// A Cypher `POINT` in 2 or 3 dimensions.
class Neo4jPoint {
  /// SRID of WGS-84 longitude/latitude (2D).
  static const int sridWgs84 = 4326;

  /// SRID of WGS-84 longitude/latitude/height (3D).
  static const int sridWgs84_3d = 4979;

  /// SRID of cartesian x/y (2D).
  static const int sridCartesian = 7203;

  /// SRID of cartesian x/y/z (3D).
  static const int sridCartesian3d = 9157;

  /// The coordinate reference system, one of the `srid*` constants.
  final int srid;

  /// x, or longitude for a geographic point.
  final double x;

  /// y, or latitude for a geographic point.
  final double y;

  /// z, or height; `null` for a 2D point.
  final double? z;

  const Neo4jPoint(this.srid, this.x, this.y, [this.z]);

  /// A cartesian point.
  const Neo4jPoint.cartesian(this.x, this.y, [this.z])
      : srid = z == null ? sridCartesian : sridCartesian3d;

  /// A geographic (WGS-84) point.
  const Neo4jPoint.geographic({
    required double longitude,
    required double latitude,
    double? height,
  })  : x = longitude,
        y = latitude,
        z = height,
        srid = height == null ? sridWgs84 : sridWgs84_3d;

  @override
  bool operator ==(Object other) =>
      other is Neo4jPoint &&
      other.srid == srid &&
      other.x == x &&
      other.y == y &&
      other.z == z;

  @override
  int get hashCode => Object.hash(srid, x, y, z);

  @override
  String toString() =>
      'Neo4jPoint(srid: $srid, x: $x, y: $y${z == null ? '' : ', z: $z'})';
}
