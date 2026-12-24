import 'dart:convert';

import 'package:excel/excel.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'ai_word_attachment.dart';

const aiChatAttachmentTypes = XTypeGroup(
  label: 'ملفات نصية وWord وجداول Excel',
  extensions: ['txt', 'md', 'csv', 'json', 'log', 'xlsx', 'docx'],
);

/// Converts the workbook into evidence text, not a library import.
/// JSON arrays keep separators and line breaks in their original cells.
String aiExcelAttachmentText(List<int> bytes) {
  final workbook = Excel.decodeBytes(bytes);
  final sheets = <String>[];
  for (final entry in workbook.tables.entries) {
    final rows = <String>[];
    final sheet = entry.value;
    // excel exposes a dense row API even for sparse workbooks. Refuse an
    // oversized range before iterating it rather than silently dropping cells.
    if (sheet.maxRows * sheet.maxColumns > 2000000) {
      throw FormatException(
        'نطاق ورقة ${entry.key} كبير لإرفاقه؛ قسّمها إلى أوراق أصغر.',
      );
    }
    for (var index = 0; index < sheet.maxRows; index++) {
      final row = sheet.row(index);
      final cells = row.map((cell) {
        final value = cell?.value;
        if (value is TextCellValue) {
          return value.value.toString();
        }
        if (value is FormulaCellValue) {
          // Keep it explicitly identifiable; never evaluate formulas.
          return {'formula': value.formula};
        }
        return value?.toString();
      }).toList();
      while (cells.isNotEmpty && cells.last == null) {
        cells.removeLast();
      }
      if (!cells.any((cell) => cell != null && cell != '')) {
        continue;
      }
      rows.add('${index + 1}: ${jsonEncode(cells)}');
    }
    if (rows.isEmpty) {
      continue;
    }
    sheets.add('[ورقة: ${jsonEncode(entry.key)}]\n${rows.join('\n')}');
  }
  if (sheets.isEmpty) {
    throw const FormatException('جدول Excel لا يحتوي على بيانات.');
  }
  return sheets.join('\n\n');
}

Future<String> readAiChatAttachment(XFile file) async {
  final extension = file.name.split('.').last.toLowerCase();
  final String content;
  if (!file.name.contains('.') ||
      (aiChatAttachmentTypes.extensions?.contains(extension) != true)) {
    throw FormatException('نوع الملف غير مدعوم: ${file.name}');
  }
  final size=await file.length();
  if(size<=0||size>16*1024*1024)throw const FormatException('حجم الملف غير مدعوم؛ قسّمه إلى أجزاء أصغر.');
  if (extension == 'docx') {
    content = await compute(aiWordAttachmentText, await file.readAsBytes());
  } else if (extension == 'xlsx') {
    content = await compute(aiExcelAttachmentText, await file.readAsBytes());
  } else {
    content = await file.readAsString();
  }
  if(content.trim().isEmpty)throw const FormatException('الملف لا يحتوي على نص.');
  return '[ملف: ${file.name}]\n$content';
}
