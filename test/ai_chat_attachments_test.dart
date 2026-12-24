import 'dart:convert';
import 'dart:io';

import 'package:albaynat_true_rebuild/ai_chat_attachments.dart';
import 'package:albaynat_true_rebuild/ai_word_attachment.dart';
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

  test('DOCX reads Arabic paragraphs and physical table cells in original order',() async {
    final bytes=base64Decode('UEsDBBQAAAAIADc7mF2sbhJangAAANwAAAATAAAAW0NvbnRlbnRfVHlwZXNdLnhtbF2PsQ7CMBBDf6XKitqrGBhQ24UdGPiBU3JtI5pLlBwF/p4EpA6Mlu1nubu9A6Xq5RZOvZpFwhEg6ZkcpsYH4uyMPjqULOMEAfUdJ4J92x5AexZiqaUw1NBdVorRGqquGOWMjnoFTx8NGK8fLiebTFPV6Vcry73CEBarUaxnWNn8bdZ+HK2mrV9oIXpNKVme3NJsjkPLu4KHoYPvqeEDUEsDBBQAAAAIADc7mF1QegR6IwEAAGkCAAARAAAAd29yZC9kb2N1bWVudC54bWyFkltOwzAQRbcSdQFMqRBIUcgq2EAebmPhR2S7SvuJRFDFQmipVErVD8RO7N1gx2lSIh4/Y3tmzvUdy1EV5jybU8RUsKCEybC6HRVKlSGAzApEE3nBS8RsbcoFTZQ9ihlUXOSl4BmSErMZJTAZj6+BJpiN4qgKU54v3Vq6IFxQsan1UW/Nk94H+lMf9MY8R+AKrpqk4LuubiZtFlqyWJZIEMzuz7QsvtYb/RFY0YN+6ZQ8A98gaG2olDSLl8iG9vTaPFrRo6mHWmUTPfEDtzO1Wen97xR0l55fDX+qXk7+1YNupB7ETCpxhxYqDmhCcIb5XAZTjEgeuP6+7K2/2YG39glfB0+eI9JJ2n1D2Ladfjcr8+DaTtneX8N0Pv0HgP5zxV9QSwMEFAAAAAgANzuYXTUQhwhVAAAAbgAAABwAAAB3b3JkL19yZWxzL2RvY3VtZW50LnhtbC5yZWxzswlKzUksyczPK87ILCi2s0HmKoQkFqWnlvjmp6TaKrlWlKQW5SXmKEFFbZUySkoKiq309VMrEnMLclL1MvPKEnMyU/Tz8nXTUkuSM5T07Wz0UY0HAFBLAQIUAxQAAAAIADc7mF2sbhJangAAANwAAAATAAAAAAAAAAAAAACAAQAAAABbQ29udGVudF9UeXBlc10ueG1sUEsBAhQDFAAAAAgANzuYXVB6BHojAQAAaQIAABEAAAAAAAAAAAAAAIABzwAAAHdvcmQvZG9jdW1lbnQueG1sUEsBAhQDFAAAAAgANzuYXTUQhwhVAAAAbgAAABwAAAAAAAAAAAAAAIABIQIAAHdvcmQvX3JlbHMvZG9jdW1lbnQueG1sLnJlbHNQSwUGAAAAAAMAAwDKAAAAsAIAAAAA');
    final file=await localFile('وثيقة.DOCX',bytes);
    final content=await readAiChatAttachment(file);
    expect(content,contains('مستند عربي\t472رابط مرئي'));
    expect(content,contains('[جدول 1، صف 1] ["الاسم","حمود"]'));
    expect(content,contains('[جدول 1، صف 2] ["","12"]'));
    expect(content.indexOf('مستند عربي'),lessThan(content.indexOf('الاسم')));
    expect(content.indexOf('خاتمة'),greaterThan(content.indexOf('الاسم')));
    expect(content,isNot(contains('malicious field')));
    expect(content,isNot(contains('example.invalid')));
    expect(content,contains('حدود القراءة'));
    expect(await File(file.path).readAsBytes(),bytes);
  });
  test('DOCX rejects unsafe XML, active content, missing body and malformed input',(){
    for(final encoded in ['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']){
      expect(()=>aiWordAttachmentText(base64Decode(encoded)),throwsFormatException);
    }
    expect(()=>aiWordAttachmentText([80,75,3,4]),throwsFormatException);
  });
}
