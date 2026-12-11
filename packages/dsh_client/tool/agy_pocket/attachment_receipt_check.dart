import 'dart:io';

import '../../../../app/lib/state/agy_pocket/workbench.dart';

void check(bool ok) {
  if (!ok) throw StateError('Attachment evidence invariant failed');
}

Future<void> denied(Future<void> Function() work) async {
  try {
    await work();
  } on StateError {
    return;
  }
  throw StateError('Operation should be denied');
}

Future<void> main() async {
  final root = await Directory.systemTemp.createTemp('agy-receipt-fixture-');
  try {
    final b = await Workbench.open(root);
    final p = await b.createProject('Testing attachment states');
    final a = await b.createChat('A', project: p);
    final c = await b.createChat('B', project: p);
    final x = await b.importMaterial(
      name: 'input.txt',
      bytes: [65],
      source: 'fixture A',
      chat: a,
    );
    final y = await b.importMaterial(
      name: 'input.txt',
      bytes: [66],
      source: 'fixture B',
      chat: c,
    );
    final original = await b.importMaterial(
      name: 'sample.xlsx',
      bytes: [81],
      source: 'local original',
      project: p,
    );
    await denied(() async {
      await b.enqueue(
        chat: a,
        question: 'Cannot claim B',
        selected: [x],
        payloadMaterial: y,
      );
    });
    final ok = await b.enqueue(
      chat: a,
      question: 'A extract',
      selected: [original, x],
      payloadMaterial: x,
      sourceMaterial: original,
    );
    final failed = await b.enqueue(
      chat: c,
      question: 'B',
      selected: [y],
      payloadMaterial: y,
    );
    Map receipt(Workbench ledger, String task) =>
        ledger.snapshot['tasks'][task]['attachmentReceipt'] as Map;
    check(receipt(b, ok)['stage'] == 'localOnly');
    check(receipt(b, ok)['sha256'] == b.materialExportInfo(a, x)['sha256']);
    check(
      receipt(b, ok)['originalSha256'] ==
          b.materialExportInfo(a, original)['sha256'],
    );
    check(receipt(b, ok)['sha256'] != receipt(b, failed)['sha256']);
    await denied(() => b.markAttachmentAttempt(ok));
    await b.transition(ok, WorkState.running);
    await denied(() => b.completeReply(ok, {'answer': 'Not sent'}));
    await b.markAttachmentAttempt(ok);
    await denied(() => b.markAttachmentAttempt(ok));
    await b.completeReply(ok, {
      'ask': 'A extract',
      'answer': 'Here is my reply',
      'bytes': 1,
    });
    await b.transition(failed, WorkState.running);
    await b.markAttachmentAttempt(failed);
    await b.markAttachmentRequestError(failed);
    await b.transition(
      failed,
      WorkState.failed,
      evidence: 'Fixture error responding to session/prompt',
    );
    final retry = await b.enqueue(
      chat: c,
      question: 'Explicit retry of B',
      selected: [y],
      payloadMaterial: y,
    );
    await b.transition(retry, WorkState.running);
    await b.markAttachmentAttempt(retry);
    final after = await Workbench.open(root);
    await after.reconcileColdStart();
    check(receipt(after, ok)['stage'] == 'replyWithoutReadProof');
    check(receipt(after, failed)['stage'] == 'requestError');
    check(receipt(after, retry)['stage'] == 'attempted');
    check(after.snapshot['tasks'][retry]['state'] == 'unknown');
    check(after.snapshot['tasks'].length == 3);
    await after.saveReplyAsArtifact(task: ok, chat: a, name: 'Verified reply');
    final backup = after.projectBackupManifest(p);
    final copy = await after.restoreProjectCopy(backup);
    final copied = after.snapshot;
    final restoredOk = (copied['tasks'] as Map).entries.singleWhere(
      (e) => e.value['project'] == copy && e.value['question'] == 'A extract',
    );
    final restoredBad = (copied['tasks'] as Map).entries.singleWhere(
      (e) => e.value['project'] == copy && e.value['question'] == 'B',
    );
    final artifact = (copied['artifacts'] as Map).values.singleWhere(
      (e) => e['project'] == copy && e['name'] == 'Verified reply',
    );
    check(
      restoredOk.key != ok &&
          artifact['task'] == restoredOk.key &&
          artifact['chat'] == restoredOk.value['chat'],
    );
    final source = receipt(after, restoredOk.key);
    check(
      source['imported'] == true && source['stage'] == 'replyWithoutReadProof',
    );
    check(
      source['payloadMaterial'] != x &&
          source['sha256'] == receipt(after, ok)['sha256'] &&
          source['originalSha256'] == receipt(after, ok)['originalSha256'],
    );
    check(receipt(after, restoredBad.key)['stage'] == 'requestError');
    final count = (after.snapshot['projects'] as Map).length;
    (backup['tasks'] as Map)[ok]['attachmentReceipt']['payloadMaterial'] = y;
    var rejected = false;
    try {
      await after.restoreProjectCopy(backup);
    } on FormatException {
      rejected = true;
    }
    check(rejected && (after.snapshot['projects'] as Map).length == count);
    stdout.writeln(
      'Restoration fixtures passed: exact materials and linked reply, error not upgraded, spoofed scope not restored.',
    );
    stdout.writeln(
      'Attachment fixtures passed: local, attempted, request error and reply without read proof, isolated versions, explicit retry, cold recovery.',
    );
  } finally {
    await root.delete(recursive: true);
  }
}
