import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/agy_pocket/backend.dart';
import '../../state/agy_pocket/bridge.dart';
import '../../state/agy_pocket/project_backup.dart';
import '../../state/agy_pocket/workbench.dart';
import '../../state/agy_pocket/xlsx_excerpt.dart';
import '../../state/attachments.dart';
import 'chat_screen.dart';
import 'composer.dart';
import 'widgets/assistant_message.dart';
import 'widgets/user_bubble.dart';

Future<({String title, int chats, int materials})> _inspectRestore(String path) async {
  final data = await verifyProjectBackup(File(path));
  final title = (data['title'] as String).replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
  return (
    title: String.fromCharCodes(title.runes.take(120)),
    chats: (data['chats'] as Map).length,
    materials: (data['materials'] as Map).length,
  );
}

Future<Map<String, dynamic>> _prepareRestore(({String path, String root}) spec) =>
    stageProjectRestore(File(spec.path), Directory(spec.root));

final class _ConversationView {
  final input = TextEditingController();
  Process? process;
  DraftAttachment? file;
  String? materialId;
  String? excerptSource;
  String? job;
  bool busy = false, stopped = false;
  int attachmentRevision = 0;
  String pending = '', partial = '', notice = '';
}

class AgyPocketChatState extends ConsumerState<ChatScreen> {
  final _views = <String?, _ConversationView>{};
  _ConversationView get _view => _views.putIfAbsent(_chat, _ConversationView.new);
  PocketBackend? _backend;
  Workbench? _board;
  String? _chat;
  bool _login = false, _shareWaiting = false, _shareBusy = false, _backupBusy = false;
  bool _outputBusy = false;
  static const _platform = MethodChannel('dsh/app');
  set _notice(String value) => _view.notice = value;
  List<PocketTurn> get _turns {
    final row = _records('chats')[_chat] as Map?;
    return [
      for (final t in row?['turns'] as List? ?? const [])
        (ask: t['ask'] as String, file: t['file'] as String?, bytes: t['bytes'] as int, answer: t['answer'] as String),
    ];
  }

  @override
  void initState() {
    super.initState();
    _platform.setMethodCallHandler((call) async {
      if (call.method == 'agySharedDocumentChanged') await _refreshShare();
    });
    unawaited(_restore());
    unawaited(_refreshShare());
  }

  Map<String, dynamic> _records(String key) => _board?.snapshot[key] as Map<String, dynamic>? ?? const {};

  bool get _locked => _login;
  bool get _archived => _chat != null && (_board?.isChatArchived(_chat!) ?? false);
  bool _projectArchived(Object? metadata) => (metadata as Map?)?['archived'] == true;

