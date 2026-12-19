import 'dart:convert';
import 'dart:io';

import 'package:albaynat_true_rebuild/ai_chat_attachments.dart';
import 'package:excel/excel.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Future<XFile> localFile(String name, List<int> bytes) async {
  final folder = await Directory.systemTemp.createTemp('basair_attachments_');
  addTearDown(() => folder.delete(recursive: true));
  final file = File(p.join(folder.path, name));
  await file.writeAsBytes(bytes);
  return XFile(file.path);
}

void main() {
  test(
    'Excel attachment preserves Arabic, row positions, gaps and cell text',
    () async {
      final workbook = Excel.createExcel();
      final first = workbook['ملخص'];
      first.cell(CellIndex.indexByString('A1')).value = TextCellValue('الاسم');
      first.cell(CellIndex.indexByString('A3')).value = TextCellValue(
        'أحمد، علي\nالسطر الثاني',
      );
      first.cell(CellIndex.indexByString('C3')).value = IntCellValue(12);
      workbook['تفاصيل'].cell(CellIndex.indexByString('A1')).value =
          FormulaCellValue('SUM(A2:A3)');

      final file = await localFile('التقرير.XLSX', workbook.encode()!);
      final content = await readAiChatAttachment(file);
      final lines = content.split('\n');
      expect(lines.first, '[ملف: التقرير.XLSX]');
      expect(lines, contains('[ورقة: "ملخص"]'));
      expect(lines, contains('[ورقة: "تفاصيل"]'));
      expect(lines, isNot(contains('[ورقة: "Sheet1"]')));
      expect(lines.where((line) => line.startsWith('2: ')), isEmpty);
      final row = lines.singleWhere((line) => line.startsWith('3: '));
      expect(jsonDecode(row.substring(3)), [
        'أحمد، علي\nالسطر الثاني',
        null,
        '12',
      ]);
      expect(content, contains('"formula":"SUM(A2:A3)"'));
    },
  );

  test(
    'plain text is kept and unsupported or empty inputs are reported',
    () async {
      final textFile = await localFile('sample.txt', utf8.encode('نص تجريبي'));
      expect(
        await readAiChatAttachment(textFile),
        '[ملف: sample.txt]\nنص تجريبي',
      );
      final pdf = await localFile('sample.pdf', const []);
      await expectLater(readAiChatAttachment(pdf), throwsFormatException);
      expect(
        () => aiExcelAttachmentText(Excel.createExcel().encode()!),
        throwsFormatException,
      );
    },
  );

  test('oversized sparse worksheet is rejected before row allocation', () {
    final workbook = Excel.createExcel();
    workbook['Sheet1'].cell(CellIndex.indexByString('ZZ4000')).value =
        TextCellValue('آخر خلية');
    expect(
      () => aiExcelAttachmentText(workbook.encode()!),
      throwsFormatException,
    );
  });
}
