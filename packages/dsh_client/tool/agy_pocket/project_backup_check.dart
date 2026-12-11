import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

import '../../../../app/lib/state/agy_pocket/project_backup.dart';
import '../../../../app/lib/state/agy_pocket/workbench.dart';

void check(bool condition) {
  if (!condition) throw StateError('Project backup invariant failed');
}

Future<void> main() async {
  final root = await Directory.systemTemp.createTemp('agy-backup-fixture-');
  try {
    final board = await Workbench.open(root);
    final project = await board.createProject('Project A');
    final other = await board.createProject('Project B');
    check(
      await board.saveProjectBrief(project, 'Goal version 1', basedOn: 0) == 1,
    );
    check(
      await board.saveProjectBrief(project, 'Goal version 2', basedOn: 1) == 2,
    );
    var rejected = false;
    try {
      await board.saveProjectBrief(project, 'Stale write', basedOn: 1);
    } on StateError {
      rejected = true;
    }
    check(rejected);
    check(
      (await Workbench.open(root)).projectBriefs(project).join('|') ==
          'Goal version 1|Goal version 2',
    );
    check(board.projectBriefs(other).isEmpty);
    final briefOnly = await board.createProject('Brief-only QA');
    await board.saveProjectBrief(briefOnly, 'Project content', basedOn: 0);
    await board.archiveProject(briefOnly, archived: true);
    rejected = false;
    try {
      await board.removeEmptyProject(briefOnly);
    } on StateError {
      rejected = true;
    }
    check(
      rejected && board.projectBriefs(briefOnly).single == 'Project content',
    );
    final chat = await board.createChat('Alpha chat', project: project);
    await board.bindSession(chat, 'DO-NOT-EXPORT-CLI-IDENTITY');
    final fake = List<int>.generate(2 * 1024 * 1024, (i) => (i * 17) & 255);
    final shared = await board.importMaterial(
      name: 'other-secret.xlsx',
      bytes: [42],
      source: 'Other',
      project: other,
    );
    final token = 'a' * 32;
    final stage = await Directory('${root.path}/material-stage').create();
    await File('${stage.path}/$token.ready').writeAsBytes(fake);
    final material = await board.importStagedMaterial(
      name: '项目表.xlsx',
      source: 'Fixture',
      token: token,
      size: fake.length,
      project: project,
    );
    final job = await board.enqueue(
      chat: chat,
      question: 'Analyze A',
      selected: [material],
    );
    try {
      board.projectBackupManifest(project);
      throw Exception('Active backup was unexpectedly accepted');
    } on StateError {
      await board.transition(job, WorkState.running);
      await board.completeReply(job, {'ask': 'Analyze A', 'answer': 'A reply'});
    }
    await board.saveReplyAsArtifact(task: job, chat: chat, name: 'A artifact');
    await board.archiveProject(project, archived: true);
    final manifest = board.projectBackupManifest(project);
    final stageOut = await stageProjectBackup((
      root: root.path,
      manifest: manifest,
    ));
    final file = File('${root.path}/backup-stage/${stageOut.token}.zip');
    final bytes = await file.readAsBytes();
    check(
      bytes.length == stageOut.size &&
          sha256.convert(bytes).toString() == stageOut.digest,
    );
    final zip = ZipDecoder().decodeBytes(bytes, verify: true);
    final payload = utf8.decode(zip.findFile('project.json')!.content);
    check(
      !payload.contains(shared) &&
          !payload.contains('other-secret') &&
          !payload.contains('DO-NOT-EXPORT'),
    );
    check(
      payload.contains('A reply') &&
          payload.contains('A artifact') &&
          payload.contains('项目表.xlsx'),
    );
    final hash = sha256.convert(fake).toString();
    check(
      zip.length == 2 &&
          sha256.convert(zip.findFile('files/$hash.bin')!.content).toString() ==
              hash,
    );
    check(jsonEncode(await verifyProjectBackup(file)) == jsonEncode(manifest));
    final restored = await board.restoreProjectCopy(
      await verifyProjectBackup(file),
    );
    final snapshot = board.snapshot;
    check(
      restored != project && snapshot['projects'][project]['archived'] == true,
    );
    final recoveredChats = (snapshot['chats'] as Map).entries.where(
      (e) => e.value['project'] == restored,
    );
    final recovered = recoveredChats.single;
    check(recovered.key != chat && recovered.value['engineId'] == null);
    check(recovered.value['turns'].single['answer'] == 'A reply');
    final recoveredMaterials = board.projectMaterials(restored);
    check(
      recoveredMaterials.length == 1 &&
          recoveredMaterials.keys.single != material,
    );
    final info = board.projectMaterialExportInfo(
      restored,
      recoveredMaterials.keys.single,
    );
    check(info['sha256'] == hash && info['size'] == fake.length);
    final recoveredBlob = File('${root.path}/materials-v1/$hash.bin');
    check(
      (await sha256.bind(recoveredBlob.openRead()).single).toString() == hash,
    );
    final recoveredArtifacts = board.replyArtifacts(recovered.key as String);
    check(
      board.readReplyArtifact(
            recovered.key as String,
            recoveredArtifacts.keys.single,
          ) ==
          'A reply',
    );
    final malformed = jsonDecode(jsonEncode(manifest)) as Map<String, dynamic>;
    malformed['tasks'].values.single['chat'] = 'outside-backup';
    try {
      await board.restoreProjectCopy(malformed);
      throw StateError('Invalid backup state accepted');
    } on FormatException {
      check(board.snapshot['projects'].length == snapshot['projects'].length);
    }

    final copies = await Future.wait([
      board.restoreProjectCopy(manifest),
      board.restoreProjectCopy(manifest),
    ]);
    final names = board.snapshot['projects'] as Map;
    final baseName = manifest['title'];
    check(names[project]['title'] == baseName);
    check(names[restored]['title'] == '恢复副本 · $baseName');
    check(
      copies.map((id) => names[id]['title']).toSet().containsAll([
        '恢复副本 2 · $baseName',
        '恢复副本 3 · $baseName',
      ]),
    );

    final separateRoot = await Directory('${root.path}/clean-restore').create();
    final cleanBoard = await Workbench.open(separateRoot);
    final cleanCopy = await cleanBoard.restoreProjectCopy(
      await stageProjectRestore(file, separateRoot),
    );
    check(
      cleanBoard.projectBriefs(cleanCopy).join('|') ==
          'Goal version 1|Goal version 2',
    );
    final cleanMaterials = cleanBoard.projectMaterials(cleanCopy);
    check(
      cleanMaterials.length == 1 &&
          cleanMaterials.values.single['sha256'] == hash,
    );
    final cleanBlob = File('${separateRoot.path}/materials-v1/$hash.bin');
    check((await sha256.bind(cleanBlob.openRead()).single).toString() == hash);

    // A well-formed ZIP with an incorrect document hash must still fail.
    final badZip = File('${root.path}/wrong.zip');
    final contents = Archive()
      ..addFile(ArchiveFile.bytes('project.json', utf8.encode(payload)))
      ..addFile(
        ArchiveFile.bytes('files/$hash.bin', List<int>.filled(fake.length, 9)),
      );
    await badZip.writeAsBytes(ZipEncoder().encode(contents, level: 0));
    try {
      await verifyProjectBackup(badZip);
      throw StateError('Wrong embedded file accepted');
    } on FormatException {
      // Expected rejection.
    }
    await discardProjectBackup(root.path, stageOut.token);
    check(!await file.exists());
    final blob = File('${root.path}/materials-v1/$hash.bin');
    final changed = await blob.open(mode: FileMode.writeOnlyAppend);
    await changed.setPosition(0);
    await changed.writeByte(99);
    await changed.close();
    try {
      await stageProjectBackup((root: root.path, manifest: manifest));
      throw Exception('Tampered document was unexpectedly backed up');
    } on StateError {
      check(await Directory('${root.path}/backup-stage').list().isEmpty);
    }
    print(
      'Project ZIP fixture: verified bytes, 2 MiB original, scope, exclusions, cancellation and tamper cleanup.',
    );
  } finally {
    await root.delete(recursive: true);
  }
}
