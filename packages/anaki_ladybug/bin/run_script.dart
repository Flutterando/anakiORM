// Applies a Cypher script to a LadybugDB database file.
//
//   dart run anaki_ladybug:run_script <database> <script>
//
// The database is created when it does not exist. The script may hold any
// number of statements separated by `;` and runs in one transaction, so a
// script that fails halfway leaves the database as it was.
import 'dart:io';

import 'package:anaki_ladybug/anaki_ladybug.dart';
import 'package:anaki_orm/anaki_orm.dart';

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    stderr.writeln(
      'Usage: dart run anaki_ladybug:run_script <database file> <script.cypher>',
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

  final graph = AnakiLadybug(
    LadybugDriver(path: database, bufferPoolSize: 256 * 1024 * 1024),
  );
  try {
    await graph.open();
    await graph.transaction((tx) => tx.execute(script.readAsStringSync()));

    final tables = await graph.query(
      'CALL show_tables() RETURN name, type ORDER BY type, name',
    );
    stdout.writeln('Applied ${script.path} to $database');
    for (final table in tables) {
      final name = table['name'] as String;
      final isNode = table['type'] == 'NODE';
      final total = await graph.scalar<int>(
        isNode
            ? 'MATCH (n:`$name`) RETURN count(n) AS total'
            : 'MATCH ()-[r:`$name`]->() RETURN count(r) AS total',
      );
      stdout.writeln('  ${isNode ? 'node' : 'rel '}  $name: $total');
    }
  } on AnakiException catch (e) {
    stderr.writeln('Failed: ${e.message}');
    exitCode = 1;
  } finally {
    await graph.close();
  }
}
