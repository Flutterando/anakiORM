// Applies a Cypher script to a Grafeo database file.
//
//   dart run anaki_grafeo:run_script <database> <script>
//
// The database is created when it does not exist. The script may hold any
// number of statements separated by `;` and runs in one transaction, so a
// script that fails halfway leaves the database as it was.
import 'dart:io';

import 'package:anaki_grafeo/anaki_grafeo.dart';
import 'package:anaki_orm/anaki_orm.dart';

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    stderr.writeln(
      'Usage: dart run anaki_grafeo:run_script <database file> <script.cypher>',
    );
    exitCode = 64;
    return;
  }
  final database = args[0];
  final script = File(args[1]);
  if (!script.existsSync()) {
    stderr.writeln('Script not found: ${script.path}');
    exitCode = 66;
    return;
  }

  final graph = AnakiGrafeo(GrafeoDriver(path: database));
  try {
    await graph.open();
    await graph.transaction((tx) => tx.execute(script.readAsStringSync()));

    stdout.writeln('Applied ${script.path} to $database');
    final labels = await graph.query(
      'MATCH (n) UNWIND labels(n) AS label '
      'RETURN label, count(*) AS total ORDER BY label',
    );
    for (final row in labels) {
      stdout.writeln('  node  ${row['label']}: ${row['total']}');
    }
    final types = await graph.query(
      'MATCH ()-[r]->() RETURN type(r) AS type, count(*) AS total ORDER BY type',
    );
    for (final row in types) {
      stdout.writeln('  rel   ${row['type']}: ${row['total']}');
    }
  } on AnakiException catch (e) {
    stderr.writeln('Failed: ${e.message}');
    exitCode = 1;
  } finally {
    await graph.close();
  }
}
