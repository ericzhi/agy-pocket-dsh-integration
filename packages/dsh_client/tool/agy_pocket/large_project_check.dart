import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../../../app/lib/state/agy_pocket/project_backup.dart';
import '../../../../app/lib/state/agy_pocket/workbench.dart';

void check(bool ok, String message) {
  if (!ok) throw StateError(message);
}

Future<void> main() async {
  // Only a fresh, disposable synthetic project. Run with 2 GiB free.
  final root = await Directory.systemTemp.createTemp(
    'agy-large-project-fixture-',
  );
  try {
    final board = await Workbench.open(root);
    final project = await board.createProject('Large QA project');
    final left = await board.createChat('Main', project: project);
    final right = await board.createChat('Data review', project: project);
    final outsider = await board.createChat('Unrelated');
    final stage = await Directory('${root.path}/material-stage').create();
    final chunk = Uint8List(1024 * 1024);
    const fileSize = 61 * 1024 * 1024;
    const count = 17;
    for (var i = 0; i < count; i++) {
      chunk[0] = i;
      final token = (i + 1).toRadixString(16).padLeft(32, '0');
      final file = await File('${stage.path}/$token.ready')
          .open(mode: FileMode.write);
      try {
        for (var j = 0; j < 61; j++) {
          chunk[1] = j;
          await file.writeFrom(chunk);
        }
      } finally {
        await file.close();
      }
      await board.importStagedMaterial(
        token: token,
        name: 'QA-$i.bin',
        size: fileSize,
        source: 'Synthetic size test',
        project: project,
      );
    }

    final reloaded = await Workbench.open(root);
    final rows = reloaded.materialsForChat(left);
    check(
      rows.length == count && reloaded.materialsForChat(right).length == count,
      'Project inputs did not survive reload',
    );
    check(
      reloaded.materialsForChat(outsider).isEmpty,
      'Project inputs leaked to another chat',
    );
    final seen = <String>{};
    var bytes = 0;
    for (final item in rows.keys) {
      final row = reloaded.materialExportInfo(left, item);
      final hash = row['sha256'] as String;
      check(seen.add(hash), 'Duplicate blob does not count as a unique input');
      final stored = File('${root.path}/materials-v1/$hash.bin');
      final length = await stored.length();
      check(
        length == fileSize && length == row['size'],
        'File length was not preserved',
      );
      check(
        (await sha256.bind(stored.openRead()).single).toString() == hash,
        'File bytes changed',
      );
      bytes += length;
    }
    check(bytes > (1 << 30), 'Fixture did not exceed one GiB');
    var rejectedForSize = false;
    try {
      await stageProjectBackup((
        root: root.path,
        manifest: reloaded.projectBackupManifest(project),
      ));
    } on StateError catch (e) {
      rejectedForSize = e.message == 'Project does not fit the backup limit';
    }
    check(
      rejectedForSize,
      'Oversized ZIP was not rejected for the expected reason',
    );
    check(
      !await Directory('${root.path}/backup-stage').exists(),
      'Oversized backup should not create a staging file',
    );
    check(
      (await Workbench.open(root)).projectMaterials(project).length == count,
      'Failed backup altered the project',
    );
    stdout.writeln(
      'PASS: $count unique material files, $bytes bytes; SHA-256/reload/scope verified; oversized ZIP rejected without changes.',
    );
  } finally {
    // root was just created by createTemp in this process and is not reused.
    await root.delete(recursive: true);
  }
}
