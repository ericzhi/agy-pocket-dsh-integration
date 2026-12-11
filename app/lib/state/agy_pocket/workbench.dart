import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

enum WorkState { queued, running, stopRequested, withdrawn, stopped, succeeded, failed, interrupted, unknown }

/// Local metadata only. A project membership change never grants engine access.
/// Task inputs are immutable after enqueue. This object does not run commands.
class Workbench {
  Workbench._(this._file, this._entries);
  final File _file;
  Map<String, dynamic> _entries;
  Future<void> _tail = Future<void>.value();
  final Random _random = Random.secure();
  final _commits = StreamController<void>.broadcast();

  Stream<void> get changes => _commits.stream;

  static Future<Workbench> open(Directory root) async {
    await root.create(recursive: true);
    final f = File('${root.path}/workbench-v1.json');
    final data = await f.exists() ? jsonDecode(await f.readAsString()) : null;
    if (data != null && (data is! Map<String, dynamic> || data['schema'] != 1)) {
      throw const FormatException('Unknown workbench format; original preserved');
    }
    return Workbench._(
      f,
      data as Map<String, dynamic>? ??
          {'schema': 1, 'projects': {}, 'chats': {}, 'materials': {}, 'tasks': {}, 'artifacts': {}},
    );
  }

  Map<String, dynamic> get snapshot => _copy(_entries);
  static Map<String, dynamic> _copy(Map<String, dynamic> map) => jsonDecode(jsonEncode(map)) as Map<String, dynamic>;