  Future<void> _archiveEntry(String id, {required bool project, required bool archived}) async {
    final board = _board;
    if (board == null || _locked) return;
    if (archived) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(project ? '归档项目？' : '归档对话？'),
          content: Text(project ? '项目和其中的对话会从工作区收起。资料和成果不删除，可在「归档」恢复。' : '对话会从最近和项目中收起。资料、历史和附件不删除，可恢复。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('归档')),
          ],
        ),
      );
      if (!mounted || ok != true) return;
    }
    try {
      final members = _records('chats').entries.where((e) => project ? (e.value as Map)['project'] == id : e.key == id);
      if (archived && members.any((e) => _views[e.key]?.busy == true)) throw StateError('Active task');
      if (project) {
        await board.archiveProject(id, archived: archived);
      } else {
        await board.archiveChat(id, archived: archived);
      }
      if (mounted) setState(() => _notice = archived ? '已归档，未删除任何文件。' : '已恢复。');
    } catch (_) {
      if (mounted) setState(() => _notice = archived ? '归档未完成。请先结束正在处理的任务。' : '恢复未完成。请先恢复所属项目。');
    }
  }

  Future<void> _exportProjectBackup(String project) async {
    final board = _board;
    if (board == null || _backupBusy || _locked) return;
    final root = board.backupRoot.path;
    BackupStage? stage;
    setState(() => _backupBusy = true);
    try {
      final manifest = board.projectBackupManifest(project);
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('导出这个项目？'),
          content: Text(
            'ZIP 含「${manifest['title']}」的项目底稿、项目内对话、资料原件、任务记录和成果文本。'
            '不含账号、其他项目或 AGY 会话文件。可用文件管理器查看，也可在 Pocket 恢复为新项目。',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('选择保存位置')),
          ],
        ),
      );
      if (!mounted || ok != true) return;
      final prepared = await compute<BackupSpec, BackupStage>(stageProjectBackup, (root: root, manifest: manifest));
      stage = prepared;
      if (!mounted || _locked) return;
      if (jsonEncode(board.projectBackupManifest(project)) != jsonEncode(manifest)) {
        throw StateError('Project changed during export');
      }
      final pushed = await _platform.invokeMethod<bool>('agyExportProjectBackup', {
        'token': prepared.token,
        'digest': prepared.digest,
        'size': prepared.size,
      });
      if (mounted && pushed == true) setState(() => _notice = '项目 ZIP 已保存，原数据未改动。');
    } catch (_) {
      if (mounted) setState(() => _notice = '未完成项目导出。请确认没有运行中的任务、文件齐全且不超过 128 MiB，再重试；原数据未改动。');
    } finally {
      if (mounted) setState(() => _backupBusy = false);
      if (stage != null) {
        try {
          await discardProjectBackup(root, stage.token);
        } on FileSystemException {
          /* Startup cleanup retries. */
        }
      }
    }
  }

  Future<void> _restoreProjectFromZip() async {
    final board = _board;
    if (board == null || _backupBusy || _locked) return;
    String? token;
    setState(() => _backupBusy = true);
    try {
      final picked = await _platform.invokeMapMethod<String, Object>('agyPickProjectBackup');
      if (picked == null) return;
      final chosen = picked['token'];
      if (chosen is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(chosen)) {
        throw const FormatException();
      }
      token = chosen;
      if (!mounted) return;
      final root = board.backupRoot.path;
      final path = '$root/material-stage/$chosen.ready';
      final data = await compute(_inspectRestore, path);
      if (!mounted || _locked) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('恢复为新项目？'),
          content: Text(
            '「${data.title}」包含 ${data.chats} 条对话和 ${data.materials} 份资料。'
            '只恢复本地历史和资料，不覆盖现有项目，不接回原 AGY 会话；下次发送会新开 AGY 会话。',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('恢复新项目')),
          ],
        ),
      );
      if (!mounted || ok != true || _locked) return;
      final manifest = await compute(_prepareRestore, (path: path, root: root));
      if (!mounted) return;
      final project = await board.restoreProjectCopy(manifest);
      if (!mounted) return;
      final next = _records('chats').entries
          .where((e) => (e.value as Map)['project'] == project && !board.isChatArchived(e.key))
          .firstOrNull;
      setState(() {
        if (next != null && _canSwitch()) _display(next.key);
      });
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已恢复为新项目，原项目未改动。')));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('无法恢复。请选择未损坏、最大 128 MiB 的 Pocket 项目 ZIP。原项目未改动。')));
    } finally {
      await _discardStage(board, token);
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  Future<void> _exportProjectMaterial(String project, String id) async {
    try {
      final info = _board!.projectMaterialExportInfo(project, id);
      await _saveMaterialCopy(info);
    } catch (_) {
      if (mounted) setState(() => _notice = '未能导出项目资料，原件未改动。');
    }
  }

  Future<void> _showProjectMaterials(String project) async {
    final board = _board;
    if (board == null || !mounted) return;
    final entries = board.projectMaterials(project).entries.toList();
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView.builder(
          itemCount: entries.length + 1,
          itemBuilder: (_, index) {
            if (index == 0) {
              return ListTile(
                title: const Text('项目资料'),
                subtitle: Text(entries.isEmpty ? '没有已导入的资料。' : '选择文件保存原件副本，不发送给 AGY。'),
              );
            }
            final entry = entries[index - 1];
            final name = entry.value['name'] as String;
            return ListTile(
              leading: const Icon(Icons.save_alt),
              title: Text(name),
              subtitle: Text("${entry.value['chat'] == null ? '项目共享' : '项目内对话'} · ${entry.value['size']} 字节"),
              onTap: () {
                Navigator.pop(ctx);
                unawaited(_exportProjectMaterial(project, entry.key));
              },
            );
          },
        ),
      ),
    );
  }

  Future<void> _projectRemoval(String id) async {
    final board = _board;
    if (board == null || _locked || _backupBusy) return;
    setState(() => _backupBusy = true);
    final root = board.backupRoot.path;
    BackupStage? staged;
    void notice(String message) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }

    try {
      final scope = board.projectRemovalInfo(id);
      final plan = board.projectRecordRemovalPlan(id);
      final empty =
          scope.chats == 0 &&
          scope.materials == 0 &&
          scope.artifacts == 0 &&
          scope.tasks == 0 &&
          board.projectBriefs(id).isEmpty;
      if (plan.blocked) {
        notice('项目保持归档。请先结束未完成的任务；跨项目关联的记录不能在此移除。');
        return;
      }
      Future<bool> confirm(String title, String detail, String action) async =>
          await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(title),
              content: Text(detail),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(action)),
              ],
            ),
          ) ==
          true;
      if (empty) {
        if (!await confirm('移除空项目？', '「${scope.title}」没有内容。只移除项目条目，不删除文件。', '移除') || !mounted || _locked) return;
        await board.removeEmptyProject(id);
      } else {
        final manifest = board.projectRemovalBackup(id);
        final detail =
            '「${scope.title}」的 ${scope.chats} 条对话、${scope.materials} 份资料条目、'
            '${scope.artifacts} 项成果和 ${scope.tasks} 条任务记录';
        if (!await confirm('先保存项目备份', '$detail 将从工作台移除。先保存可恢复的 ZIP，之后再确认移除。', '保存 ZIP') || !mounted || _locked) return;
        final prepared = await compute<BackupSpec, BackupStage>(stageProjectBackup, (root: root, manifest: manifest));
        staged = prepared;
        if (!mounted || _locked) return;
        final saved = await _platform.invokeMethod<bool>('agyExportProjectBackup', {
          'token': prepared.token,
          'digest': prepared.digest,
          'size': prepared.size,
        });
        if (!mounted || saved != true || _locked) return;
        if (board.projectRecordRemovalPlan(id) != plan) throw StateError('Project changed while saving backup');
        if (!await confirm(
              '移除项目记录？',
              '已保存并核验 ZIP。$detail 将被移除。不会删除外部原件，也不会清理应用内文件字节或 AGY 会话。ZIP 只能恢复为新项目。',
              '移除项目记录',
            ) ||
            !mounted ||
            _locked)
          return;
        await board.removeProjectRecords(id, confirmedFingerprint: plan.fingerprint);
      }
      if (!mounted) return;
      setState(() {
        _focusAfterRemoval(board);
      });
      notice(empty ? '空项目已移除。' : '项目记录已移除。可从项目 ZIP 恢复为新项目。');
    } catch (_) {
      notice('未移除：项目内容已变化，或无法完整保存、核验备份。归档内容保持不变。');
    } finally {
      if (staged != null) {
        try {
          await discardProjectBackup(root, staged.token);
        } on FileSystemException {
          /* Startup cleanup retries. */
        }
      }
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  void _focusAfterRemoval(Workbench board) {
    if (_chat != null && !_records('chats').containsKey(_chat)) {
      final old = _views.remove(_chat);
      WidgetsBinding.instance.addPostFrameCallback((_) => old?.input.dispose());
      _display(board.activeChatOnReopen);
    }
  }

  Future<void> _renameEntry(String id, {required bool project}) async {
    final board = _board;
    if (board == null || _locked) return;
    final row = _records(project ? 'projects' : 'chats')[id] as Map?;
    if (row == null) return;
    var title = row['title'] as String;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(project ? '重命名项目' : '重命名对话'),
        content: TextFormField(
          initialValue: title,
          autofocus: true,
          maxLength: 80,
          onChanged: (value) => title = value,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, title.trim()), child: const Text('保存')),
        ],
      ),
    );
    if (!mounted || result == null || result.isEmpty || _locked) return;
    try {
      await board.renameEntry(id, project: project, title: result);
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) setState(() => _notice = '重命名失败，原名称未改变。');
    }
  }

  Future<void> _editProjectBrief(String project) async {
    final board = _board;
    if (board == null || _locked) return;
    final row = _records('projects')[project] as Map?;
    if (row == null) return;
    final versions = board.projectBriefs(project);
    final archived = row['archived'] == true;
    final newest = versions.length;
    var viewing = newest;
    final field = TextEditingController(text: newest == 0 ? '' : versions.last);
    try {
      final pick = await showDialog<({bool insert, String text})>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, redraw) {
            final selected = viewing == 0 ? null : versions[viewing - 1];
            final editable = viewing == newest && !archived;
            final belongs = (_records('chats')[_chat] as Map?)?['project'] == project;
            return AlertDialog(
              title: Text('项目底稿 · ' + (row['title'] as String)),
              scrollable: true,
              content: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('本项目的对话可以查阅底稿。加入草稿后仍要你亲自发送，不会自动交给 AGY。'),
                  if (newest > 0)
                    DropdownButton<int>(
                      value: viewing,
                      items: [
                        for (var i = newest; i > 0; i--)
                          DropdownMenuItem(value: i, child: Text('v$i' + (i == newest ? ' · 当前' : ' · 历史'))),
                      ],
                      onChanged: (n) {
                        if (n != null) redraw(() => viewing = n);
                      },
                    ),
                  if (editable)
                    TextField(
                      controller: field,
                      minLines: 4,
                      maxLines: 8,
                      decoration: const InputDecoration(labelText: '目标、已确认口径、待验证假设和分工'),
                    )
                  else
                    SelectableText(selected ?? '还没有底稿'),
                ],
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
                if (selected != null && belongs && !_archived && !_view.busy)
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, (insert: true, text: '【项目底稿 v$viewing】\n' + selected)),
                    child: const Text('加入对话草稿'),
                  ),
                if (editable)
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, (insert: false, text: field.text)),
                    child: const Text('保存新版本'),
                  ),
              ],
            );
          },
        ),
      );
      if (!mounted || pick == null || _locked) return;
      if (pick.insert) {
        if ((_records('chats')[_chat] as Map?)?['project'] != project || _archived || _view.busy) return;
        final draft = _view.input;
        final next = draft.text.isEmpty ? pick.text : draft.text + '\n\n' + pick.text;
        draft.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: next.length),
        );
        setState(() => _notice = '底稿已加入草稿，尚未发送。');
      } else {
        final n = await board.saveProjectBrief(project, pick.text, basedOn: newest);
        if (mounted) setState(() => _notice = '项目底稿 v$n 已保存。');
      }
    } catch (_) {
      if (mounted) setState(() => _notice = '未保存。请检查底稿不为空、不超过 4 KiB，或重新打开查看是否已有新版本。最多保留 30 版。');
    } finally {
      WidgetsBinding.instance.addPostFrameCallback((_) => field.dispose());
    }
  }

  Widget _archiveMenu(String id, {required bool project, required bool archived}) => PopupMenuButton<String>(
    enabled: !_locked,
    tooltip: project ? '项目操作' : '对话操作',
    onSelected: (value) {
      if (value == 'rename') {
        unawaited(_renameEntry(id, project: project));
      } else if (value == 'backup') {
        unawaited(_exportProjectBackup(id));
      } else if (value == 'brief') {
        unawaited(_editProjectBrief(id));
      } else if (value == 'materials') {
        unawaited(_showProjectMaterials(id));
      } else if (value == 'removal') {
        unawaited(_projectRemoval(id));
      } else {
        unawaited(_archiveEntry(id, project: project, archived: value == 'archive'));
      }
    },
    itemBuilder: (ctx) => [
      const PopupMenuItem(value: 'rename', child: Text('重命名')),
      PopupMenuItem(value: archived ? 'restore' : 'archive', child: Text(archived ? '恢复' : '归档')),
      if (project) const PopupMenuItem(value: 'backup', child: Text('导出项目 ZIP')),
      if (project) const PopupMenuItem(value: 'brief', child: Text('项目底稿')),
      if (project) const PopupMenuItem(value: 'materials', child: Text('项目资料与导出')),
      if (project && archived) const PopupMenuItem(value: 'removal', child: Text('移除项目…')),
    ],
  );
  void _display(String? id, {bool remember = true}) {
    _chat = id;
    final board = _board;
    if (remember && id != null && board != null) {
      unawaited(_rememberChat(board, id));
    }
  }

  Future<void> _rememberChat(Workbench board, String id) async {
    try {
      await board.rememberOpenedChat(id);
    } catch (_) {
      if (mounted && _chat == id) setState(() => _notice = '本次对话已打开，但未能记住位置。');
    }
  }

  Future<void> _restore() async {
    try {
      final b = await PocketBackend.load();
      final board = await Workbench.open(b.root);
      final chats = board.snapshot['chats'] as Map;
      final active = chats.isEmpty ? await board.importPreview(await b.restore()) : board.activeChatOnReopen;
      await board.reconcileColdStart();
      try {
        await board.removeExpiredStages();
        await removeExpiredBackups(board.backupRoot.path);
      } on FileSystemException {
        /* Keep the journal accessible. */
      }
      if (!mounted) return;
      setState(() {
        _backend = b;
        _board = board;
        _display(active, remember: false);
      });
    } catch (_) {
      if (mounted) setState(() => _notice = '无法打开本地项目；原记录未删除。');
    }
  }

  bool _canSwitch() => !_locked;

  Future<void> _newProject() async {
    if (_locked || _board == null) return;
    final field = TextEditingController();
    final title = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建项目'),
        content: TextField(controller: field, maxLength: 80),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, field.text.trim()), child: const Text('创建')),
        ],
      ),
    );
    field.dispose();
    if (title == null || title.isEmpty || !mounted) return;
    try {
      await _board!.createProject(title);
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) setState(() => _notice = '项目没有保存。');
    }
  }

  Future<void> _newChat(String? project) async {
    if (_board == null || !_canSwitch()) return;
    try {
      final id = await _board!.createChat('新对话 ${_records('chats').length + 1}', project: project);
      if (mounted) setState(() => _display(id));
    } catch (_) {
      if (mounted) setState(() => _notice = '新对话未创建。请确认项目没有归档。');
    }
  }

  Future<void> _moveChat() async {
    final id = _chat;
    if (_locked || id == null || _view.busy || _archived) return;
    final projects = _records('projects');
    final target = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('移入项目'),
        children: [
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, ''), child: const Text('移出项目')),
          for (final e in projects.entries.where((e) => !_projectArchived(e.value)))
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, e.key),
              child: Text((e.value as Map)['title'] as String),
            ),
        ],
      ),
    );
    if (target == null || !mounted || _locked || _views[id]?.busy == true) return;
    try {
      await _board!.moveChat(id, target.isEmpty ? null : target);
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) setState(() => _notice = '未能移动，原对话仍保留。');
    }
  }

  Widget _navigation({required bool inDrawer}) {
    final chats = _records('chats');
    final projects = _records('projects');
    Widget tile(MapEntry<String, dynamic> item) => ListTile(
      dense: true,
      enabled: !_locked,
      selected: item.key == _chat,
      trailing: _views[item.key]?.busy == true
          ? const Icon(Icons.pending_outlined, semanticLabel: '运行中')
          : _archiveMenu(item.key, project: false, archived: _board?.isChatArchived(item.key) ?? false),
      title: Text((item.value as Map)['title'] as String),
      onTap: () {
        if (_canSwitch()) setState(() => _display(item.key));
        if (inDrawer) Navigator.pop(context);
      },
    );
    return SafeArea(
      top: inDrawer,
      child: ListView(
        children: [
          ListTile(
            title: const Text('AGY 工作台'),
            trailing: IconButton(
              icon: const Icon(Icons.create_new_folder_outlined),
              onPressed: _locked ? null : _newProject,
              tooltip: '新建项目',
            ),
          ),
          for (final project in projects.entries.where((e) => !_projectArchived(e.value)))
            ExpansionTile(
              title: Text((project.value as Map)['title'] as String),
              trailing: _archiveMenu(project.key, project: true, archived: false),
              children: [
                ListTile(
                  leading: const Icon(Icons.add),
                  title: const Text('在此项目新建对话'),
                  onTap: _locked
                      ? null
                      : () {
                          if (inDrawer) Navigator.pop(context);
                          unawaited(_newChat(project.key));
                        },
                ),
                for (final chat in chats.entries.where(
                  (e) => (e.value as Map)['project'] == project.key && !(_board?.isChatArchived(e.key) ?? false),
                ))
                  tile(chat),
              ],
            ),
          ListTile(
            dense: true,
            leading: const Icon(Icons.restore_page_outlined),
            title: const Text('从项目 ZIP 恢复'),
            onTap: _locked || _backupBusy || _board == null
                ? null
                : () {
                    if (inDrawer) Navigator.pop(context);
                    unawaited(_restoreProjectFromZip());
                  },
          ),
          const Divider(),
          ListTile(
            title: const Text('最近'),
            trailing: IconButton(
              icon: const Icon(Icons.add),
              tooltip: '新建独立对话',
              onPressed: _locked
                  ? null
                  : () {
                      if (inDrawer) Navigator.pop(context);
                      unawaited(_newChat(null));
                    },
            ),
          ),
          for (final chat in chats.entries.toList().reversed.where((e) => !(_board?.isChatArchived(e.key) ?? false)))
            tile(chat),
          ExpansionTile(
            title: const Text('归档'),
            children: [
              for (final p in projects.entries.where((e) => _projectArchived(e.value)))
                ListTile(
                  title: Text((p.value as Map)['title'] as String),
                  subtitle: const Text('项目'),
                  trailing: _archiveMenu(p.key, project: true, archived: true),
                ),
              for (final c in chats.entries.where((e) => _board?.isChatArchived(e.key) ?? false)) tile(c),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _send() async {
    final view = _view;
    final b = _backend, file = view.file, board = _board, chat = _chat;
    if (view.busy || _locked || _archived || b == null || board == null || chat == null) return;
    final draft = view.input.text;
    final revision = view.attachmentRevision;
    final materialId = view.materialId, excerptSource = view.excerptSource;
    final ask = draft.trim();
    if (ask.isEmpty && file == null) return;
    if (file != null) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('把附件交给 AGY？'),
          content: Text(
            excerptSource == null
                ? '只发送你选中的「${file.name}」给你登录的 Google AGY。'
                : '只发送你已预览的表格文字摘录给 Google AGY，不发送 Excel 原件。',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('发送')),
          ],
        ),
      );
      if (ok != true ||
          !mounted ||
          view.busy ||
          _login ||
          view.attachmentRevision != revision ||
          view.input.text != draft)
        return;
    }
    if (_views.values.where((v) => v.busy).length >= 2) {
      setState(() => view.notice = '已有两条对话正在执行，草稿已保留。');
      return;
    }
    final question = ask.isEmpty ? '请阅读已选附件。' : ask;
    setState(() {
      view.busy = true;
      view.pending = question;
      view.partial = '';
      view.notice = '';
      view.stopped = false;
    });
    Acp? acp;
    StreamSubscription<List<int>>? drain;
    try {
      final selected = <String>[];
      if (file != null) {
        if (excerptSource != null) {
          board.materialExportInfo(chat, excerptSource);
          selected.add(excerptSource);
        }
        if (materialId != null) {
          final stored = await board.readMaterial(chat, materialId, limit: 16384);
          if (sha256.convert(stored) != sha256.convert(file.bytes)) throw StateError('资料校验失败');
          selected.add(materialId);
        } else {
          selected.add(
            await board.importMaterial(
              name: file.name,
              bytes: file.bytes,
              source: excerptSource == null ? 'Android document picker' : '本机 Excel 摘录',
              chat: chat,
            ),
          );
        }
      }
      final job = await board.enqueue(
        chat: chat,
        question: String.fromCharCodes(question.runes.take(100)),
        selected: selected,
        payloadMaterial: file == null ? null : selected.last,
        sourceMaterial: excerptSource,
      );
      view.job = job;
      if (view.stopped || !mounted) {
        await board.transition(job, WorkState.withdrawn);
        return;
      }
      await board.transition(job, WorkState.running);
      if (view.stopped || !mounted) throw StateError('已请求停止');
      final workspace = (_records('chats')[chat] as Map)['legacyCwd'] == true ? null : chat;
      final working = b.chatCwd(workspace);
      final child = await b.spawn(chat: workspace);
      if (!mounted || view.stopped) {
        child.kill();
        throw StateError('已请求停止');
      }
      view.process = child;
      drain = child.stderr.listen((_) {}); // Do not log account or conversation content.
      acp = Acp(child);
      await acp.start();
      if (view.stopped || !mounted) throw StateError('已请求停止');
      var id = (_records('chats')[chat] as Map)['engineId'] as String?;
      if (id == null) {
        id = await acp.create(working);
        await board.bindSession(chat, id);
      } else {
        await acp.load(id, working);
      }
      if (view.stopped || !mounted) throw StateError('已请求停止');
      if (file != null) {
        if (!acp.embeds) throw StateError('AGY did not advertise text attachment support');
        await board.markAttachmentAttempt(job);
        if (view.stopped || !mounted) throw StateError('已请求停止');
      }
      final answer = await acp.turn(
        id,
        question,
        attachment: file == null ? null : utf8.decode(file.bytes),
        attachmentName: file?.name,
        onText: (x) {
          if (mounted) setState(() => view.partial = x);
        },
      );
      if (view.stopped) throw StateError('停止');
      final item = (ask: question, file: file?.name, bytes: file?.size ?? 0, answer: answer);
      await board.completeReply(job, {'ask': item.ask, 'file': item.file, 'bytes': item.bytes, 'answer': item.answer});
      if (mounted)
        setState(() {
          if (view.input.text == draft) view.input.clear();
          if (view.attachmentRevision == revision) {
            view.file = null;
            view.materialId = null;
            view.excerptSource = null;
          }
        });
    } on AcpError catch (e) {
      final failedJob = view.job;
      if (file != null && failedJob != null && e.method == 'session/prompt') {
        await board.markAttachmentRequestError(failedJob);
      }
      await _markFailed(view, e.method);
      if (mounted)
        setState(
          () => view.notice = view.stopped
              ? '本地已请求停止，AGY 未确认；不完整回复未保存。'
              : e.code == -32000 && e.method == 'session/new'
              ? '请先点右上角登录 Google。'
              : e.method == 'session/load'
              ? '原会话未能接回。保留原记录，没有偷偷另开。'
              : 'AGY 未完成回复，草稿保留。',
        );
    } catch (_) {
      await _markFailed(view, null);
      if (mounted) setState(() => view.notice = view.stopped ? '本地已请求停止，AGY 未确认；不完整回复未保存。' : '未取得完整回复，输入和附件未清除。');
    } finally {
      try {
        await acp?.close().timeout(const Duration(seconds: 3));
        await drain?.cancel();
      } catch (_) {
        view.process?.kill(ProcessSignal.sigkill);
      }
      view.process = null;
      view.job = null;
      if (mounted)
        setState(() {
          view.pending = '';
          view.partial = '';
          view.busy = false;
        });
    }
  }

  Future<void> _markFailed(_ConversationView view, String? method) async {
    final board = _board, job = view.job;
    if (board == null || job == null) return;
    try {
      await board.transition(
        job,
        view.stopped || method == null ? WorkState.unknown : WorkState.failed,
        evidence: view.stopped
            ? 'Local cancellation requested; no AGY acknowledgement'
            : method == null
            ? 'No terminal ACP receipt'
            : 'ACP error responding to $method',
      );
    } on StateError {
      // A terminal state is immutable. Never silently rerun a turn.
    }
  }

  void _stop(_ConversationView view) {
    if (!view.busy || view.stopped) return;
    setState(() => view.stopped = true);
    final job = view.job;
    if (job != null) {
      unawaited(
        _board!.transition(job, WorkState.stopRequested).then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
    view.process?.kill();
  }

  Future<void> _authorize() async {
    if (_views.values.any((v) => v.busy) || _login || _backend == null) return;
    setState(() => _login = true);
    AgyLogin? tok;
    final field = TextEditingController();
    try {
      tok = await _backend!.auth();
      if (!mounted) return;
      final url = tok.url;
      final value = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Google AGY 授权'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextButton(
                onPressed: () async {
                  try {
                    final opened = await const MethodChannel('dsh/app')
                        .invokeMethod<bool>('agyOpenGoogleAuthorization', {'url': url.toString()});
                    if (opened == true) return;
                  } on PlatformException {
                    // Show the error without logging redirected URLs or codes.
                  }
                  if (ctx.mounted) {
                    ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('无法打开 Google 授权页')));
                  }
                },
                child: const Text('打开官方授权'),
              ),
              TextField(
                controller: field,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                decoration: const InputDecoration(labelText: '只填 Google 返回的授权码，不是密码'),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, field.text), child: const Text('授权')),
          ],
        ),
      );
      field.clear();
      if (value != null) {
        final ok = await tok.code(value);
        if (mounted) setState(() => _notice = ok ? '登录命令已结束。发消息验证会话。' : '未确认登录，请重试。');
      }
    } catch (_) {
      if (mounted) setState(() => _notice = '未能完成 AGY 登录。');
    } finally {
      field.dispose();
      await tok?.close();
      if (mounted) setState(() => _login = false);
    }
  }

  Future<void> _refreshShare() async {
    try {
      final waiting = await _platform.invokeMethod<bool>('agySharedDocumentAvailable') == true;
      if (mounted) setState(() => _shareWaiting = waiting);
    } on PlatformException {
      // The native file stream is not opened when no invitation is available.
    } on MissingPluginException {
      // The workspace can still be opened in a host without Android contracts.
    }
  }

  Future<void> _reviewShared() async {
    final board = _board;
    if (_shareBusy || !_shareWaiting || board == null) return;
    final chats = _records('chats');
    final projects = _records('projects');
    setState(() => _shareBusy = true);
    String? token;
    try {
      final destination = await showDialog<(String?, String?)>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: const Text('把共享文件保存到哪里？'),
          children: [
            const Padding(padding: EdgeInsets.all(16), child: Text('只保存副本，不会发送给 AGY。')),
            SimpleDialogOption(onPressed: () => Navigator.pop(ctx, (null, null)), child: const Text('忽略这次分享')),
            for (final chat in chats.entries.toList().reversed.where((e) => !board.isChatArchived(e.key)))
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, (chat.key, null)),
                child: Text('对话 · ${(chat.value as Map)['title']}'),
              ),
            for (final project in projects.entries.where((e) => !_projectArchived(e.value)))
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, (null, project.key)),
                child: Text('项目 · ${(project.value as Map)['title']}'),
              ),
          ],
        ),
      );
      if (!mounted || destination == null) return;
      if (destination.$1 == null && destination.$2 == null) {
        await _platform.invokeMethod<void>('agyDismissSharedDocument');
        return;
      }
      final out = await _platform.invokeMapMethod<String, Object>('agyReadSharedDocument');
      if (out == null) throw StateError('No pending share');
      token = out['token'] as String;
      await board.importStagedMaterial(
        name: out['name'] as String,
        token: token,
        size: out['size'] as int,
        chat: destination.$1,
        project: destination.$2,
        source: 'Android 分享 · ${out['provider'] ?? '文件提供方'}',
      );
      if (mounted) setState(() => _notice = '共享文件已复制到你选择的位置，未发送给 AGY。');
    } catch (_) {
      if (mounted) setState(() => _notice = '未保存共享文件。请确认文件可读、非空且不超过 64 MiB，再重新分享。');
    } finally {
      await _discardStage(board, token);
      if (mounted) {
        setState(() => _shareBusy = false);
        await _refreshShare();
      }
    }
  }

  Future<void> _discardStage(Workbench board, String? token) async {
    if (token == null) return;
    try {
      await board.discardStagedMaterial(token);
    } on FileSystemException {
      /* App-private staging only. */
    }
  }

  Future<void> _importMaterial(String chat, String? project) async {
    final board = _board;
    if (board == null) return;
    String? token;
    try {
      final picked = await _platform.invokeMapMethod<String, Object>('agyPickMaterial');
      if (picked == null) return;
      token = picked['token'] as String;
      if (!mounted) return;
      final name = (picked['name'] as String).trim();
      final size = picked['size'] as int;
      if (name.isEmpty || size <= 0) throw const FormatException();
      final allowed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(project == null ? '存到本对话？' : '存到项目资料？'),
          content: Text('「$name」将保存一份副本，不修改原件，也不会发送给 AGY。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保存副本')),
          ],
        ),
      );
      if (!mounted || allowed != true) return;
      if (project != null && (_records('chats')[chat] as Map)['project'] != project) {
        throw StateError('Project membership changed');
      }
      await board.importStagedMaterial(
        name: name,
        token: token,
        size: size,
        source: 'Android · ${picked['provider'] ?? '文件选择器'}',
        project: project,
        chat: project == null ? chat : null,
      );
      if (mounted) setState(() => _views.putIfAbsent(chat, _ConversationView.new).notice = '资料已保存，未发送给 AGY。');
    } catch (_) {
      if (mounted)
        setState(() => _views.putIfAbsent(chat, _ConversationView.new).notice = '无法导入文件。当前支持非空、最大 64 MiB 的资料。');
    } finally {
      await _discardStage(board, token);
    }
  }

  Future<void> _chooseWorkbook(String chat, String id, String name) async {
    final board = _board!;
    final view = _views.putIfAbsent(chat, _ConversationView.new);
    final revision = view.attachmentRevision;
    bool stillHere() =>
        mounted && !view.busy && !_login && !_archived && _chat == chat && view.attachmentRevision == revision;
    try {
      final info = board.materialExportInfo(chat, id);
      final raw = Uint8List.fromList(await board.readMaterial(chat, id, limit: XlsxExcerpt.maxWorkbookBytes));
      final digest = info['sha256'] as String;
      final tabs = await compute((Uint8List data) => XlsxExcerpt(data).sheets, raw);
      if (!mounted || !stillHere()) return;
      final sheet = await showModalBottomSheet<String>(
        context: context,
        builder: (ctx) => SafeArea(
          child: ListView(
            children: [
              const ListTile(title: Text('选择工作表'), subtitle: Text('仅在本机摘录所选工作表的 A1:H20，不发送原件。')),
              for (final tab in tabs) ListTile(title: Text(tab), onTap: () => Navigator.pop(ctx, tab)),
            ],
          ),
        ),
      );
      if (sheet == null || !mounted || !stillHere()) return;
      final excerpt = await compute(
        (Uint8List data) => XlsxExcerpt(data).textFor(sheet, sourceName: name, digest: digest),
        raw,
      );
      if (!mounted || !stillHere()) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('核对表格摘录'),
          content: SingleChildScrollView(child: SelectableText(excerpt)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('附到草稿')),
          ],
        ),
      );
      if (ok != true || !stillHere()) return;
      board.materialExportInfo(chat, id);
      setState(() {
        view.file = DraftAttachment(name: 'Excel-摘录.txt', bytes: Uint8List.fromList(utf8.encode(excerpt)));
        view.materialId = null;
        view.excerptSource = id;
        view.attachmentRevision++;
        view.notice = '摘录已加入草稿，尚未发送。';
      });
    } catch (_) {
      if (stillHere()) setState(() => view.notice = '无法摘录。当前仅支持不超过 1 MiB 的常规 .xlsx，原件保留。');
    }
  }

  Future<void> _chooseMaterial(String chat, String id, String name) async {
    final view = _views.putIfAbsent(chat, _ConversationView.new);
    if (view.busy || _login || _archived || chat != _chat) return;
    if (name.toLowerCase().endsWith('.xlsx')) {
      await _chooseWorkbook(chat, id, name);
      return;
    }
    try {
      final bytes = await _board!.readMaterial(chat, id, limit: 16384);
      if (bytes.length > 16384 || utf8.decode(bytes).contains(String.fromCharCode(0))) throw const FormatException();
      if (!mounted || view.busy || _login || _chat != chat) return;
      setState(() {
        view.file = DraftAttachment(name: name, bytes: Uint8List.fromList(bytes));
        view.materialId = id;
        view.excerptSource = null;
        view.attachmentRevision++;
        view.notice = '已选为附件。点击发送前不会交给 AGY。';
      });
    } catch (_) {
      if (mounted) setState(() => view.notice = '未添加附件。AGY 目前只接收不大于 16 KiB 的 UTF-8 文本；原资料仍保留。');
    }
  }

  Future<void> _exportMaterial(String chat, String id) async {
    final board = _board;
    if (board == null || chat != _chat) return;
    try {
      final info = board.materialExportInfo(chat, id);
      await _saveMaterialCopy(info);
    } catch (_) {
      if (mounted) setState(() => _notice = '未能导出资料。原资料未改动；请检查目标位置是否留下不完整文件。');
    }
  }

  Future<void> _saveMaterialCopy(Map<String, dynamic> info) async {
    final ok = await _platform.invokeMethod<bool>('agyExportMaterial', {
      'digest': info['sha256'],
      'size': info['size'],
      'name': info['name'],
    });
    if (mounted && ok == true) setState(() => _notice = '原文件副本已保存到你选的位置。');
  }

  Future<void> _showMaterials() async {
    final chat = _chat, board = _board;
    if (chat == null || board == null) return;
    final project = (_records('chats')[chat] as Map)['project'] as String?;
    final options = board.materialsForChat(chat).entries.toList().reversed;
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          children: [
            const ListTile(title: Text('资料'), subtitle: Text('可从平板或系统文件选择器中的云盘导入。')),
            if (!_archived)
              ListTile(
                leading: const Icon(Icons.add),
                title: const Text('导入到本对话'),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_importMaterial(chat, null));
                },
              ),
            if (project != null && !_archived)
              ListTile(
                leading: const Icon(Icons.create_new_folder_outlined),
                title: const Text('导入到项目'),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_importMaterial(chat, project));
                },
              ),
            for (final e in options)
              ListTile(
                title: Text(e.value['name'] as String),
                subtitle: Text(
                  "${e.value['project'] == null ? '本对话' : '本项目'} · ${e.value['size']} 字节 · ${e.value['source']}",
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_chooseMaterial(chat, e.key, e.value['name'] as String));
                },
                trailing: IconButton(
                  tooltip: '导出原文件副本',
                  icon: const Icon(Icons.save_alt),
                  onPressed: () {
                    Navigator.pop(ctx);
                    unawaited(_exportMaterial(chat, e.key));
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _attachmentStatus(Map receipt) {
    final state = switch (receipt['stage']) {
      'localOnly' => 'App 已核对，未发起交接',
      'attempted' => '已尝试交接，未获可核实回执',
      'requestError' => '交接请求返回错误，未确认读取',
      'replyWithoutReadProof' => '收到回复，未确认读到附件',
      _ => '交接状态未知',
    };
    return (receipt['imported'] == true ? '备份历史 · ' : '') + (receipt['name'] as String) + ' · ' + state;
  }

  void _showTasks() {
    final chat = _chat;
    final board = _board;
    if (chat == null || board == null) return;
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: StreamBuilder<void>(
          stream: board.changes,
          builder: (context, _) {
            final data = board.snapshot;
            final chats = data['chats'] as Map;
            final project = (chats[chat] as Map?)?['project'];
            final jobs = (data['tasks'] as Map).values
                .whereType<Map>()
                .where((r) => r['chat'] == chat || (project != null && r['project'] == project))
                .toList()
                .reversed
                .toList(growable: false);
            return ListView.builder(
              itemCount: jobs.length + (jobs.isEmpty ? 2 : 1),
              itemBuilder: (context, index) {
                if (index == 0) {
                  return ListTile(title: const Text('任务记录'), subtitle: Text(project == null ? '本对话' : '本对话与本项目'));
                }
                if (jobs.isEmpty) return const ListTile(title: Text('还没有任务'));
                final r = jobs[index - 1];
                final source = (chats[r['chat']] as Map?)?['title'] as String? ?? '原对话';
                final status = switch (WorkState.values.byName(r['state'] as String)) {
                  WorkState.queued => '待开始（不会自动重跑）',
                  WorkState.running => '执行中',
                  WorkState.stopRequested => '已请求停止，尚未确认',
                  WorkState.withdrawn => '未开始，已撤回',
                  WorkState.stopped => '已确认停止',
                  WorkState.succeeded => '已收到完整回复',
                  WorkState.failed => '收到执行错误',
                  WorkState.interrupted => '已确认中断',
                  WorkState.unknown => '没有回执，状态未知',
                };
                final receipt = r['attachmentReceipt'] as Map?;
                return ListTile(
                  title: Text(r['question'] as String),
                  subtitle: Text('$source · $status' + (receipt == null ? '' : '\n' + _attachmentStatus(receipt))),
                  trailing: receipt == null
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.info_outline),
                          tooltip: '查看附件交接',
                          onPressed: () => showDialog<void>(
                            context: ctx,
                            builder: (d) => AlertDialog(
                              title: const Text('附件交接'),
                              content: SingleChildScrollView(
                                child: SelectableText(
                                  _attachmentStatus(receipt) +
                                      '\n版本 SHA-256: ' +
                                      (receipt['sha256'] as String) +
                                      (receipt['originalSha256'] == null
                                          ? ''
                                          : '\n原件未发送：' +
                                                (receipt['originalName'] as String) +
                                                '\n原件 SHA-256: ' +
                                                (receipt['originalSha256'] as String)),
                                ),
                              ),
                              actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('关闭'))],
                            ),
                          ),
                        ),
                );
              },
            );
          },
        ),
      ),
    );
  }

  Future<void> _exportArtifact(String chat, String id) async {
    try {
      final value = _board!.readReplyArtifact(chat, id);
      final ok = await const MethodChannel('dsh/app')
          .invokeMethod<bool>('agySaveDocument', {'bytes': Uint8List.fromList(utf8.encode(value))});
      if (mounted && ok == true) setState(() => _notice = '该版本已保存到你选的位置。');
    } catch (_) {
      if (mounted) setState(() => _notice = '未能导出该版本，原成果未改动。');
    }
  }

  Future<void> _workspaceOutputs(String chat) async {
    if (_outputBusy || _locked || (_views[chat]?.busy ?? false) || _chat != chat) return;
    setState(() => _outputBusy = true);
    try {
      final names = await _platform.invokeListMethod<String>('agyListOutputs', {'chat': chat}) ?? const [];
      if (!mounted || _chat != chat || _locked) return;
      final name = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        builder: (ctx) => SafeArea(
          child: SizedBox(
            height: MediaQuery.sizeOf(ctx).height * 0.58,
            child: ListView(
              children: [
                const ListTile(
                  title: Text('本对话输出文件'),
                  subtitle: Text('只列出 outputs/ 内的普通文件。请让 AGY 把成果写到 outputs/，任务结束后再导出。单份不超过 512 MiB。'),
                ),
                if (names.isEmpty) const ListTile(title: Text('尚无可导出文件')),
                for (final value in names)
                  ListTile(
                    leading: const Icon(Icons.insert_drive_file_outlined),
                    title: Text(value),
                    trailing: const Icon(Icons.download_outlined),
                    onTap: () => Navigator.pop(ctx, value),
                  ),
              ],
            ),
          ),
        ),
      );
      if (name == null || !mounted || _chat != chat || _locked || (_views[chat]?.busy ?? false)) return;
      final saved = await _platform.invokeMethod<bool>('agyExportOutput', {'chat': chat, 'name': name});
      if (mounted && _chat == chat && saved == true) setState(() => _notice = '文件已保存并校验，原文件未改动。');
    } catch (_) {
      if (mounted && _chat == chat) setState(() => _notice = '未能完整验证或保存所选文件，原文件未改动。');
    } finally {
      if (mounted) setState(() => _outputBusy = false);
    }
  }

  String _artifactSource(Map artifact) {
    final branch = artifact['basedOn'] == null ? '独立版本' : '基于旧版本';
    final source = _records('tasks')[artifact['task']] as Map?;
    if (source == null) return branch + ' · 未记录任务来源';
    final receipt = source['attachmentReceipt'] as Map?;
    return branch +
        ' · 来源任务：' +
        (source['question'] as String) +
        (receipt == null ? '' : String.fromCharCode(10) + _attachmentStatus(receipt));
  }

  Future<void> _artifacts() async {
    final chat = _chat, board = _board;
    if (chat == null || board == null) return;
    final artifacts = board.replyArtifacts(chat);
    final turns = (_records('chats')[chat] as Map)['turns'] as List? ?? const [];
    final promotable = turns.whereType<Map>().where((t) => t['task'] is String).toList().reversed;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(ctx).height * 0.6,
          child: ListView(
            children: [
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: const Text('本对话输出文件'),
                enabled: (_records('chats')[chat] as Map)['legacyCwd'] != true && !(_views[chat]?.busy ?? false),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_workspaceOutputs(chat));
                },
              ),
              const ListTile(title: Text('成果版本'), subtitle: Text('只保存你选中的完整回复，不改原文。')),
              for (final e in artifacts.entries.toList().reversed)
                ListTile(
                  title: Text(e.value['name'] as String),
                  subtitle: Text(_artifactSource(e.value)),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(_viewArtifact(chat, e.key, e.value['basedOn'] as String?));
                  },
                  trailing: IconButton(
                    tooltip: '导出此版本',
                    icon: const Icon(Icons.download_outlined),
                    onPressed: () => unawaited(_exportArtifact(chat, e.key)),
                  ),
                ),
              if (!_archived && promotable.isNotEmpty) const Divider(),
              for (final turn in _archived ? const <Map>[] : promotable)
                ListTile(
                  title: Text(turn['ask'] as String, maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: const Icon(Icons.bookmark_add_outlined),
                  subtitle: const Text('另存为成果'),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(_promoteReply(chat, turn['task'] as String, artifacts));
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _promoteReply(String chat, String task, Map<String, Map<String, dynamic>> choices) async {
    String name = '', base = '';
    final picked = await showDialog<(String, String)>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('保存成果版本'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                maxLength: 80,
                onChanged: (value) => name = value,
                decoration: const InputDecoration(labelText: '成果名称'),
              ),
              DropdownButton<String>(
                value: base,
                isExpanded: true,
                items: [
                  const DropdownMenuItem(value: '', child: Text('保存为独立版本')),
                  for (final entry in choices.entries)
                    DropdownMenuItem(
                      value: entry.key,
                      child: Text(entry.value['name'] as String, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (value) => update(() => base = value ?? ''),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(ctx, (name.trim(), base)), child: const Text('保存')),
          ],
        ),
      ),
    );
    if (!mounted || picked == null || picked.$1.isEmpty) return;
    try {
      await _board!.saveReplyAsArtifact(
        chat: chat,
        task: task,
        name: picked.$1,
        basedOn: picked.$2.isEmpty ? null : picked.$2,
      );
      if (mounted) setState(() => _notice = '成果版本已保存。');
    } catch (_) {
      if (mounted) setState(() => _notice = '未保存。请检查原任务是否属于此对话和项目。');
    }
  }

  Future<void> _viewArtifact(String chat, String id, String? base) async {
    try {
      final board = _board!;
      final value = board.readReplyArtifact(chat, id);
      final old = base == null ? null : board.readReplyArtifact(chat, base);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(old == null ? '成果原文' : '对比原文'),
          content: SizedBox(
            width: 640,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (old != null) ...[const Text('旧版本'), SelectableText(old), const Divider(), const Text('当前版本')],
                  SelectableText(value),
                ],
              ),
            ),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭'))],
        ),
      );
    } catch (_) {
      if (mounted) setState(() => _notice = '该成果或基准版本不可读取。');
    }
  }

  Future<void> _save() async {
    if (_turns.isEmpty) return;
    try {
      final saved = await const MethodChannel('dsh/app')
          .invokeMethod<bool>('agySaveDocument', {'bytes': Uint8List.fromList(utf8.encode(_turns.last.answer))});
      if (saved == true && mounted) setState(() => _notice = '已交给系统保存，请在文件管理器中打开检查。');
    } catch (_) {
      if (mounted) setState(() => _notice = '另存失败；原回复还在。');
    }
  }

  @override
  void dispose() {
    _platform.setMethodCallHandler(null);
    for (final view in _views.values) {
      view.stopped = true;
      view.process?.kill();
      view.input.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final view = _view;
    final items = pocketTranscript(_turns).items;
    final row = _records('chats')[_chat] as Map?;
    final projectId = row?['project'] as String?;
    final project = _records('projects')[projectId] as Map?;
    final projectName = project?['title'] as String? ?? '独立对话';
    final colors = Theme.of(context).colorScheme;
    final wide = MediaQuery.sizeOf(context).width >= 900;
    return Scaffold(
      drawer: wide ? null : Drawer(child: _navigation(inDrawer: true)),
      appBar: AppBar(
        title: Text(row?['title'] as String? ?? 'AGY Pocket', maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          if (wide)
            TextButton.icon(
              onPressed: _views.values.any((v) => v.busy) || _login ? null : _authorize,
              icon: const Icon(Icons.account_circle_outlined),
              label: const Text('Google 账号'),
            ),
          PopupMenuButton<String>(
            tooltip: '对话选项',
            onSelected: (action) {
              switch (action) {
                case 'rename':
                  if (_chat case final String id) unawaited(_renameEntry(id, project: false));
                case 'move':
                  unawaited(_moveChat());
                case 'account':
                  unawaited(_authorize());
                case 'export':
                  unawaited(_save());
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(value: 'rename', enabled: !_locked && _chat != null, child: const Text('重命名对话')),
              PopupMenuItem(
                value: 'move',
                enabled: !(_locked || view.busy || _archived || _chat == null),
                child: const Text('移动到项目'),
              ),
              if (!wide)
                PopupMenuItem(
                  value: 'account',
                  enabled: !_views.values.any((v) => v.busy) && !_login,
                  child: const Text('Google 账号'),
                ),
              if (_turns.isNotEmpty) const PopupMenuItem(value: 'export', child: Text('导出这条回复')),
            ],
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (wide) ...[SizedBox(width: 280, child: _navigation(inDrawer: false)), const VerticalDivider(width: 1)],
            Expanded(
              child: Column(
                children: [
                  Material(
                    color: colors.surfaceContainerLow,
                    child: SizedBox(
                      width: double.infinity,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(projectId == null ? Icons.chat_bubble_outline : Icons.folder_outlined, size: 16),
                                const SizedBox(width: 8),
                                Expanded(child: Text(projectName, maxLines: 1, overflow: TextOverflow.ellipsis)),
                                if (view.busy) Text(view.stopped ? '正在停止' : '正在执行'),
                              ],
                            ),
                            Wrap(
                              spacing: 12,
                              children: [
                                TextButton.icon(
                                  onPressed: _chat == null ? null : _showMaterials,
                                  icon: const Icon(Icons.folder_open),
                                  label: const Text('资料'),
                                ),
                                if (projectId != null)
                                  TextButton.icon(
                                    onPressed: _locked ? null : () => _editProjectBrief(projectId),
                                    icon: const Icon(Icons.description_outlined),
                                    label: const Text('底稿'),
                                  ),
                                TextButton.icon(
                                  onPressed: _chat == null ? null : _artifacts,
                                  icon: const Icon(Icons.bookmarks_outlined),
                                  label: const Text('成果'),
                                ),
                                TextButton.icon(
                                  onPressed: _chat == null ? null : _showTasks,
                                  icon: const Icon(Icons.history),
                                  label: const Text('任务'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (_shareWaiting)
                    ListTile(
                      leading: const Icon(Icons.file_download_outlined),
                      title: const Text('收到其他 App 分享的文件'),
                      trailing: TextButton(
                        onPressed: _board == null || _shareBusy ? null : _reviewShared,
                        child: const Text('选择保存位置'),
                      ),
                    ),
                  if (view.notice.isNotEmpty) Padding(padding: const EdgeInsets.all(10), child: Text(view.notice)),
                  Expanded(
                    child: ListView(
                      key: PageStorageKey<String>('agy-chat-scroll-$_chat'),
                      padding: const EdgeInsets.all(14),
                      children: [
                        if (items.isEmpty && !view.busy && !_archived)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 36),
                            child: Column(
                              children: [
                                Icon(Icons.forum_outlined, size: 32, color: colors.primary),
                                const SizedBox(height: 12),
                                Text(
                                  _board == null ? '正在打开工作台' : '从一个问题开始',
                                  style: Theme.of(context).textTheme.headlineSmall,
                                ),
                                const SizedBox(height: 8),
                                if (_board != null)
                                  Text(
                                    _chat == null ? '可以新建对话，或从归档中恢复已有对话。' : '直接聊，或先添加资料。',
                                    textAlign: TextAlign.center,
                                  ),
                                if (_board != null && _chat == null)
                                  TextButton(onPressed: () => unawaited(_newChat(null)), child: const Text('新建对话')),
                              ],
                            ),
                          ),

                        for (final row in items)
                          if (row is UserChatItem)
                            UserBubble(
                              text: row.text,
                              attachments: row.files.isEmpty ? null : Text(row.files.single.name ?? '附件'),
                            )
                          else if (row is AssistantChatItem)
                            AssistantMessage(item: row),
                        if (view.pending.isNotEmpty)
                          UserBubble(text: view.pending, attachments: view.file == null ? null : Text(view.file!.name)),
                        if (view.partial.isNotEmpty)
                          AssistantMessage(
                            item: AssistantChatItem(
                              id: 'agy-draft',
                              text: view.partial,
                              reasoning: '',
                              streaming: true,
                            ),
                          ),
                        if (view.busy && view.partial.isEmpty) const LinearProgressIndicator(),
                      ],
                    ),
                  ),
                  if (_archived)
                    const ListTile(leading: Icon(Icons.archive_outlined), title: Text('已归档，只读。恢复后可继续。'))
                  else if (_chat != null)
                    Composer(
                      controller: view.input,
                      connected: _backend != null,
                      running: view.busy,
                      busy: _login,
                      stopping: view.stopped,
                      placeholder: '给 AGY 发消息…',
                      hasAttachments: view.file != null,
                      onSend: () => unawaited(_send()),
                      onStop: () => _stop(view),
                      leading: IconButton(
                        onPressed: view.busy || _login || _chat == null ? null : _showMaterials,
                        icon: const Icon(Icons.attach_file),
                        tooltip: '添加资料或附件',
                      ),
                      tray: view.file == null
                          ? null
                          : InputChip(
                              label: Text(view.file!.name),
                              onDeleted: view.busy
                                  ? null
                                  : () => setState(() {
                                      view.file = null;
                                      view.materialId = null;
                                      view.excerptSource = null;
                                      view.attachmentRevision++;
                                    }),
                            ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
