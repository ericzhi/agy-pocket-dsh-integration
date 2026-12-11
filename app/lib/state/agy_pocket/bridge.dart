import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';

typedef Msg = Map<String, Object?>;

/// Probe only. No DSH server, no remote HTTP service, no account import.
final class Acp {
  Acp(this.child) : lines = StreamIterator(child.stdout.transform(utf8.decoder).transform(const LineSplitter()));
  final Process child;
  final StreamIterator<String> lines;
  int _id = 0;
  bool embeds = false;
  bool loads = false;
  bool lists = false;
  String? identity;
  Future<Msg> request(String method, Msg params, {void Function(Msg)? update}) async {
    final id = ++_id;
    child.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params}));
    await child.stdin.flush();
    Future<Msg> read() async {
      while (await lines.moveNext()) {
        final m = (jsonDecode(lines.current) as Map).cast<String, Object?>();
        if (m['jsonrpc'] != '2.0') throw StateError('unexpected protocol');
        if (m.containsKey('method')) {
          if (m.containsKey('id')) {
            child.stdin.writeln(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': m['id'],
                'error': {'code': -32601, 'message': 'not available in probe'},
              }),
            );
            await child.stdin.flush();
          } else if (m['method'] == 'session/update' && m['params'] is Map) {
            update?.call((m['params'] as Map).cast<String, Object?>());
          }
          continue;
        }
        if (m['id'] != id) throw StateError('wrong response id');
        if (m['error'] is Map) throw AcpError((m['error'] as Map)['code'], method);
        return (m['result'] as Map).cast<String, Object?>();
      }
      throw StateError('engine closed before response');
    }

    return read().timeout(
      Duration(seconds: method == 'session/prompt' ? 120 : 20),
      onTimeout: () {
        child.kill();
        throw TimeoutException(method);
      },
    );
  }

  Future<void> start() async {
    final result = await request('initialize', {'protocolVersion': 1, 'clientCapabilities': {}});
    if (result['protocolVersion'] != 1) throw StateError('unsupported ACP version');
    final caps = result['agentCapabilities'] as Map?;
    embeds = (caps?['promptCapabilities'] as Map?)?['embeddedContext'] == true;
    loads = caps?['loadSession'] == true;
    lists = (caps?['sessionCapabilities'] as Map?)?.containsKey('list') == true;
    identity = (result['agentInfo'] as Map?)?['version'] as String?;
  }

  Future<String> create(String root) async {
    final result = await request('session/new', {'cwd': root, 'mcpServers': []});
    final id = result['sessionId'];
    if (id is! String || id.isEmpty) throw StateError('session id missing');
    return id;
  }

  Future<List<Msg>> load(String engineId, String root) async {
    if (!loads) throw StateError('load not advertised');
    final updates = <Msg>[];
    await request(
      'session/load',
      {'sessionId': engineId, 'cwd': root, 'mcpServers': []},
      update: (u) {
        if (u['sessionId'] == engineId && u['update'] is Map) updates.add((u['update'] as Map).cast<String, Object?>());
      },
    );
    return updates;
  }

  static Uri attachmentUri(String? label) {
    final parts = (label ?? '').replaceAll(String.fromCharCode(92), '/').split('/');
    final content = String.fromCharCodes(
      parts.last.runes
          .where((r) => r >= 32 && r != 127 && !(r >= 0x202a && r <= 0x202e) && !(r >= 0x2066 && r <= 0x2069))
          .take(85),
    ).trim();
    final name = content.isEmpty || content == '.' || content == '..' ? 'selected.txt' : content;
    return Uri(scheme: 'file', host: '', pathSegments: ['agy-pocket', name]);
  }

  Future<String> turn(
    String sid,
    String question, {
    String? attachment,
    String? attachmentName,
    void Function(String)? onText,
  }) async {
    if (attachment != null && (!embeds || utf8.encode(attachment).length > 16384)) throw StateError('无法传送此附件');
    final out = StringBuffer();
    final response = await request(
      'session/prompt',
      {
        'sessionId': sid,
        'prompt': [
          {'type': 'text', 'text': question},
          if (attachment != null)
            {
              'type': 'resource',
              'resource': {
                'uri': attachmentUri(attachmentName).toString(),
                'mimeType': 'text/plain',
                'text': attachment,
              },
            },
        ],
      },
      update: (u) {
        if (u['sessionId'] != sid || u['update'] is! Map) return;
        final update = u['update'] as Map;
        final content = update['content'];
        if (update['sessionUpdate'] != 'agent_message_chunk' ||
            content is! Map ||
            content['type'] != 'text' ||
            content['text'] is! String)
          return;
        final part = content['text'] as String;
        if (out.length + part.length > 65536) throw StateError('结果超出预览容量');
        out.write(part);
        onText?.call(out.toString());
      },
    );
    if (response['stopReason'] != 'end_turn' || out.toString().trim().isEmpty) throw StateError('没有完整结果');
    return out.toString();
  }

  Future<void> close() async {
    child.kill();
    await lines.cancel();
    await child.exitCode;
  }
}

final class AcpError implements Exception {
  AcpError(this.code, this.method);
  final Object? code;
  final String method;
  @override
  String toString() => 'ACP $method error $code';
}

/// Own adapter projection. Reuse upstream DSH Go's ChatTranscript unchanged.
/// The sequence below is App-local presentation data, not an AGY/DSH log cursor.
typedef PocketTurn = ({String ask, String? file, int bytes, String answer});
ChatTranscript pocketTranscript(List<PocketTurn> turns) {
  final out = ChatTranscript();
  for (var n = 0; n < turns.length; n++) {
    final t = turns[n], time = DateTime.now().millisecondsSinceEpoch;
    out.apply(
      SessionLogEvent.fromJson({
        'type': 'user/message',
        'seq': n * 2,
        'time': time,
        'data': {
          'id': 'u$n',
          'role': 'user',
          'source': {'kind': 'user'},
          'content': [
            {'type': 'text', 'text': t.ask},
            if (t.file != null)
              {
                'type': 'file',
                'attachment': {'name': t.file, 'bytes': t.bytes},
              },
          ],
        },
      }),
    );
    out.apply(
      SessionLogEvent.fromJson({
        'type': 'assistant/message',
        'seq': n * 2 + 1,
        'time': time,
        'data': {
          'turn': n + 1,
          'step': 1,
          'message': {
            'id': 'a$n',
            'role': 'assistant',
            'source': {'kind': 'assistant'},
            'content': [
              {'type': 'text', 'text': t.answer},
            ],
          },
        },
      }),
    );
  }
  return out;
}