  Future<T> _change<T>(T Function(Map<String, dynamic>) edit) {
    final operation = _tail.then((_) async {
      final shadow = _copy(_entries);
      final result = edit(shadow);
      final tmp = File('${_file.path}.tmp');
      await tmp.writeAsString(jsonEncode(shadow), flush: true);
      await tmp.rename(_file.path);
      _entries = shadow;
      _commits.add(null);
      return result;
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  String _id() => List.generate(16, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  static Map<String, dynamic> _table(Map<String, dynamic> state, String key) => state[key] as Map<String, dynamic>;
  static Map<String, dynamic> _require(Map<String, dynamic> state, String table, String id) =>
      _table(state, table)[id] as Map<String, dynamic>? ?? (throw ArgumentError('Unknown $table entry'));
  static String _title(String title) {
    final value = title.trim();
    if (value.isEmpty || value.length > 160) throw ArgumentError('Title must have 1–160 characters');
    return value;
  }

  static bool _activeTask(Map task) =>
      {WorkState.queued.name, WorkState.running.name, WorkState.stopRequested.name}.contains(task['state']);

  static bool _archivedProject(Map<String, dynamic> state, Object? id) =>
      id is String && _require(state, 'projects', id)['archived'] == true;

  static bool _archivedChat(Map<String, dynamic> state, String id) {
    final chat = _require(state, 'chats', id);
    return chat['archived'] == true || _archivedProject(state, chat['project']);
  }

  List<String> projectBriefs(String project) => _readBriefs(_require(_entries, 'projects', project)['briefs']);

  static List<String> _readBriefs(Object? raw) {
    if (raw == null) return [];
    if (raw is! List || raw.length > 30) throw const FormatException('Invalid brief history');
    return [
      for (final item in raw)
        if (item is String && item.trim().isNotEmpty && utf8.encode(item).length <= 4096)
          item
        else
          throw const FormatException('Invalid brief revision'),
    ];
  }

  Future<int> saveProjectBrief(String project, String text, {required int basedOn}) => _change((s) {
    final row = _require(s, 'projects', project);
    if (row['archived'] == true) throw StateError('Project is archived');
    final versions = _readBriefs(row['briefs']);
    if (versions.length != basedOn) throw StateError('Brief changed while editing');
    final words = text.trim();
    if (words.isEmpty || utf8.encode(words).length > 4096) throw ArgumentError('Invalid brief length');
    if (versions.isNotEmpty && versions.last == words) return versions.length;
    if (versions.length >= 30) throw StateError('Brief history limit reached');
    row['briefs'] = versions..add(words);
    return versions.length;
  });

  bool isChatArchived(String id) => _archivedChat(_entries, id);

  String? get activeChatOnReopen {
    final chats = _table(_entries, 'chats');
    final last = _entries['lastOpenedChat'];
    if (last is String && chats.containsKey(last) && !_archivedChat(_entries, last)) return last;
    for (final id in chats.keys.toList().reversed) {
      if (!_archivedChat(_entries, id)) return id;
    }
    return null;
  }

  Future<void> rememberOpenedChat(String id) => _change((s) {
    if (!_archivedChat(s, id)) s['lastOpenedChat'] = id;
  });

  Future<void> archiveChat(String id, {required bool archived}) => _change((s) {
    final chat = _require(s, 'chats', id);
    if (archived && _table(s, 'tasks').values.whereType<Map>().any((t) => t['chat'] == id && _activeTask(t))) {
      throw StateError('Conversation has an active task');
    }
    if (!archived && _archivedProject(s, chat['project'])) {
      throw StateError('Restore the containing project first');
    }
    chat['archived'] = archived;
  });

  Future<void> archiveProject(String id, {required bool archived}) => _change((s) {
    final project = _require(s, 'projects', id);
    final members = _table(
      s,
      'chats',
    ).entries.where((e) => (e.value as Map)['project'] == id).map((e) => e.key).toSet();
    if (archived &&
        _table(
          s,
          'tasks',
        ).values.whereType<Map>().any((t) => (t['project'] == id || members.contains(t['chat'])) && _activeTask(t))) {
      throw StateError('Project has active tasks');
    }
    // Individual conversation archive flags are left as-is.
    project['archived'] = archived;
  });

  static ({String title, int chats, int materials, int artifacts, int tasks, int active, bool archived})
  _projectRemoval(Map<String, dynamic> state, String id) {
    final project = _require(state, 'projects', id);
    final chats = _table(
      state,
      'chats',
    ).entries.where((entry) => (entry.value as Map)['project'] == id).map((entry) => entry.key).toSet();
    bool inScope(Map row) => row['project'] == id || chats.contains(row['chat']);
    final tasks = _table(state, 'tasks').values.whereType<Map>().where(inScope).toList();
    return (
      title: project['title'] as String,
      chats: chats.length,
      materials: _table(state, 'materials').values.whereType<Map>().where(inScope).length,
      artifacts: _table(state, 'artifacts').values.whereType<Map>().where(inScope).length,
      tasks: tasks.length,
      active: tasks.where(_activeTask).length,
      archived: project['archived'] == true,
    );
  }

  ({String title, int chats, int materials, int artifacts, int tasks, int active, bool archived}) projectRemovalInfo(
    String id,
  ) => _projectRemoval(_entries, id);

  /// Remove only archived, empty local project records. No paths or engine
  /// storage are deleted here. Recheck inside the serialized transaction.
  Future<void> removeEmptyProject(String id) => _change((s) {
    final scope = _projectRemoval(s, id);
    if (!scope.archived ||
        scope.chats != 0 ||
        scope.materials != 0 ||
        scope.artifacts != 0 ||
        scope.tasks != 0 ||
        _readBriefs(_require(s, 'projects', id)['briefs']).isNotEmpty) {
      throw StateError('Only an archived empty project can be removed');
    }
    _table(s, 'projects').remove(id);
  });

  // Projects that still have history linked across project boundaries cannot
  // be removed as a unit. Do not silently discard or rewrite the other side.
  static ({String fingerprint, bool blocked}) _removalPlan(Map<String, dynamic> state, String id) {
    final projects = _table(state, 'projects'), chats = _table(state, 'chats');
    final project = _require(state, 'projects', id);
    final members = {
      for (final e in chats.entries)
        if ((e.value as Map)['project'] == id) e.key: e.value,
    };
    final scoped = <String, Map<String, dynamic>>{};
    var blocked = project['archived'] != true;
    for (final table in ['materials', 'artifacts', 'tasks']) {
      final selected = scoped[table] = {};
      for (final e in _table(state, table).entries) {
        final row = e.value as Map;
        final linkedProject = row['project'];
        final chat = row['chat'];
        final ownChat = members.containsKey(chat);
        if (linkedProject != id && !ownChat) continue;
        if (chat != null && !ownChat ||
            ownChat && linkedProject != id && (table != 'materials' || linkedProject != null)) {
          blocked = true;
        }
        if (table == 'tasks' && (_activeTask(row) || row['state'] == WorkState.unknown.name)) blocked = true;
        selected[e.key] = row;
      }
    }
    final material = scoped['materials']!, tasks = scoped['tasks']!, artifacts = scoped['artifacts']!;
    for (final e in _table(state, 'tasks').entries) {
      final task = e.value as Map;
      if (!tasks.containsKey(e.key) && (task['materials'] as List? ?? const []).any(material.containsKey)) {
        blocked = true;
      }
    }
    for (final e in _table(state, 'artifacts').entries) {
      final artifact = e.value as Map;
      if (!artifacts.containsKey(e.key) &&
          (artifacts.containsKey(artifact['basedOn']) || tasks.containsKey(artifact['task']))) {
        blocked = true;
      }
    }
    for (final e in chats.entries) {
      if (members.containsKey(e.key)) continue;
      if (((e.value as Map)['turns'] as List? ?? const []).whereType<Map>().any((t) => tasks.containsKey(t['task']))) {
        blocked = true;
      }
    }
    return (
      fingerprint: sha256.convert(utf8.encode(jsonEncode([projects[id], members, scoped]))).toString(),
      blocked: blocked,
    );
  }

  ({String fingerprint, bool blocked}) projectRecordRemovalPlan(String id) => _removalPlan(_entries, id);

  Map<String, dynamic> projectRemovalBackup(String id) {
    if (projectRecordRemovalPlan(id).blocked) throw StateError('Removal scope is blocked');
    final scope = projectRemovalInfo(id);
    final snapshot = projectBackupManifest(id);
    if ((snapshot['chats'] as Map).length != scope.chats ||
        (snapshot['materials'] as Map).length != scope.materials ||
        (snapshot['tasks'] as Map).length != scope.tasks ||
        (snapshot['artifacts'] as Map).length != scope.artifacts) {
      throw StateError('Project contains records this backup cannot represent');
    }
    for (final record in (snapshot['artifacts'] as Map).values.cast<Map>()) {
      final value = record['text'];
      if (value is! String || sha256.convert(utf8.encode(value)).toString() != record['sha256']) {
        throw StateError('Artifact bytes cannot be backed up');
      }
    }
    final tasks = snapshot['tasks'] as Map;
    final docs = snapshot['materials'] as Map;
    for (final e in tasks.entries) {
      final task = _require(_entries, 'tasks', e.key as String);
      if (task['attachmentReceipt'] != null && (e.value as Map)['attachmentReceipt'] == null) {
        throw StateError('Task attachment evidence cannot be backed up');
      }
      if ((task['materials'] as List? ?? const []).any((id) => !docs.containsKey(id))) {
        throw StateError('Task uses material outside backup scope');
      }
    }
    for (final id in (snapshot['chats'] as Map).keys.cast<String>()) {
      final row = _require(_entries, 'chats', id);
      if ((row['turns'] as List? ?? const []).whereType<Map>().any(
        (t) => t['task'] != null && !tasks.containsKey(t['task']),
      ))
        throw StateError('History outside backup scope');
    }
    return snapshot;
  }

  /// Remove local records only after a caller has obtained a verified export
  /// and explicit confirmation. Never delete a file or an engine session.
  Future<void> removeProjectRecords(String id, {required String confirmedFingerprint}) => _change((s) {
    final plan = _removalPlan(s, id);
    if (plan.blocked || plan.fingerprint != confirmedFingerprint) throw StateError('Removal scope changed or blocked');
    final chats = _table(s, 'chats');
    final members = chats.entries.where((e) => (e.value as Map)['project'] == id).map((e) => e.key).toSet();
    for (final key in ['materials', 'artifacts', 'tasks']) {
      _table(s, key).removeWhere((_, value) => (value as Map)['project'] == id || members.contains(value['chat']));
    }
    chats.removeWhere((key, _) => members.contains(key));
    if (members.contains(s['lastOpenedChat'])) s.remove('lastOpenedChat');
    _table(s, 'projects').remove(id);
  });

  Future<void> renameEntry(String id, {required bool project, required String title}) => _change((s) {
    _require(s, project ? 'projects' : 'chats', id)['title'] = _title(title);
  });

  Future<String> createProject(String title) => _change((s) {
    final id = _id();
    _table(s, 'projects')[id] = {'title': _title(title)};
    return id;
  });

  Future<String> createChat(String title, {String? project}) => _change((s) {
    if (_archivedProject(s, project)) throw StateError('Project is archived');
    final id = _id();
    _table(s, 'chats')[id] = {'title': _title(title), 'project': project};
    return id;
  });

  Future<String> importPreview(Map legacy) => _change((s) {
    final imported = s['legacyChat'] as String?;
    if (imported != null) return imported;
    final id = _id();
    final saved = legacy['turns'] ?? const [];
    final session = legacy['session'];
    if (saved is! List || (session != null && session is! String)) {
      throw const FormatException('Unreadable preview journal');
    }
    _table(s, 'chats')[id] = {
      'title': saved.isEmpty ? '新对话' : '原预览对话',
      'project': null,
      'engineId': session,
      'legacyCwd': true,
      'turns': jsonDecode(jsonEncode(saved)),
    };
    s['legacyChat'] = id;
    return id;
  });

  Future<void> appendTurn(String chat, Map<String, dynamic> turn) {
    final saved = _copy(turn);
    return _change((s) {
      final row = _require(s, 'chats', chat);
      (row.putIfAbsent('turns', () => <dynamic>[]) as List).add(saved);
    });
  }

  /// Commit the reply and execution receipt in the same transaction.
  Future<void> completeReply(String task, Map<String, dynamic> turn) {
    final saved = _copy(turn);
    if (saved['answer'] is! String || (saved['answer'] as String).trim().isEmpty) {
      throw ArgumentError('A complete reply is required');
    }
    return _change((s) {
      final run = _require(s, 'tasks', task);
      if (!{WorkState.running.name, WorkState.stopRequested.name}.contains(run['state'])) {
        throw StateError('No active task for this receipt');
      }
      final chat = _require(s, 'chats', run['chat'] as String);
      (chat.putIfAbsent('turns', () => <dynamic>[]) as List).add({...saved, 'task': task});
      final receipt = run['attachmentReceipt'] as Map?;
      if (receipt != null) {
        if (receipt['stage'] != 'attempted') throw StateError('Attachment transport was not attempted');
        receipt['stage'] = 'replyWithoutReadProof';
      }
      run['state'] = WorkState.succeeded.name;
      run['evidence'] = 'AGY returned a complete ACP reply';
    });
  }

  Future<String> saveReplyAsArtifact({
    required String task,
    required String chat,
    required String name,
    String? basedOn,
  }) => _change((s) {
    final run = _require(s, 'tasks', task);
    final owner = _require(s, 'chats', chat);
    if (_archivedChat(s, chat)) throw StateError('Conversation is archived');
    if (run['chat'] != chat || run['state'] != WorkState.succeeded.name) {
      throw StateError('No successful reply in the selected conversation');
    }
    // Never promote a reply into a project that was not part of its task scope.
    if (owner['project'] != run['project']) throw StateError('Conversation moved after execution');
    final reply =
        (owner['turns'] as List? ?? const []).whereType<Map>().where((t) => t['task'] == task).single['answer']
            as String;
    if (basedOn != null) {
      final base = _require(s, 'artifacts', basedOn);
      if (base['text'] is! String || !_artifactVisible(base, chat, owner['project'])) {
        throw StateError('Base revision is outside the selected scope');
      }
    }
    final id = _id();
    _table(s, 'artifacts')[id] = {
      'task': task,
      'project': run['project'],
      'chat': chat,
      'name': _title(name),
      'sha256': sha256.convert(utf8.encode(reply)).toString(),
      'basedOn': basedOn,
      'text': reply,
    };
    return id;
  });

  static bool _artifactVisible(Map row, String chat, Object? project) =>
      row['project'] == null ? row['chat'] == chat : row['project'] == project;

  Map<String, Map<String, dynamic>> replyArtifacts(String chat) {
    final project = _require(_entries, 'chats', chat)['project'];
    return {
      for (final e in _table(_entries, 'artifacts').entries)
        if (e.value is Map<String, dynamic> &&
            _artifactVisible(e.value as Map, chat, project) &&
            (e.value as Map)['text'] is String)
          e.key: _copy(e.value as Map<String, dynamic>),
    };
  }

  String readReplyArtifact(String chat, String id) {
    final owner = _require(_entries, 'chats', chat);
    final row = _require(_entries, 'artifacts', id);
    if (!_artifactVisible(row, chat, owner['project'])) throw StateError('Artifact is outside the selected scope');
    final value = row['text'] as String?;
    if (value == null || sha256.convert(utf8.encode(value)).toString() != row['sha256']) {
      throw StateError('Artifact content missing or changed');
    }
    return value;
  }

  Future<void> reconcileColdStart() => _change((s) {
    for (final raw in _table(s, 'tasks').values) {
      final task = raw as Map<String, dynamic>;
      if (task['state'] == WorkState.queued.name) {
        task['state'] = WorkState.withdrawn.name;
        task['evidence'] = 'Not dispatched; reopening does not replay queued work';
      } else if (task['state'] == WorkState.running.name || task['state'] == WorkState.stopRequested.name) {
        task['state'] = WorkState.unknown.name;
        task['evidence'] = 'Reopened without a terminal engine receipt';
      }
    }
  });

  Future<void> moveChat(String chat, String? project) => _change((s) {
    if (_archivedChat(s, chat) || _archivedProject(s, project)) throw StateError('Restore archived destination first');
    _require(s, 'chats', chat)['project'] = project;
  });

  /// No silent session replacement or reuse across app chats.
  Future<void> bindSession(String chat, String engineId) => _change((s) {
    if (engineId.trim().isEmpty) throw ArgumentError('Missing engine identity');
    final current = _require(s, 'chats', chat);
    if (current['engineId'] != null && current['engineId'] != engineId) {
      throw StateError('Existing engine session cannot be silently replaced');
    }
    if (_table(s, 'chats').entries.any((e) => e.key != chat && (e.value as Map)['engineId'] == engineId)) {
      throw StateError('Engine session already belongs to another chat');
    }
    current['engineId'] = engineId;
  });

  /// Metadata for the exact bytes already verified by the importer. URLs alone
  /// are not material: an import adapter must obtain and hash bytes first.
  Future<String> addMaterial({
    required String name,
    required String sha256,
    required int size,
    required String source,
    String? project,
    String? chat,
  }) => _change((s) {
    if ((project == null) == (chat == null)) throw ArgumentError('Select one destination');
    if (_archivedProject(s, project) || (chat != null && _archivedChat(s, chat))) {
      throw StateError('Cannot modify archived material scope');
    }
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(sha256) || size < 0 || source.trim().isEmpty) {
      throw ArgumentError('Missing verified material provenance');
    }
    final id = _id();
    _table(s, 'materials')[id] = {
      'name': _title(name),
      'sha256': sha256,
      'size': size,
      'source': source,
      'project': project,
      'chat': chat,
    };
    return id;
  });

  static const maxMaterialBytes = 1024 * 1024;

  Future<String> importMaterial({
    required String name,
    required List<int> bytes,
    required String source,
    String? project,
    String? chat,
  }) async {
    if (bytes.isEmpty || bytes.length > maxMaterialBytes) {
      throw ArgumentError('Empty or oversized material');
    }
    // Save by digest, not by provider filename. Material bytes are never part
    // of the serialized task table or made available to the engine here.
    final copy = List<int>.of(bytes);
    final digest = sha256.convert(copy).toString();
    final directory = Directory('${_file.parent.path}/materials-v1');
    await directory.create(recursive: true);
    final f = File('${directory.path}/$digest.bin');
    final tmp = File('${directory.path}/${_id()}.tmp');
    try {
      await tmp.writeAsBytes(copy, flush: true);
      await tmp.rename(f.path);
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
    return addMaterial(name: name, sha256: digest, size: copy.length, source: source, project: project, chat: chat);
  }

  static const maxStagedBytes = 64 * 1024 * 1024;

  File _stageFile(String token) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(token)) throw ArgumentError('Invalid stage token');
    return File('${_file.parent.path}/material-stage/$token.ready');
  }

  Future<void> discardStagedMaterial(String token) async {
    final f = _stageFile(token);
    if (await FileSystemEntity.type(f.path, followLinks: false) == FileSystemEntityType.file) {
      try {
        await f.delete();
      } on PathNotFoundException {
        /* Already adopted. */
      }
    }
  }

  Future<void> removeExpiredStages({DateTime? now}) async {
    final root = Directory('${_file.parent.path}/material-stage');
    if (!await root.exists()) return;
    final cutoff = (now ?? DateTime.now()).subtract(const Duration(days: 1));
    await for (final entry in root.list(followLinks: false)) {
      final name = entry.uri.pathSegments.last;
      if (entry is! File || !RegExp(r'^[a-f0-9]{32}\.(part|ready)$').hasMatch(name)) continue;
      try {
        if ((await entry.lastModified()).isBefore(cutoff)) await entry.delete();
      } on FileSystemException {
        // Another operation already moved it, or cleanup can wait.
      }
    }
  }

  Future<String> importStagedMaterial({
    required String token,
    required int size,
    required String name,
    required String source,
    String? project,
    String? chat,
  }) async {
    if ((project == null) == (chat == null)) throw ArgumentError('Select one destination');
    if (chat != null) _require(_entries, 'chats', chat);
    if (project != null) _require(_entries, 'projects', project);
    _title(name);
    if (source.trim().isEmpty) throw ArgumentError('Missing file provenance');
    final staged = _stageFile(token);
    if (size < 1 ||
        size > maxStagedBytes ||
        await FileSystemEntity.type(staged.path, followLinks: false) != FileSystemEntityType.file ||
        await staged.length() != size) {
      throw StateError('Staged file missing or does not match length');
    }
    var actual = 0;
    final data = staged.openRead(0, size + 1).map((part) {
      actual += part.length;
      if (actual > size) throw StateError('File grew during import');
      return part;
    });
    final digest = (await sha256.bind(data).single).toString();
    if (actual != size || await staged.length() != size) throw StateError('File changed during import');
    final directory = Directory('${_file.parent.path}/materials-v1');
    await directory.create(recursive: true);
    await staged.rename('${directory.path}/$digest.bin');
    return addMaterial(name: name, sha256: digest, size: size, source: source, project: project, chat: chat);
  }

  bool _materialVisible(Map row, String chat, Object? project) =>
      row['chat'] == chat || (project != null && row['project'] == project);

  Map<String, Map<String, dynamic>> materialsForChat(String chat) {
    final owner = _require(_entries, 'chats', chat);
    return {
      for (final entry in _table(_entries, 'materials').entries)
        if (_materialVisible(entry.value as Map, chat, owner['project']))
          entry.key: _copy(entry.value as Map<String, dynamic>),
    };
  }

  Map<String, dynamic> materialExportInfo(String chat, String id) {
    final owner = _require(_entries, 'chats', chat);
    final row = _require(_entries, 'materials', id);
    if (!_materialVisible(row, chat, owner['project'])) {
      throw StateError('Material outside selected scope');
    }
    return _validatedMaterialInfo(row);
  }

  bool _projectOwnsMaterial(String project, Map row) {
    if (row['project'] == project) return true;
    final chat = row['chat'];
    final owner = chat is String ? _table(_entries, 'chats')[chat] : null;
    return owner is Map && owner['project'] == project;
  }

  Map<String, Map<String, dynamic>> projectMaterials(String project) {
    _require(_entries, 'projects', project);
    return {
      for (final e in _table(_entries, 'materials').entries)
        if (_projectOwnsMaterial(project, e.value as Map)) e.key: _copy(e.value as Map<String, dynamic>),
    };
  }

  static Map<String, dynamic>? _receiptForBackup(Object? raw, Map materials, List selected, Object? owner) {
    if (raw is! Map || !{'localOnly', 'attempted', 'requestError', 'replyWithoutReadProof'}.contains(raw['stage']))
      return null;
    String? find(String label, String digest, {Object? size, Object? key}) {
      final hits = selected
          .where((id) {
            final material = materials[id];
            return id is String &&
                (key == null || id == key) &&
                material is Map &&
                (material['chat'] == null || material['chat'] == owner) &&
                material['name'] == raw[label] &&
                material['sha256'] == raw[digest] &&
                (size == null || size == material['size']);
          })
          .cast<String>()
          .toList();
      return hits.length == 1 ? hits.single : null;
    }

    final size = raw['size'];
    if (size is! int || size < 1 || size > 16384) return null;
    final payload = find('name', 'sha256', size: size, key: raw['payloadMaterial']);
    final hasSource = raw.containsKey('originalName') || raw.containsKey('originalSha256');
    final source = hasSource ? find('originalName', 'originalSha256', key: raw['sourceMaterial']) : null;
    if (payload == null || (hasSource && (source == null || source == payload))) return null;
    return {
      'payloadMaterial': payload,
      'name': raw['name'],
      'sha256': raw['sha256'],
      'size': size,
      'stage': raw['stage'],
      if (source != null) ...{
        'sourceMaterial': source,
        'originalName': raw['originalName'],
        'originalSha256': raw['originalSha256'],
      },
    };
  }

  Map<String, dynamic> projectBackupManifest(String id) {
    final project = _require(_entries, 'projects', id);
    final members = _table(_entries, 'chats').entries.where((row) => (row.value as Map)['project'] == id).toList();
    final memberIds = members.map((e) => e.key).toSet();
    final material = projectMaterials(id);
    final artifacts = _table(_entries, 'artifacts').entries.where((e) => (e.value as Map)['project'] == id).toList();
    final artifactIds = artifacts.map((e) => e.key).toSet();
    final tasks = _table(_entries, 'tasks').entries.where((e) {
      final row = e.value as Map;
      return row['project'] == id && memberIds.contains(row['chat']);
    }).toList();
    final taskIds = tasks.map((e) => e.key).toSet();
    final taskReceipts = {
      for (final e in tasks)
        e.key: _receiptForBackup(
          (e.value as Map)['attachmentReceipt'],
          material,
          ((e.value as Map)['materials'] as List? ?? const []).where(material.containsKey).toList(),
          (e.value as Map)['chat'],
        ),
    };
    if (_projectRemoval(_entries, id).active != 0) throw StateError('Project has an active task');
    return {
      'format': 'agy-pocket-project-v1',
      'title': project['title'],
      if (project['briefs'] != null) 'briefs': _readBriefs(project['briefs']),
      'materials': {
        for (final e in material.entries)
          e.key: {
            'name': e.value['name'],
            'size': e.value['size'],
            'sha256': e.value['sha256'],
            if (memberIds.contains(e.value['chat'])) 'chat': e.value['chat'],
            'entry': "files/${e.value['sha256']}.bin",
          },
      },
      'chats': {
        for (final e in members)
          e.key: {
            'title': (e.value as Map)['title'],
            'turns': [
              for (final t in ((e.value as Map)['turns'] as List? ?? const []).whereType<Map>())
                if (t['task'] == null || taskIds.contains(t['task']))
                  {
                    'ask': t['ask'],
                    'answer': t['answer'],
                    'file': t['file'],
                    if (t['bytes'] is int) 'bytes': t['bytes'],
                    if (taskIds.contains(t['task'])) 'task': t['task'],
                  },
            ],
          },
      },
      'tasks': {
        for (final e in tasks)
          e.key: {
            'chat': (e.value as Map)['chat'],
            'question': (e.value as Map)['question'],
            'state': (e.value as Map)['state'],
            'materials': ((e.value as Map)['materials'] as List? ?? const []).where(material.containsKey).toList(),
            if (taskReceipts[e.key] != null) 'attachmentReceipt': taskReceipts[e.key],
          },
      },
      'artifacts': {
        for (final e in artifacts)
          e.key: {
            'name': (e.value as Map)['name'],
            'text': (e.value as Map)['text'],
            'sha256': (e.value as Map)['sha256'],
            if (taskIds.contains((e.value as Map)['task']) && (e.value as Map)['text'] is String)
              'task': (e.value as Map)['task'],
            if (artifactIds.contains((e.value as Map)['basedOn'])) 'basedOn': (e.value as Map)['basedOn'],
          },
      },
    };
  }

  /// Restores verified project metadata as a fresh local copy. Material blobs
  /// must already be staged under the content digest and match this manifest.
  /// No original IDs, account, credentials, or runnable engine session restored.
  Future<String> restoreProjectCopy(Map<String, dynamic> manifest) async {
    final copy = _copy(manifest);
    if (copy['format'] != 'agy-pocket-project-v1') throw const FormatException('Unknown project backup');
    Map<String, dynamic> rows(String key) {
      final value = copy[key];
      if (value is! Map<String, dynamic> || value.length > 2048) {
        throw const FormatException('Invalid backup index');
      }
      return value;
    }

    final oldChats = rows('chats'), oldMaterials = rows('materials');
    final oldTasks = rows('tasks'), oldArtifacts = rows('artifacts');
    String field(Map row, String key) {
      final value = row[key];
      if (value is! String) throw const FormatException('Invalid backup field');
      return value;
    }

    Map row(Object? value) {
      if (value is! Map) throw const FormatException('Invalid backup record');
      return value;
    }

    final title = _title(field(copy, 'title'));
    final sizes = <String, int>{};
    for (final material in oldMaterials.values.map(row)) {
      final digest = field(material, 'sha256');
      final n = material['size'];
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
          n is! int ||
          n < 1 ||
          n > maxStagedBytes ||
          (sizes.containsKey(digest) && sizes[digest] != n)) {
        throw const FormatException('Invalid document digest or size');
      }
      sizes[digest] = n;
    }
    for (final entry in sizes.entries) {
      final blob = File('${_file.parent.path}/materials-v1/${entry.key}.bin');
      if (await FileSystemEntity.type(blob.path, followLinks: false) != FileSystemEntityType.file ||
          await blob.length() != entry.value ||
          (await sha256.bind(blob.openRead(0, entry.value + 1)).single).toString() != entry.key) {
        throw const FormatException('Missing or changed backup document');
      }
    }

    return _change((s) {
      Map<String, String> remap(Map<String, dynamic> from) => {for (final id in from.keys) id: _id()};
      final project = _id();
      final chats = remap(oldChats),
          materials = remap(oldMaterials),
          tasks = remap(oldTasks),
          artifacts = remap(oldArtifacts);
      String link(Map<String, String> index, Object? id) =>
          index[id] ?? (throw const FormatException('Backup reference outside project'));
      final projects = _table(s, 'projects');
      final used = projects.values.whereType<Map>().map((p) => p['title']).toSet();
      for (var n = 1; ; n++) {
        final prefix = n == 1 ? '恢复副本 · ' : '恢复副本 $n · ';
        // Preserve the leading distinction on narrow screens and keep UTF-16
        // length within the same limit as user-created projects.
        final room = 160 - prefix.length;
        final base = StringBuffer();
        for (final rune in title.runes) {
          final char = String.fromCharCode(rune);
          if (base.length + char.length > room) break;
          base.write(char);
        }
        final candidate = '$prefix${base.toString().trimRight()}';
        if (used.contains(candidate)) continue;
        projects[project] = {'title': candidate, if (copy['briefs'] != null) 'briefs': _readBriefs(copy['briefs'])};
        break;
      }
      for (final item in oldMaterials.entries) {
        final m = row(item.value);
        final chat = m['chat'] == null ? null : link(chats, m['chat']);
        _table(s, 'materials')[materials[item.key]!] = {
          'name': _title(field(m, 'name')),
          'sha256': field(m, 'sha256'),
          'size': m['size'],
          'source': '项目备份',
          'project': chat == null ? project : null,
          'chat': chat,
        };
      }
      for (final item in oldTasks.entries) {
        final t = row(item.value);
        final state = WorkState.values.byName(field(t, 'state'));
        if (_activeTask(t)) throw const FormatException('Backup includes a live task');
        final selected = t['materials'];
        if (selected is! List) throw const FormatException('Missing task material list');
        final receipt = _receiptForBackup(t['attachmentReceipt'], oldMaterials, selected, t['chat']);
        if (t['attachmentReceipt'] != null &&
            (receipt == null || (receipt['stage'] == 'replyWithoutReadProof' && state != WorkState.succeeded))) {
          throw const FormatException('Invalid archived attachment receipt');
        }
        _table(s, 'tasks')[tasks[item.key]!] = {
          'project': project,
          'chat': link(chats, t['chat']),
          'question': _title(field(t, 'question')),
          'state': state.name,
          'materials': [for (final m in selected) link(materials, m)],
          if (receipt != null)
            'attachmentReceipt': {
              ...receipt,
              'payloadMaterial': link(materials, receipt['payloadMaterial']),
              if (receipt['sourceMaterial'] != null) 'sourceMaterial': link(materials, receipt['sourceMaterial']),
              'imported': true,
            },
        };
      }
      for (final item in oldChats.entries) {
        final c = row(item.value);
        final turns = c['turns'];
        if (turns is! List) throw const FormatException('Invalid conversation history');
        _table(s, 'chats')[chats[item.key]!] = {
          'project': project,
          'title': _title(field(c, 'title')),
          'turns': [
            for (final t in turns.map(row))
              {
                'ask': field(t, 'ask'),
                'answer': field(t, 'answer'),
                'file': t['file'] == null ? null : field(t, 'file'),
                'bytes': t['bytes'] is int && (t['bytes'] as int) >= 0 && (t['bytes'] as int) <= maxStagedBytes
                    ? t['bytes']
                    : 0,
                if (t['task'] != null) 'task': link(tasks, t['task']),
              },
          ],
        };
      }
      for (final item in oldArtifacts.entries) {
        final a = row(item.value);
        final digest = field(a, 'sha256');
        final result = a['text'];
        if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
            (result != null && (result is! String || sha256.convert(utf8.encode(result)).toString() != digest))) {
          throw const FormatException('Backup artifact integrity failure');
        }
        final sourceTask = a['task'];
        String? sourceChat;
        if (sourceTask != null) {
          final source = row(oldTasks[sourceTask]);
          final conversation = row(oldChats[source['chat']]);
          final records = conversation['turns'];
          if (source['state'] != WorkState.succeeded.name ||
              result is! String ||
              records is! List ||
              !records.whereType<Map>().any((t) => t['task'] == sourceTask && t['answer'] == result)) {
            throw const FormatException('Artifact task provenance did not match');
          }
          sourceChat = link(chats, source['chat']);
        }
        _table(s, 'artifacts')[artifacts[item.key]!] = {
          if (sourceTask != null) 'task': link(tasks, sourceTask),
          if (sourceChat != null) 'chat': sourceChat,
          'project': project,
          'name': _title(field(a, 'name')),
          'text': result,
          'sha256': digest,
          'basedOn': a['basedOn'] == null ? null : link(artifacts, a['basedOn']),
        };
      }
      return project;
    });
  }

