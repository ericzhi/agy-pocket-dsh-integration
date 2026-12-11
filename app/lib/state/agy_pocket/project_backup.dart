import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';

const maxProjectBackup = 128 * 1024 * 1024;

typedef BackupSpec = ({String root, Map<String, dynamic> manifest});
typedef BackupStage = ({String token, String digest, int size});

/// ZIP is staged under an opaque basename. No filenames supplied by a user
/// or provider are interpreted as filesystem or ZIP paths.
Future<BackupStage> stageProjectBackup(BackupSpec spec) async {
  final manifest = utf8.encode(const JsonEncoder.withIndent('  ').convert(spec.manifest));
  if (manifest.length > 2 * 1024 * 1024) throw StateError('Manifest exceeds 2 MiB');
  final material = spec.manifest['materials'] as Map;
  if (material.length > 512) throw StateError('More than 512 documents');
  final sizes = <String, int>{};
  for (final entry in material.values.cast<Map>()) {
    final digest = entry['sha256'] as String, size = entry['size'] as int;
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(digest) ||
        size < 1 ||
        size > 64 * 1024 * 1024 ||
        (sizes.containsKey(digest) && sizes[digest] != size)) {
      throw StateError('Invalid material reference');
    }
    sizes[digest] = size;
  }
  final sum = sizes.values.fold<int>(manifest.length, (t, n) => t + n);
  if (sum > maxProjectBackup - 128 * 1024) throw StateError('Project does not fit the backup limit');

  final root = Directory(spec.root);
  final dir = await Directory('${root.path}/backup-stage').create(recursive: true);
  final token = List.generate(16, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  final temp = File('${dir.path}/$token.part');
  final ready = File('${dir.path}/$token.zip');
  final encoder = ZipFileEncoder();
  try {
    encoder.create(temp.path, level: ZipFileEncoder.store);
    try {
      encoder.addArchiveFile(ArchiveFile.bytes('project.json', manifest));
      for (final entry in sizes.entries) {
        final blob = File('${root.path}/materials-v1/${entry.key}.bin');
        final size = entry.value;
        if (await FileSystemEntity.type(blob.path, followLinks: false) != FileSystemEntityType.file ||
            await blob.length() != size ||
            (await sha256.bind(blob.openRead(0, size + 1)).single).toString() != entry.key) {
          throw StateError('A project document is missing or has changed');
        }
        await encoder.addFile(blob, 'files/${entry.key}.bin', ZipFileEncoder.store);
      }
    } finally {
      await encoder.close();
    }
    final size = await temp.length();
    if (jsonEncode(await verifyProjectBackup(temp)) != jsonEncode(spec.manifest)) {
      throw StateError("ZIP manifest differs from selected snapshot");
    }
    if (size > maxProjectBackup) throw StateError('Backup exceeds 128 MiB');
    final digest = (await sha256.bind(temp.openRead()).single).toString();
    await temp.rename(ready.path);
    return (token: token, digest: digest, size: size);
  } finally {
    if (await temp.exists()) await temp.delete();
  }
}

Future<void> discardProjectBackup(String root, String token) async {
  if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(token)) throw ArgumentError('Invalid archive token');
  final file = File('$root/backup-stage/$token.zip');
  if (await file.exists()) await file.delete();
}

Future<void> removeExpiredBackups(String root, {DateTime? now}) async {
  final dir = Directory('$root/backup-stage');
  if (!await dir.exists()) return;
  final before = (now ?? DateTime.now()).subtract(const Duration(hours: 24));
  await for (final file in dir.list(followLinks: false)) {
    if (file is File &&
        RegExp(r'^[a-f0-9]{32}\.(part|zip)$').hasMatch(file.uri.pathSegments.last) &&
        (await file.lastModified()).isBefore(before)) {
      await file.delete();
    }
  }
}

