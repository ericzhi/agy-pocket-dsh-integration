import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

/// Read-only, bounded local excerpt. Never extract files or recalculate.
final class XlsxExcerpt {
  XlsxExcerpt(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > maxWorkbookBytes) throw const FormatException('Workbook size');
    final directory = ZipDirectory();
    var count = 0;
    for (final header in directory.headers(InputMemoryStream(bytes), verify: true)) {
      if (++count > 256) throw const FormatException('Too many workbook entries');
      final path = header.filename;
      if (!path.startsWith('xl/') || !path.endsWith('.xml') && !path.endsWith('.rels')) continue;
      if (_entries.containsKey(path)) throw const FormatException('Duplicate workbook entry');
      _entries[path] = header;
    }
    final workbook = _xml('xl/workbook.xml');
    final rels = _xml('xl/_rels/workbook.xml.rels');
    final targets = <String, String>{};
    for (final r in rels.rootElement.childElements) {
      final id = r.getAttribute('Id'), type = r.getAttribute('Type'), target = r.getAttribute('Target');
      if (r.getAttribute('TargetMode') == 'External' || id == null || type == null || target == null) continue;
      if (!type.endsWith('/worksheet')) continue;
      final path = target.startsWith('/') ? target.substring(1) : 'xl/$target';
      if (RegExp(r'^xl/worksheets/[A-Za-z0-9_.-]+\.xml$').hasMatch(path)) {
        if (targets.containsKey(id)) throw const FormatException('Duplicate sheet relationship');
        targets[id] = path;
      }
    }
    for (final sheet in workbook.findAllElements('sheet', namespaceUri: '*')) {
      final label = sheet.getAttribute('name'), id = sheet.getAttribute('id', namespaceUri: '*');
      final target = targets[id];
      if (label == null || target == null || !_entries.containsKey(target)) continue;
      if (_sheets.containsKey(label) || _sheets.length >= 32) throw const FormatException('Unsupported sheet set');
      _sheets[label] = target;
    }
    if (_sheets.isEmpty) throw const FormatException('No supported sheets');
  }

  static const maxWorkbookBytes = 1024 * 1024;
  static const _maxXml = 2 * 1024 * 1024;
  final _entries = <String, ZipFileHeader>{};
  final _sheets = <String, String>{};
  List<String> get sheets => List.unmodifiable(_sheets.keys);

  XmlDocument _xml(String name) {
    final h = _entries[name];
    if (h == null || h.uncompressedSize < 1 || h.uncompressedSize > _maxXml || h.generalPurposeBitFlag & 1 != 0)
      throw const FormatException('Unsupported workbook entry');
    final f = h.file;
    if (f == null || f.uncompressedSize != h.uncompressedSize || f.filename != name) {
      throw const FormatException('Inconsistent workbook entry');
    }
    f.verify = true;
    f.throwOnError = true;
    final out = OutputMemoryStream(size: 4096);
    f.decompress(out);
    final text = utf8.decode(out.getBytes());
    if (RegExp(r'<!\s*(DOCTYPE|ENTITY)', caseSensitive: false).hasMatch(text)) {
      throw const FormatException('DTD is not supported');
    }
    return XmlDocument.parse(text);
  }

  static XmlElement? _child(XmlElement parent, String name) => parent.getElement(name, namespaceUri: '*');

  static String _richText(XmlElement parent) => [
    for (final e in parent.childElements)
      if (e.name.local == 't') e.innerText else if (e.name.local == 'r') _child(e, 't')?.innerText ?? '',
  ].join();

  String textFor(String sheet, {required String sourceName, required String digest}) {
    final path = _sheets[sheet];
    if (path == null) throw ArgumentError('Unknown sheet');
    final seen = <String>{};
    List<String>? shared;
    final result = StringBuffer()
      ..writeln('本机 XLSX 摘录（不是原表，未重算或应用显示格式）')
      ..writeln('文件：${jsonEncode(sourceName)}  SHA-256：$digest')
      ..writeln('工作表：${jsonEncode(sheet)}  范围：A1:H20');
    var clipped = false;
    for (final cell in _xml(path).findAllElements('c', namespaceUri: '*')) {
      final ref = cell.getAttribute('r');
      if (ref == null || !RegExp(r'^[A-H]([1-9]|1[0-9]|20)$').hasMatch(ref)) continue;
      if (!seen.add(ref)) throw const FormatException('Duplicate cell');
      final type = cell.getAttribute('t');
      final rawValue = _child(cell, 'v')?.innerText;
      final v = rawValue?.isEmpty == true ? null : rawValue;
      final formula = _child(cell, 'f');
      String? value = v;
      if (type == 'inlineStr') {
        final node = _child(cell, 'is');
        value = node == null ? null : _richText(node);
      } else if (type == 's' && v != null) {
        shared ??= _xml('xl/sharedStrings.xml').rootElement.childElements
            .where((node) => node.name.local == 'si')
            .map(_richText)
            .toList();
        final i = int.tryParse(v);
        if (i == null || i < 0 || i >= shared.length) throw const FormatException('Bad shared string');
        value = shared[i];
      }
      if (formula == null && value == null) continue;
      final entry =
          '$ref ${jsonEncode({if (type != null) 'type': type, if (formula != null) 'formula': formula.innerText, if (formula != null) 'cached': value else 'value': value})}';
      if (utf8.encode('${result.toString()}$entry').length > 15500) {
        clipped = true;
        break;
      }
      result.writeln(entry);
    }
    if (clipped) result.writeln('摘录达到 16 KiB 上限，后续单元格未包含。');
    if (seen.isEmpty) result.writeln('该范围未找到单元格。');
    return result.toString();
  }
}
