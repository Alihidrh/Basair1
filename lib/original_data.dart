import 'dart:convert';
import 'dart:typed_data';
import 'model.dart';

String plainArabic(String text) => text.replaceAll(RegExp(r'[\u064B-\u065F\u0670\u0640]'), '').replaceAll(RegExp('[أإآٱ]'),'ا');
String cleanOriginalText(String text) => restoreLiteralNewLines(text).replaceFirst(RegExp(r'^\s*#\s*'),'').trim();

/// Exact display names/code mappings recovered from the original application.
class OriginalCatalog {
  OriginalCatalog(this.labels);
  final Map<String,dynamic> labels;
  List<String> values(String key) => (labels[key]?.toString()??'').split(',').map((s)=>s.trim()).where((s)=>s.isNotEmpty).toList();
  Map<String,String> pairs(String names,String codes) {
    final n=values(names),c=values(codes);
    return {for(var i=0;i<n.length&&i<c.length;i++)c[i]:n[i]};
  }
  Map<String,String> get occasions => pairs('itemsTabSub','itemsTabSub1');
  Map<String,String> get series => pairs('itemsTabSubSils','itemsTabSub1Sils');
  String typeOf(String legacy) {
    final text=plainArabic(legacy).trim();
    for(final name in ['خطابات','كلمات','محاضرات','دروس','لقاءات','مقابلات','أخرى']) {
      if(text.startsWith(plainArabic(name)))return name;
    }
    return '';
  }
  List<String> types(String legacy) {
    final type=typeOf(legacy);
    return [if(type.isNotEmpty)type, for(final code in RegExp(r'b\d{3}').allMatches(legacy).map((m)=>m.group(0)!))
      if(series.containsKey(code))'${type.isEmpty?'محاضرات':type} / ${series[code]}'];
  }
  List<String> occasionNames(String legacy) => [for(final code in RegExp(r's\d{3}').allMatches(legacy).map((m)=>m.group(0)!))
    if(occasions.containsKey(code))occasions[code]!];
  List<String> years(String date) => RegExp(r'(?<!\d)14\d{2}(?!\d)').allMatches(date).map((m)=>m.group(0)!).toSet().toList();
}

class OriginalUpdateBatch {
  OriginalUpdateBatch(this.entries,this.tags);
  final List<ImportEntry> entries;
  final List<Map<String,String>> tags;
}

/// Decode and validate the entire payload before any database write occurs.
OriginalUpdateBatch parseOriginalUpdate(Map<String,Uint8List> files,OriginalCatalog catalog) {
  final words=files['new_ar_words.txt'];
  if(words==null)throw const FormatException('ملف محتوى التحديث مفقود');
  String decode(Uint8List bytes) {
    final text=utf8.decode(bytes,allowMalformed:false).replaceFirst('\uFEFF','');
    if(RegExp(r'^\s*(<!doctype|<html|<body)',caseSensitive:false).hasMatch(text)) {
      throw const FormatException('الخادم أعاد صفحة ويب وليس بيانات تحديث');
    }
    return text;
  }
  List<Map<String,String>> strictRows(String text) {
    final lines=const LineSplitter().convert(text).where((s)=>s.trim().isNotEmpty).toList();
    final rows=parseOriginalRows(text);
    if(rows.isEmpty || rows.length!=lines.length)throw const FormatException('صيغة سجلات التحديث غير صالحة أو تجاوزت الحد');
    for(final row in rows) {
      if(!RegExp(r'^[a-zA-Z0-9_-]{1,60}$').hasMatch(row['code']!) || !RegExp(r'^\d{1,6}$').hasMatch(row['sequence']!) || row['body']!.trim().isEmpty) {
        throw const FormatException('سجل تحديث غير صالح');
      }
    }
    return rows;
  }
  final texts=<String,List<Map<String,String>>>{};
  for(final row in strictRows(decode(words))) {
    texts.putIfAbsent(row['code']!,()=>[]).add({'sequence':row['sequence']!,'body':row['body']!});
  }
  final headings=<String,List<Map<String,String>>>{};
  if(files.containsKey('new_ar_words_h.txt')) {
    for(final row in strictRows(decode(files['new_ar_words_h.txt']!))) {
      final fields=row['body']!.split('^');
      if(fields.length<2)throw const FormatException('بيانات العناوين غير مكتملة');
      final title=cleanOriginalText(fields.first);
      final titleLines=title.split('\n');
      // Original main rows may have only title+date in one field and classification in the second.
      final date=fields.length>=3?fields[1].trim():titleLines.skip(1).join('\n').trim();
      final legacy=fields.last.trim();
      headings.putIfAbsent(row['code']!,()=>[]).add({'sequence':row['sequence']!,
        'title':titleLines.first.trim(),'date':date,'classification':legacy});
    }
  }
  final links=<String,Map<String,String>>{};
  for(final pair in [['new_s_link.txt','audio'],['new_v_link.txt','video']]) {
    final bytes=files[pair.first];if(bytes==null)continue;
    for(final line in const LineSplitter().convert(decode(bytes)).where((s)=>s.trim().isNotEmpty)) {
      final split=line.indexOf('^');
      if(split<1)throw const FormatException('صيغة روابط التحديث غير صالحة');
      final code=line.substring(0,split).trim(),value=line.substring(split+1).trim();
      if(value=='NA'||value.isEmpty)continue;
      final uri=Uri.tryParse(value);
      if(uri==null||!['http','https'].contains(uri.scheme)||uri.host.isEmpty)throw const FormatException('رابط وسائط غير صالح');
      links.putIfAbsent(code,()=>{})[pair.last]=value;
    }
  }
  final tags=<Map<String,String>>[];
  if(files.containsKey('my_tags.txt')) {
    for(final line in const LineSplitter().convert(decode(files['my_tags.txt']!)).where((s)=>s.trim().isNotEmpty)) {
      final fields=line.split('^');
      if(fields.length<4)throw const FormatException('صيغة الوسوم غير صالحة');
      tags.add({'code':fields[0].trim(),'title':cleanOriginalText(fields[2]),'tag':fields.sublist(3).join('^').trim()});
    }
  }
  final entries=<ImportEntry>[];
  for(final code in {...texts.keys,...headings.keys,...links.keys,...tags.map((r)=>r['code']!)}) {
    final chunks=texts[code]??[];
    final index=headings[code]??[];
    final main=index.where((h)=>h['sequence']=='000').firstOrNull;
    final first=chunks.where((p)=>p['sequence']=='000').firstOrNull;
    final lines=cleanOriginalText(first?['body']??'').split('\n');
    final title=main?['title']??lines.first;
    if(title.trim().isEmpty)continue;
    final date=main?['date']??(index.firstOrNull?['date']??lines.skip(1).join('\n').trim());
    final legacy=main?['classification']??index.firstOrNull?['classification']??'';
    entries.add(ImportEntry(code:code,title:title,date:date,legacy:legacy,
      audio:links[code]?['audio']??'',video:links[code]?['video']??'',
      type:catalog.types(legacy),occasion:catalog.occasionNames(legacy),year:catalog.years(date),
      headings:index,segments:chunks));
  }
  if(entries.isEmpty)throw const FormatException('التحديث لا يحتوي مواد صالحة');
  return OriginalUpdateBatch(entries,tags);
}
