import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'bridge.dart';

class PocketBackend {
  PocketBackend(this.root, this.binary);
  final Directory root;
  final File binary;
  static Future<PocketBackend> load() async {
    final m = await const MethodChannel('dsh/app').invokeMapMethod<String, String>('agyPocketPaths') ?? {};
    final root = await Directory(m['private']!).create(recursive: true);
    return PocketBackend(root, File(m['binary']!));
  }

  String get cwd => '${root.path}/workspace';
  String chatCwd(String? chat) {
    if (chat == null) return cwd;
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(chat)) throw ArgumentError('Invalid chat id');
    return '${root.path}/workspaces/$chat';
  }

  Future<Process> spawn({bool login = false, String? chat}) async {
    const hash = '4bfd1e1017938a86b0a8514694887b51a3403be0380d51e2896990ff47c7c3b5';
    if (!await binary.exists() || (await sha256.bind(binary.openRead()).first).toString() != hash) {
      throw StateError('未找到已核验的官方 AGY');
    }
    final home = await Directory('${root.path}/home').create(recursive: true);
    final tmp = await Directory('${root.path}/tmp').create(recursive: true);
    final working = chatCwd(chat);
    await Directory(working).create(recursive: true);
    return Process.start(
      binary.path,
      ['acp', '--disable-telemetry', if (login) '--login'],
      workingDirectory: working,
      includeParentEnvironment: false,
      environment: {
        'HOME': home.path,
        'TMPDIR': tmp.path,
        'PATH': '/system/bin',
        if (login) 'BROWSER': '/system/bin/false',
      },
    );
  }

  File get journal => File('${root.path}/thread.json');
  Future<Map> restore() async => await journal.exists() ? jsonDecode(await journal.readAsString()) as Map : {};
  Future<void> persist(String? sid, List<PocketTurn> turns) async {
    final f = File('${journal.path}.tmp');
    await f.writeAsString(
      jsonEncode({
        'session': sid,
        'turns': [
          for (final t in turns) {'ask': t.ask, 'file': t.file, 'bytes': t.bytes, 'answer': t.answer},
        ],
      }),
      flush: true,
    );
    await f.rename(journal.path);
  }

  Future<AgyLogin> auth() async {
    final p = await spawn(login: true);
    final url = Completer<Uri>();
    final subs = <StreamSubscription<String>>[];
    void watch(Stream<List<int>> bytes) {
      subs.add(
        bytes.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
          if (url.isCompleted || line.length > 8192) return;
          final uri = Uri.tryParse(line.trim());
          if (uri?.scheme == 'https' &&
              uri?.host == 'accounts.google.com' &&
              uri!.userInfo.isEmpty &&
              !uri.hasPort &&
              !uri.hasFragment &&
              uri.hasQuery &&
              const ['/o/oauth2/auth', '/o/oauth2/v2/auth'].contains(uri.path)) {
            url.complete(uri);
          }
        }, onError: (Object _) {}),
      );
    }

    watch(p.stdout);
    watch(p.stderr);
    unawaited(
      p.exitCode.then((_) {
        if (!url.isCompleted) url.completeError(StateError('登录进程结束'));
      }),
    );
    try {
      return AgyLogin(p, await url.future.timeout(const Duration(seconds: 18)), subs);
    } catch (_) {
      p.kill();
      for (final s in subs) {
        await s.cancel();
      }
      rethrow;
    }
  }
}

class AgyLogin {
  AgyLogin(this.process, this.url, this.subs);
  final Process process;
  final Uri url;
  final List<StreamSubscription<String>> subs;
  Future<bool> code(String value) async {
    value = value.trim();
    if (value.isEmpty || value.length > 4096 || value.codeUnits.any((c) => c < 32 || c == 127))
      throw StateError('授权码格式错误');
    process.stdin.writeln(value);
    await process.stdin.flush();
    await process.stdin.close();
    return await process.exitCode.timeout(
          const Duration(seconds: 45),
          onTimeout: () {
            process.kill();
            return 1;
          },
        ) ==
        0;
  }

  Future<void> close() async {
    process.kill();
    for (final s in subs) {
      await s.cancel();
    }
  }
}
