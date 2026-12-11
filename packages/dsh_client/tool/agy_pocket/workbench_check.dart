import 'dart:io';

import '../../../../app/lib/state/agy_pocket/workbench.dart';

void verify(bool test) {
  if (!test) throw StateError('workbench invariant failed');
}

Future<void> denied(Future<void> Function() f) async {
  try {
    await f();
  } on StateError {
    return;
  }
  throw StateError('operation should have been denied');
}

Future<void> main() async {
  final root = await Directory.systemTemp.createTemp('agy-workbench-');
  try {
    var ledger = await Workbench.open(root);
    final legacy = await ledger.importPreview({
      'session': 'old-cli',
      'turns': [
        {'ask': 'original', 'answer': 'kept', 'file': null, 'bytes': 0},
      ],
    });
    verify(
      await ledger.importPreview({'session': 'would-duplicate'}) == legacy,
    );
    verify(ledger.snapshot['chats'][legacy]['engineId'] == 'old-cli');
    verify(
      ledger.snapshot['chats'][legacy]['turns'].single['answer'] == 'kept',
    );
    final a = await ledger.createProject('A');
    final b = await ledger.createProject('B');
    final ids = await Future.wait([
      ledger.createChat('主线'),
      ledger.createChat('核数据', project: a),
    ]);
    final first = ids[0], second = ids[1];
    verify(ledger.activeChatOnReopen == second);
    final heard = ledger.changes.first;
    await ledger.rememberOpenedChat(first);
    await heard.timeout(const Duration(seconds: 1));
    verify((await Workbench.open(root)).activeChatOnReopen == first);
    await ledger.archiveChat(first, archived: true);
    verify((await Workbench.open(root)).activeChatOnReopen == second);
    await ledger.archiveChat(first, archived: false);
    await ledger.bindSession(first, 'cli-original');
    await denied(() => ledger.bindSession(second, 'cli-original'));
    final x = await ledger.addMaterial(
      name: 'source.csv',
      sha256: 'a' * 64,
      size: 10,
      source: 'pad',
      chat: first,
    );
    final y = await ledger.addMaterial(
      name: 'source.csv',
      sha256: 'b' * 64,
      size: 11,
      source: 'other-app',
      project: a,
    );
    final t = await ledger.enqueue(chat: first, question: '核数据', selected: [x]);
    await ledger.transition(t, WorkState.running);
    await ledger.moveChat(first, a);
    await denied(
      () => ledger.enqueue(chat: second, question: '越权', selected: [x]),
    );
    final t2 = await ledger.enqueue(
      chat: second,
      question: '核不同版本',
      selected: [y],
    );
    await ledger.transition(t2, WorkState.withdrawn);
    await ledger.transition(t, WorkState.stopRequested);
    await denied(() => ledger.transition(t, WorkState.stopped));
    ledger = await Workbench.open(root);
    final s = ledger.snapshot;
    verify(
      s['chats'][first]['project'] == a &&
          s['chats'][first]['engineId'] == 'cli-original',
    );
    verify(
      s['tasks'][t]['project'] == null &&
          s['tasks'][t]['materials'].single == x,
    );
    verify(
      s['tasks'][t]['state'] == 'stopRequested' &&
          s['tasks'][t2]['state'] == 'withdrawn',
    );
    await ledger.transition(
      t,
      WorkState.stopped,
      evidence: 'test engine acknowledged',
    );
    final old = await ledger.recordArtifact(
      task: t,
      name: 'report',
      sha256: 'c' * 64,
    );
    final newId = await ledger.recordArtifact(
      task: t,
      name: 'report',
      sha256: 'd' * 64,
      basedOn: old,
    );
    verify(
      old != newId && ledger.snapshot['artifacts'][newId]['basedOn'] == old,
    );
    await ledger.moveChat(second, b);
    await denied(
      () => ledger.enqueue(chat: second, question: '不可越界', selected: [y]),
    );
    final cold = await ledger.enqueue(
      chat: second,
      question: '未完成任务',
      selected: [],
    );
    await ledger.transition(cold, WorkState.running);
    ledger = await Workbench.open(root);
    await ledger.reconcileColdStart();
    verify(ledger.snapshot['tasks'][cold]['state'] == 'unknown');
    verify(ledger.snapshot['tasks'][t]['state'] == 'stopped');
    final versionTasks = await Future.wait([
      ledger.enqueue(chat: first, question: '初稿', selected: []),
      ledger.enqueue(chat: second, question: '其他线', selected: []),
    ]);
    await Future.wait(
      versionTasks.map((id) => ledger.transition(id, WorkState.running)),
    );
    await ledger.completeReply(versionTasks[0], {
      'ask': '初稿',
      'answer': 'first',
    });
    await denied(
      () => ledger.completeReply(versionTasks[0], {
        'ask': 'duplicate',
        'answer': 'ignored',
      }),
    );
    final v1 = await ledger.saveReplyAsArtifact(
      task: versionTasks[0],
      chat: first,
      name: 'report',
    );
    final taskV2 = await ledger.enqueue(
      chat: first,
      question: '修订',
      selected: [],
    );
    await ledger.transition(taskV2, WorkState.running);
    await ledger.completeReply(taskV2, {'ask': '修订', 'answer': 'second'});
    final v2 = await ledger.saveReplyAsArtifact(
      task: taskV2,
      chat: first,
      name: 'report',
      basedOn: v1,
    );
    await denied(
      () => ledger.saveReplyAsArtifact(
        task: versionTasks[0],
        chat: second,
        name: 'other',
      ),
    );
    ledger = await Workbench.open(root);
    await ledger.reconcileColdStart();
    verify(ledger.snapshot['tasks'][versionTasks[1]]['state'] == 'unknown');
    verify(ledger.snapshot['chats'][first]['turns'].length == 2);
    verify(ledger.replyArtifacts(first)[v2]?['basedOn'] == v1);
    verify(ledger.readReplyArtifact(first, v1) == 'first');
    verify(ledger.readReplyArtifact(first, v2) == 'second');
    verify(ledger.replyArtifacts(second).isEmpty);
    await denied(() async => ledger.readReplyArtifact(second, v2));
    await ledger.moveChat(first, b);
    verify(ledger.replyArtifacts(first).isEmpty);
    await denied(
      () => ledger.saveReplyAsArtifact(
        task: taskV2,
        chat: first,
        name: 'unsafe move',
      ),
    );
    final shared = await ledger.importMaterial(
      name: 'sheet.xlsx',
      bytes: [0x50, 0x4b, 0, 0xff],
      source: 'fixture provider',
      project: b,
    );
    final personal = await ledger.importMaterial(
      name: 'same.txt',
      bytes: [0x41],
      source: 'fixture local',
      chat: first,
    );
    final edited = await ledger.importMaterial(
      name: 'same.txt',
      bytes: [0x42],
      source: 'fixture local',
      chat: first,
    );
    ledger = await Workbench.open(root);
    verify((await ledger.readMaterial(second, shared)).last == 255);
    verify(ledger.materialsForChat(first).containsKey(shared));
    verify(!ledger.materialsForChat(second).containsKey(personal));
    await denied(() async => ledger.readMaterial(second, personal));
    verify((await ledger.readMaterial(first, personal)).single == 0x41);
    verify((await ledger.readMaterial(first, edited)).single == 0x42);
    await ledger.moveChat(second, a);
    await denied(() async => ledger.readMaterial(second, shared));
    final corruptDigest = ledger.materialsForChat(first)[edited]!['sha256'];
    await File('${root.path}/materials-v1/$corruptDigest.bin')
        .writeAsBytes([0x43]);
    await denied(() async => ledger.readMaterial(first, edited));
    final stageDir = await Directory('${root.path}/material-stage').create();
    final token = 'f' * 32;
    final stage = await File('${stageDir.path}/$token.ready')
        .writeAsBytes(List<int>.filled(2 * 1024 * 1024, 97));
    await denied(
      () => ledger.importStagedMaterial(
        token: token,
        size: 5,
        name: 'larger.csv',
        source: 'test staging',
        project: b,
      ),
    );
    verify(await stage.exists());
    final stagedId = await ledger.importStagedMaterial(
      token: token,
      size: 2 * 1024 * 1024,
      name: 'larger.csv',
      source: 'test staging',
      project: b,
    );
    verify(!await stage.exists());
    verify(
      ledger.materialsForChat(first)[stagedId]?['size'] == 2 * 1024 * 1024,
    );
    await denied(() async => ledger.readMaterial(first, stagedId));
    verify(
      ledger.materialExportInfo(first, stagedId)["size"] == 2 * 1024 * 1024,
    );
    await denied(() async => ledger.materialExportInfo(second, stagedId));
    final canceled = 'e' * 32;
    await File('${stageDir.path}/$canceled.ready')
        .writeAsString('not committed');
    await ledger.discardStagedMaterial(canceled);
    verify(!await File('${stageDir.path}/$canceled.ready').exists());
    final oldTemp = await File('${stageDir.path}/${'d' * 32}.part')
        .writeAsString('partial');
    await ledger.removeExpiredStages(
      now: DateTime.now().add(const Duration(days: 2)),
    );
    verify(!await oldTemp.exists());
    final archiveJob = await ledger.enqueue(
      chat: first,
      question: '归档前任务',
      selected: [personal],
    );
    await denied(() => ledger.archiveProject(b, archived: true));
    await denied(() => ledger.archiveChat(first, archived: true));
    ledger = await Workbench.open(root);
    await ledger.reconcileColdStart();
    verify(ledger.snapshot['tasks'][archiveJob]['state'] == 'withdrawn');
    await ledger.archiveProject(b, archived: true);
    verify(ledger.isChatArchived(first));
    verify((await ledger.readMaterial(first, personal)).single == 65);
    await denied(
      () => ledger.enqueue(chat: first, question: 'read only', selected: []),
    );
    await denied(() => ledger.moveChat(first, a));
    await denied(() => ledger.archiveChat(first, archived: false));
    ledger = await Workbench.open(root);
    verify(ledger.isChatArchived(first));
    await ledger.archiveProject(b, archived: false);
    verify(!ledger.isChatArchived(first));
    await ledger.archiveChat(first, archived: true);
    await ledger.archiveProject(b, archived: true);
    await ledger.archiveProject(b, archived: false);
    verify(ledger.isChatArchived(first));
    await ledger.archiveChat(first, archived: false);
    verify(
      !ledger.isChatArchived(first) &&
          ledger.snapshot['chats'][first]['engineId'] == 'cli-original',
    );
    final empty = await ledger.createProject('Empty');
    await denied(() => ledger.removeEmptyProject(empty));
    await ledger.archiveProject(empty, archived: true);
    verify(ledger.projectRemovalInfo(empty).chats == 0);
    await ledger.removeEmptyProject(empty);
    await ledger.archiveProject(b, archived: true);
    final inventory = ledger.projectRemovalInfo(b);
    verify(
      inventory.chats > 0 && inventory.materials > 0 && inventory.tasks > 0,
    );
    await denied(() => ledger.removeEmptyProject(b));
    final materialsOnly = await ledger.createProject('Materials only');
    final exportId = await ledger.importMaterial(
      name: 'useful.txt',
      bytes: [65],
      source: 'fixture',
      project: materialsOnly,
    );
    await ledger.archiveProject(materialsOnly, archived: true);
    verify(
      ledger.projectRemovalInfo(materialsOnly).chats == 0 &&
          ledger.projectRemovalInfo(materialsOnly).materials == 1,
    );
    verify(ledger.projectMaterials(materialsOnly).keys.single == exportId);
    verify(
      ledger.projectMaterialExportInfo(materialsOnly, exportId)['name'] ==
          'useful.txt',
    );
    verify(ledger.projectMaterials(b).containsKey(personal));
    verify(!ledger.projectMaterials(b).containsKey(exportId));
    await denied(() async => ledger.projectMaterialExportInfo(b, exportId));
    await denied(() => ledger.removeEmptyProject(materialsOnly));
    ledger = await Workbench.open(root);
    verify(!ledger.snapshot['projects'].containsKey(empty));
    verify(ledger.projectRemovalInfo(b) == inventory);
    verify((await ledger.readMaterial(first, personal)).single == 65);
    // Deletion never follows the filesystem, and refuses links crossing a project.
    final bRemoval = ledger.projectRecordRemovalPlan(b);
    verify(bRemoval.blocked); // includes a conversation moved after execution
    await denied(
      () => ledger.removeProjectRecords(
        b,
        confirmedFingerprint: bRemoval.fingerprint,
      ),
    );
    final archived = ledger.projectRecordRemovalPlan(materialsOnly);
    verify(!archived.blocked);
    await ledger.renameEntry(
      materialsOnly,
      project: true,
      title: 'Renamed during confirmation',
    );
    await denied(
      () => ledger.removeProjectRecords(
        materialsOnly,
        confirmedFingerprint: archived.fingerprint,
      ),
    );
    final fresh = ledger.projectRecordRemovalPlan(materialsOnly);
    await ledger.removeProjectRecords(
      materialsOnly,
      confirmedFingerprint: fresh.fingerprint,
    );
    final reopened = await Workbench.open(root);
    verify(!reopened.snapshot['projects'].containsKey(materialsOnly));
    verify(!reopened.snapshot['materials'].containsKey(exportId));
    verify((await reopened.readMaterial(first, personal)).single == 65);
    print(
      'Workbench fixture passed: move without duplicated session; immutable task scope; selected materials only; stop receipt; cold restart; artifact versions.',
    );
  } finally {
    await root.delete(recursive: true);
  }
}
