import 'dart:io';

import '../../../../app/lib/state/agy_pocket/bridge.dart';

void require(bool truth) {
  if (!truth) throw StateError('native chat contract failed');
}

Future<void> main() async {
  require(
    Acp.attachmentUri(null).toString() == 'file:///agy-pocket/selected.txt',
  );
  final label = Acp.attachmentUri('../报 表#1.csv');
  require(
    label.pathSegments.length == 2 &&
        label.pathSegments.last == '报 表#1.csv' &&
        label.fragment.isEmpty,
  );
  final tmp = await Directory.systemTemp.createTemp('pocket-native-');
  Acp? first, next, stop;
  Future<Acp> fixture([String mode = 'ok']) async => Acp(
    await Process.start('python3', [
      'tool/agy_pocket/native_fixture.py',
      tmp.path,
      mode,
    ]),
  );
  try {
    first = await fixture();
    await first.start();
    final identity = await first.create(tmp.path);
    final update = <String>[];
    const question = '读给我听';
    final answer = await first.turn(
      identity,
      question,
      attachment: 'code=native-chat-round-51',
      onText: update.add,
    );
    require(answer == '读取=native-chat-round-51' && update.last == answer);
    final view = pocketTranscript([
      (ask: question, file: 'selected.txt', bytes: 25, answer: answer),
    ]);
    require(view.items.length == 2);
    await first.close();
    first = null;
    next = await fixture();
    await next.start();
    require(
      (await next.load(identity, tmp.path)).single['sessionUpdate'] ==
          'agent_message_chunk',
    );
    stop = await fixture('cancel');
    await stop.start();
    try {
      await stop.turn(
        await stop.create(tmp.path),
        question,
        attachment: 'code=cancel',
      );
      throw FormatException('cancelled turn projected as final');
    } on StateError catch (e) {
      require(e.message == '没有完整结果');
    }
    print(
      'Native chat adapter: attachment bytes, scoped streaming reply, original renderer rows, same-session load, cancellation passed (fixture).',
    );
  } finally {
    await first?.close();
    await next?.close();
    await stop?.close();
    await tmp.delete(recursive: true);
  }
}
