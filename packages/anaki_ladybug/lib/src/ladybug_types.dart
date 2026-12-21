/// Value types of the Ladybug graph model that have no Dart equivalent.
///
/// Instants ([DateTime]), intervals ([Duration]), byte arrays (`Uint8List`),
/// wide integers ([BigInt]), lists, maps and scalars use the plain Dart
/// types; everything else is one of the classes below.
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

/// The engine's own id for a node: the table it lives in and its position
/// there. Printed as `table:offset` (`0:12`).
///
/// It is what `id(n)` returns and what [LadybugNode.id],
/// [LadybugRelationship.startNodeId] and [LadybugRelationship.endNodeId]
/// hold as text. It identifies a node inside one database file; it is not a
/// business key, and the offset of a deleted node can be reused. Match on
/// the table's primary key when the reference has to outlive the session.
class LadybugInternalId {
  /// Id of the node or relationship table.
  final int table;

  /// Position inside the table.
  final int offset;

  const LadybugInternalId(this.table, this.offset);

  /// Parses `table:offset`, the form [toString] prints.
  factory LadybugInternalId.parse(String text) {
    final match = RegExp(r'^\s*(\d+)\s*:\s*(\d+)\s*$').firstMatch(text);
    if (match == null) {
      throw FormatException('Invalid internal id, expected table:offset', text);
    }
    return LadybugInternalId(int.parse(match[1]!), int.parse(match[2]!));
  }

  @override
  bool operator ==(Object other) =>
      other is LadybugInternalId &&
      other.table == table &&
      other.offset == offset;

  @override
  int get hashCode => Object.hash(table, offset);

  @override
  String toString() => '$table:$offset';
}

/// A node of the graph, as returned by `RETURN n`.
class LadybugNode {
  /// The engine's internal id, as `table:offset` text (`0:12`). The same
  /// text appears in [LadybugRelationship.startNodeId] and
  /// [LadybugRelationship.endNodeId], so the three can be compared directly.
  /// See [LadybugInternalId] for what it does and does not guarantee.
  final String id;

  /// The node's labels. A Ladybug node belongs to exactly one node table, so
  /// this list always has one entry: the table name. It is a list to keep
  /// the same shape as other graph clients.
  final List<String> labels;

  /// The node properties, already decoded. A property the table declares
  /// and the node does not set is present with a `null` value.
  final Map<String, dynamic> properties;

  const LadybugNode({
    required this.id,
    this.labels = const [],
    this.properties = const {},
  });

  /// The node table this node belongs to, or an empty string when the
  /// engine reported none.
  String get label => labels.isEmpty ? '' : labels.first;

  /// [id] as a value that can be sent back as a parameter
  /// (`WHERE id(n) = $id`).
  LadybugInternalId get internalId => LadybugInternalId.parse(id);

  /// Shorthand for `properties[key]`.
  dynamic operator [](String key) => properties[key];

  /// Whether the node carries [label].
  bool hasLabel(String label) => labels.contains(label);

  @override
  bool operator ==(Object other) =>
      other is LadybugNode &&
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
class LadybugRelationship {
  /// A key built by this package, not an id of the engine (which does not
  /// expose one for relationships): `start>end:TYPE`, followed by `#` and a
  /// digest of the properties when the relationship has any.
  ///
  /// The same relationship gets the same key in every row and every query,
  /// which is what a graph view needs to draw it once. Two parallel
  /// relationships of the same type between the same nodes with identical
  /// properties share a key, and the key changes when a property changes.
  final String id;

  /// [LadybugNode.id] of the node the relationship starts at.
  final String startNodeId;

  /// [LadybugNode.id] of the node the relationship points to.
  final String endNodeId;

  /// The relationship table (`FOLLOWS`).
  final String type;

  /// The relationship properties, already decoded.
  final Map<String, dynamic> properties;

  const LadybugRelationship({
    required this.id,
    required this.startNodeId,
    required this.endNodeId,
    required this.type,
    this.properties = const {},
  });

  /// Shorthand for `properties[key]`.
  dynamic operator [](String key) => properties[key];

  @override
  bool operator ==(Object other) =>
      other is LadybugRelationship &&
      other.id == id &&
      other.startNodeId == startNodeId &&
      other.endNodeId == endNodeId &&
      other.type == type &&
      _mapEquals(other.properties, properties);

  @override
  int get hashCode => Object.hash(id, type);

  @override
  String toString() => '($startNodeId)-[:$type $properties]->($endNodeId)';
}

/// What a variable-length or named path matches.
///
/// Two Cypher forms produce it, and they differ in which nodes they carry:
///
/// - `MATCH p = (a)-[:KNOWS*1..3]->(b) RETURN p`: [nodes] holds every node
///   of the walk, both ends included, so `nodes.length` is
///   `relationships.length + 1`.
/// - `MATCH (a)-[e:KNOWS*1..3]->(b) RETURN e`: [nodes] holds only the nodes
///   strictly between `a` and `b`, so it is empty for a single hop.
class LadybugPath {
  /// The nodes in the order they are walked. See the class comment for
  /// whether the two ends are part of it.
  final List<LadybugNode> nodes;

  /// The relationships in the order they are walked.
  final List<LadybugRelationship> relationships;

  const LadybugPath({this.nodes = const [], this.relationships = const []});

  /// The number of relationships in the path.
  int get length => relationships.length;

  @override
  bool operator ==(Object other) =>
      other is LadybugPath &&
      _listEquals(other.nodes, nodes) &&
      _listEquals(other.relationships, relationships);

  @override
  int get hashCode => Object.hash(nodes.length, relationships.length);

  @override
  String toString() => 'LadybugPath(${nodes.map((n) => n.id).join(' - ')})';
}

/// A calendar date without time or zone (Cypher `DATE`).
class LadybugDate {
  final int year;
  final int month;
  final int day;

  const LadybugDate(this.year, this.month, this.day);

  /// The date part of [dateTime], in whatever zone it is expressed.
  LadybugDate.fromDateTime(DateTime dateTime)
      : year = dateTime.year,
        month = dateTime.month,
        day = dateTime.day;

  /// Parses `YYYY-MM-DD`.
  factory LadybugDate.parse(String text) {
    final match = RegExp(r'^([+-]?\d{4,})-(\d{2})-(\d{2})$').firstMatch(text);
    if (match == null) throw FormatException('Invalid date', text);
    return LadybugDate(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
  }

  /// Midnight UTC of this date.
  DateTime toDateTime() => DateTime.utc(year, month, day);

  @override
  bool operator ==(Object other) =>
      other is LadybugDate &&
      other.year == year &&
      other.month == month &&
      other.day == day;

  @override
  int get hashCode => Object.hash(year, month, day);

  @override
  String toString() =>
      '${year.toString().padLeft(4, '0')}-${_two(month)}-${_two(day)}';
}