  Directory get backupRoot => Directory(_file.parent.path);

  Map<String, dynamic> projectMaterialExportInfo(String project, String id) {
    _require(_entries, 'projects', project);
    final row = _require(_entries, 'materials', id);
    if (!_projectOwnsMaterial(project, row)) {
      throw StateError('Material outside selected project');
    }
    return _validatedMaterialInfo(row);
  }

  Map<String, dynamic> _validatedMaterialInfo(Map<String, dynamic> row) {
    final digest = row['sha256'] as String;
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) throw StateError('Invalid digest');
    final size = row['size'] as int;
    if (size < 1 || size > maxStagedBytes) throw StateError('Invalid material size');
    return _copy(row);
  }

  Future<List<int>> readMaterial(String chat, String id, {int limit = maxMaterialBytes}) async {
    final row = materialExportInfo(chat, id);
    final digest = row['sha256'] as String;
    final size = row['size'] as int;
    if (size > limit || limit > maxMaterialBytes) throw StateError('Material exceeds in-memory read limit');
    final file = File('${_file.parent.path}/materials-v1/$digest.bin');
    if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file ||
        await file.length() != size) {
      throw StateError('Material is missing or changed');
    }
    final data = await file.openRead(0, size + 1).fold<List<int>>(<int>[], (out, chunk) => out..addAll(chunk));
    if (data.length != size ||
        sha256.convert(data).toString() != digest ||
        !_materialVisible(row, chat, _require(_entries, 'chats', chat)['project'])) {
      throw StateError('Material changed or no longer belongs to the selected scope');
    }
    return data;
  }

  Future<String> enqueue({
    required String chat,
    required String question,
    required List<String> selected,
    String? payloadMaterial,
    String? sourceMaterial,
  }) {
    final inputs = List<String>.of(selected);
    return _change((s) {
      if (_archivedChat(s, chat)) throw StateError('Conversation is archived');
      final project = _require(s, 'chats', chat)['project'];
      final refs = <String>[];
      for (final id in inputs.toSet()) {
        final m = _require(s, 'materials', id);
        final own = m['chat'] == chat;
        final shared = project != null && m['project'] == project;
        if (!own && !shared) throw StateError('Material outside selected scope');
        refs.add(id);
      }
      final id = _id();

      final payload = payloadMaterial == null ? null : _require(s, 'materials', payloadMaterial);
      final source = sourceMaterial == null ? null : _require(s, 'materials', sourceMaterial);
      if ((sourceMaterial != null &&
              (payloadMaterial == null || sourceMaterial == payloadMaterial || !refs.contains(sourceMaterial))) ||
          (payloadMaterial != null && !refs.contains(payloadMaterial))) {
        throw StateError('Attachment evidence outside selected scope');
      }

      _table(s, 'tasks')[id] = {
        'chat': chat,
        'project': project,
        'question': _title(question),
        'materials': refs,
        if (payload != null)
          'attachmentReceipt': {
            'payloadMaterial': payloadMaterial,
            if (sourceMaterial != null) 'sourceMaterial': sourceMaterial,
            'name': payload['name'],
            'sha256': payload['sha256'],
            'size': payload['size'],
            'stage': 'localOnly',
            if (source != null) 'originalName': source['name'],
            if (source != null) 'originalSha256': source['sha256'],
          },
        'state': WorkState.queued.name,
      };
      return id;
    });
  }

  /// Records only transport evidence. No model text can attest that a file was read.
  Future<void> markAttachmentAttempt(String task) => _change((s) {
    final row = _require(s, 'tasks', task);
    final receipt = row['attachmentReceipt'] as Map?;
    if (row['state'] != WorkState.running.name || receipt == null || receipt['stage'] != 'localOnly') {
      throw StateError('Attachment is not ready for a transport attempt');
    }
    receipt['stage'] = 'attempted';
  });

  Future<void> markAttachmentRequestError(String task) => _change((s) {
    final receipt = _require(s, 'tasks', task)['attachmentReceipt'] as Map?;
    if (receipt?['stage'] == 'attempted') receipt!['stage'] = 'requestError';
  });

  Future<void> transition(String id, WorkState next, {String? evidence}) => _change((s) {
    final task = _require(s, 'tasks', id);
    final current = WorkState.values.byName(task['state'] as String);
    final allowed = switch (current) {
      WorkState.queued => {WorkState.running, WorkState.withdrawn},
      WorkState.running => {
        WorkState.stopRequested,
        WorkState.succeeded,
        WorkState.failed,
        WorkState.interrupted,
        WorkState.unknown,
      },
      WorkState.stopRequested => {
        WorkState.stopped,
        WorkState.succeeded,
        WorkState.failed,
        WorkState.interrupted,
        WorkState.unknown,
      },
      WorkState.unknown => {WorkState.stopped, WorkState.succeeded, WorkState.failed, WorkState.interrupted},
      _ => <WorkState>{},
    };
    if (!allowed.contains(next)) throw StateError('Invalid transition $current → $next');
    if ({WorkState.stopped, WorkState.succeeded, WorkState.failed, WorkState.interrupted}.contains(next) &&
        (evidence == null || evidence.trim().isEmpty)) {
      throw StateError('Terminal state requires an execution receipt');
    }
    task['state'] = next.name;
    if (evidence != null) task['evidence'] = evidence;
  });

  Future<String> recordArtifact({
    required String task,
    required String name,
    required String sha256,
    String? basedOn,
  }) => _change((s) {
    final run = _require(s, 'tasks', task);
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(sha256)) throw ArgumentError('Missing result digest');
    if (basedOn != null) {
      final prior = _require(s, 'artifacts', basedOn);
      if (prior['project'] != run['project'] || (run['project'] == null && prior['chat'] != run['chat'])) {
        throw StateError('Base revision belongs to another scope');
      }
    }
    final id = _id();
    _table(s, 'artifacts')[id] = {
      'task': task,
      'project': run['project'],
      'chat': run['chat'],
      'name': _title(name),
      'sha256': sha256,
      'basedOn': basedOn,
    };
    return id;
  });
}
