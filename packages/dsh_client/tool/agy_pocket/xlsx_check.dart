import 'dart:io';

import '../../../../app/lib/state/agy_pocket/xlsx_excerpt.dart';

void check(bool ok) {
  if (!ok) throw StateError('Unexpected XLSX result');
}

void main(List<String> args) {
  final workbook = XlsxExcerpt(File(args[0]).readAsBytesSync());
  check(workbook.sheets.join(',') == '验证,第二页');
  final text = workbook.textFor('验证', sourceName: '中文样本.xlsx', digest: 'a' * 64);
  check(text.contains('A1 {"type":"inlineStr","value":"标记-外部不可见"}'));
  check(text.contains('B2 {"type":"n","value":"123.125"}'));
  check(text.contains('B6 {"formula":"B2*2","cached":null}'));
  check(!text.contains('越界') && !text.contains('其他表内容'));
  check(text.contains('范围：A1:H20') && text.contains('a' * 64));
  final second = workbook.textFor('第二页', sourceName: '中文样本.xlsx', digest: 'a' * 64);
  check(second.contains('其他表内容') && !second.contains('标记-外部不可见'));
  try {
    XlsxExcerpt(File(args[1]).readAsBytesSync());
    throw StateError('Oversized XML should be rejected');
  } on FormatException {
    // Expected: the workbook's compressed size is small, but the entry exceeds the XML cap.
  }
  print('XLSX excerpt: selected sheet, bounded range, source, formula without cached result and size limit passed.');
}