final class _DigestReceipt implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// Checks the actual staged ZIP, not only the source files. No extraction and
/// no implicit restore. Only the stored, whitelisted paths written by Pocket
/// are valid for this format.
Future<Map<String, dynamic>> verifyProjectBackup(File zip) async {
  final size = await zip.length();
  if (size < 1 || size > maxProjectBackup) throw const FormatException('ZIP size');
  final input = InputFileStream(zip.path);
  try {
    final headers = <String, ZipFileHeader>{};
    var total = 0;
    for (final h in ZipDirectory().headers(input, verify: true)) {
      final name = h.filename;
      final isManifest = name == 'project.json';
      if (headers.length >= 513 ||
          headers.containsKey(name) ||
          (!isManifest && !RegExp(r'^files/[0-9a-f]{64}\.bin$').hasMatch(name)) ||
          (h.generalPurposeBitFlag & 1) != 0 ||
          h.compressionMethod != 0 ||
          h.uncompressedSize < 1 ||
          h.uncompressedSize != h.compressedSize ||
          h.uncompressedSize > (isManifest ? 2 * 1024 * 1024 : 64 * 1024 * 1024)) {
        throw const FormatException('Unexpected ZIP entry');
      }
      total += h.uncompressedSize;
      if (total > maxProjectBackup || total > size) throw const FormatException('ZIP payload size');
      headers[name] = h;
    }
    ZipFile checkedEntry(ZipFileHeader h) {
      final f = h.file;
      if (f == null ||
          f.uncompressedSize != h.uncompressedSize ||
          f.compressionMethod != CompressionType.none ||
          f.filename != h.filename) {
        throw const FormatException('Inconsistent ZIP entry');
      }
      f.verify = true;
      f.throwOnError = true;
      return f;
    }

    final meta = headers.remove('project.json');
    if (meta == null) throw const FormatException('Missing project manifest');
    final buffer = OutputMemoryStream(size: 4096);
    checkedEntry(meta).decompress(buffer);
    final manifest = jsonDecode(utf8.decode(buffer.getBytes()));
    if (manifest is! Map<String, dynamic> ||
        manifest['format'] != 'agy-pocket-project-v1' ||
        manifest['title'] is! String ||
        manifest['materials'] is! Map ||
        manifest['chats'] is! Map ||
        manifest['tasks'] is! Map ||
        manifest['artifacts'] is! Map) {
      throw const FormatException('Invalid project manifest');
    }
    final docs = (manifest['materials'] as Map).values;
    final expected = <String, ({String digest, int size})>{};
    for (final doc in docs) {
      if (doc is! Map ||
          doc['sha256'] is! String ||
          doc['size'] is! int ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(doc['sha256'] as String)) {
        throw const FormatException('Invalid project document reference');
      }
      final digest = doc['sha256'] as String, bytes = doc['size'] as int;
      final name = 'files/$digest.bin';
      if (doc['entry'] != name || headers[name]?.uncompressedSize != bytes) {
        throw const FormatException('Missing or changed project document');
      }
      expected[name] = (digest: digest, size: bytes);
    }
    if (expected.length != headers.length) throw const FormatException('Unlisted project document');
    for (final entry in expected.entries) {
      final receipt = _DigestReceipt();
      final sink = sha256.startChunkedConversion(receipt);
      final out = SinkOutputStream(sink);
      checkedEntry(headers[entry.key]!).decompress(out);
      out.flush();
      sink.close();
      if (out.length != entry.value.size || receipt.value.toString() != entry.value.digest) {
        throw const FormatException('Project document digest mismatch');
      }
    }
    return manifest;
  } finally {
    await input.close();
  }
}

/// Stage validated original bytes into the new workspace's content store.
/// No paths from the backup are used as writable paths. Existing blobs are
/// verified, never replaced; the caller publishes metadata separately.
Future<Map<String, dynamic>> stageProjectRestore(File zip, Directory privateRoot) async {
  final manifest = await verifyProjectBackup(zip);
  final directory = await Directory('${privateRoot.path}/materials-v1').create(recursive: true);
  final input = InputFileStream(zip.path);
  try {
    final headers = {for (final h in ZipDirectory().headers(input, verify: true)) h.filename: h};
    final seen = <String>{};
    for (final row in (manifest['materials'] as Map).values.cast<Map>()) {
      final digest = row['sha256'] as String, size = row['size'] as int;
      if (!seen.add(digest)) continue;
      final target = File('${directory.path}/$digest.bin');
      Future<bool> matches(File file) async =>
          await FileSystemEntity.type(file.path, followLinks: false) == FileSystemEntityType.file &&
          await file.length() == size &&
          (await sha256.bind(file.openRead(0, size + 1)).single).toString() == digest;
      if (await FileSystemEntity.type(target.path, followLinks: false) != FileSystemEntityType.notFound) {
        if (!await matches(target)) throw StateError('Existing local blob differs from its digest');
        continue;
      }
      final h = headers['files/$digest.bin'];
      final f = h?.file;
      if (h == null ||
          f == null ||
          h.uncompressedSize != size ||
          f.uncompressedSize != size ||
          f.filename != 'files/$digest.bin' ||
          (h.generalPurposeBitFlag & 1) != 0 ||
          h.compressionMethod != 0 ||
          f.compressionMethod != CompressionType.none) {
        throw const FormatException('Backup changed after verification');
      }
      final token = List.generate(16, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      final tmp = File('${directory.path}/$token.restore');
      try {
        final out = OutputFileStream(tmp.path, bufferSize: 64 * 1024);
        try {
          f.verify = true;
          f.throwOnError = true;
          f.decompress(out);
        } finally {
          await out.close();
        }
        if (!await matches(tmp)) throw const FormatException('Restored original digest mismatch');
        if (await FileSystemEntity.type(target.path, followLinks: false) == FileSystemEntityType.notFound) {
          await tmp.rename(target.path);
        } else if (!await matches(target)) {
          throw StateError('Local blob changed while restoring');
        }
      } finally {
        if (await tmp.exists()) await tmp.delete();
      }
    }
    return manifest;
  } finally {
    await input.close();
  }
}
