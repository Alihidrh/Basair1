import 'dart:convert';

/// Word count is measured, printed pages are not. Estimates exclude the
/// application-generated bibliography and methodology before the first chapter.
int researchWordCount(String report) {
  var text = report;
  final start = text.indexOf('\n## 1.');
  if (start >= 0) text = text.substring(start);
  final bibliography = text.indexOf('\n## سجل الأدلة');
  if (bibliography >= 0) text = text.substring(0, bibliography);
  text = text.replaceAll(RegExp(r'\[\d+\]'), ' ');
  return RegExp(r'[\p{L}\p{N}]+', unicode: true).allMatches(text).length;
}

String researchSizeSummary(String report, {int targetPages = 0}) {
  final words = researchWordCount(report);
  final pages = words == 0 ? 0 : (words / 300).ceil();
  return '$words كلمة في المتن؛ نحو $pages صفحة تقديرية على أساس 300 كلمة/صفحة${targetPages > 0 ? '؛ الهدف $targetPages صفحة ≈ ${targetPages * 300} كلمة' : ''}. العدد الفعلي بعد الطباعة قد يختلف.';
}

/// No scripts, remote fonts, raw HTML, external resources, or automatic printing.
String researchHtml(String title, String report, {int targetPages = 0}) {
  const escape = HtmlEscape(HtmlEscapeMode.element);
  String e(String s) => escape.convert(s);
  final lines = report.split('\n');
  final toc = <String>[];
  final body = StringBuffer();
  var chapter = 0, bibliography = false;
  for (final line in lines) {
    if (line.startsWith('## ')) {
      chapter++;
      final heading = line.substring(3);
      if (heading.startsWith('سجل الأدلة')) bibliography = true;
      toc.add('<li><a href="#chapter-$chapter">${e(heading)}</a></li>');
      body.write('<h2 id="chapter-$chapter">${e(heading)}</h2>');
    } else if (line.startsWith('### ')) {
      body.write('<h3>${e(line.substring(4))}</h3>');
    } else if (line.trim().isNotEmpty) {
      final ref = bibliography ? RegExp(r'^\[(\d+)\]').firstMatch(line) : null;
      final safe = e(line).replaceAllMapped(
        RegExp(r'\[(\d+)\]'),
        (m) => '<a href="#ref-${m[1]}">${m[0]}</a>',
      );
      body.write('<p${ref == null ? '' : ' id="ref-${ref[1]}"'}>$safe</p>');
    }
  }
  return '''<!doctype html>
<html lang="ar" dir="rtl"><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>${e(title)}</title><style>
@page { size:A4; margin:20mm; }
body { max-width:170mm; margin:20mm auto; color:#172633; background:white; font:16pt/1.8 'Times New Roman',Arial,serif; direction:rtl; overflow-wrap:anywhere; }
h1,h2,h3 { line-height:1.5; color:#123b55; }
h2 { break-before:page; } h2,h3 { break-after:avoid; }
p { white-space:pre-wrap; orphans:3; widows:3; }
a { color:inherit; text-decoration:none; } .meta { font-size:12pt; border:1px solid #aaa; padding:10px; }
@media screen { body { padding:20px; box-shadow:0 0 5px #bbb; } }
</style></head><body><h1>${e(title)}</h1>
<div class="meta">${e(researchSizeSummary(report, targetPages: targetPages))}<br>افتح الطباعة من المتصفح واختر A4 ثم حفظ PDF. هذا ملف محلي بلا اتصال خارجي؛ تقدير الحجم ليس قياسًا للصفحات المطبوعة. راجع الأدلة والاستنتاجات قبل الاعتماد.</div>
<h2>فهرس البحث</h2><ol>${toc.join()}</ol>${body.toString()}</body></html>''';
}
