import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'database.dart';

String normalizeArabic(String text) => text.toLowerCase()
    .replaceAll(RegExp(r'[\u064B-\u065F\u0670\u0640]'), '')
    .replaceAll(RegExp('[أإآٱ]'), 'ا').replaceAll('ى', 'ي')
    .replaceAll(RegExp(r'\s+'), ' ');

bool matchesArabicSearch(String text,String query,{String mode='all'}) {
  final needle=normalizeArabic(query.trim());
  if(needle.isEmpty)return false;
  final haystack=normalizeArabic(text);
  final words=needle.split(' ').where((word)=>word.isNotEmpty);
  return switch(mode) {
    'phrase'=>haystack.contains(needle),
    'any'=>words.any(haystack.contains),
    _=>words.every(haystack.contains),
  };
}

/// Map normalized matches back to original UTF-16 offsets. Highlighting must
/// never remove diacritics from the displayed/copied text or split surrogates.
List<({int start,int end})> arabicMatchRanges(String text,String query,{String mode='phrase'}) {
  if(query.trim().isEmpty)return [];
  final normalized=StringBuffer();
  final starts=<int>[],ends=<int>[];
  var offset=0,lastSpace=false;
  for(final rune in text.runes) {
    final character=String.fromCharCode(rune);
    final unit=normalizeArabic(character);
    final end=offset+character.length;
    if(unit.isEmpty) {
      if(ends.isNotEmpty)ends[ends.length-1]=end;
    } else if(unit==' '&&lastSpace) {
      ends[ends.length-1]=end;
    } else {
      normalized.write(unit);
      for(var i=0;i<unit.length;i++){starts.add(offset);ends.add(end);}
    }
    if(unit.isNotEmpty)lastSpace=unit==' ';
    offset=end;
  }
  final haystack=normalized.toString();
  final needle=normalizeArabic(query.trim());
  if(needle.isEmpty)return [];
  final terms=mode=='phrase'?[needle]:needle.split(' ').where((w)=>w.isNotEmpty).toSet();
  final ranges=<({int start,int end})>[];
  for(final term in terms) {
    for(var start=haystack.indexOf(term);start>=0;start=haystack.indexOf(term,start+term.length)) {
      ranges.add((start:starts[start],end:ends[start+term.length-1]));
    }
  }
  ranges.sort((a,b)=>a.start.compareTo(b.start));
  final merged=<({int start,int end})>[];
  for(final range in ranges) {
    if(merged.isNotEmpty&&range.start<=merged.last.end) {
      final previous=merged.removeLast();
      merged.add((start:previous.start,end:range.end>previous.end?range.end:previous.end));
    } else {merged.add(range);}
  }
  return merged;
}

String searchExcerpt(String text,String query,{String mode='all',int maxLength=230}) {
  final flat=text.replaceAll(RegExp(r'\s+'),' ');
  if(flat.length<=maxLength)return flat;
  final ranges=arabicMatchRanges(flat,query,mode:mode);
  var start=ranges.isEmpty?0:(ranges.first.start-60).clamp(0,flat.length-maxLength);
  var end=(start+maxLength).clamp(0,flat.length);
  // Keep UTF-16 surrogate pairs intact at snippet boundaries.
  if(start>0&&flat.codeUnitAt(start)>=0xDC00&&flat.codeUnitAt(start)<=0xDFFF)start--;
  if(end<flat.length&&flat.codeUnitAt(end)>=0xDC00&&flat.codeUnitAt(end)<=0xDFFF)end++;
  return '${start>0?'…':''}${flat.substring(start,end)}${end<flat.length?'…':''}';
}

class ReaderStore {
  ReaderStore(this.library);
  final LibraryDatabase library;
  Database get db => library.db;

  Future<void> initialize() async {
    await db.execute('CREATE TABLE IF NOT EXISTS reader_preferences(key TEXT PRIMARY KEY,value TEXT NOT NULL)');
    await db.execute('''CREATE TABLE IF NOT EXISTS reader_bookmarks(
      id INTEGER PRIMARY KEY AUTOINCREMENT,document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
      sequence TEXT NOT NULL DEFAULT '',collection TEXT NOT NULL DEFAULT 'علامات عامة',note TEXT NOT NULL DEFAULT '',
      created_at TEXT NOT NULL,UNIQUE(document_id,sequence,collection))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS reader_history(
      document_id TEXT PRIMARY KEY REFERENCES documents(id) ON DELETE CASCADE,
      sequence TEXT NOT NULL DEFAULT '',position REAL NOT NULL DEFAULT 0,opened_at TEXT NOT NULL)''');
    final done=await db.query('local_meta',where:'key=?',whereArgs:['v7_original_headings']);
    if(done.isEmpty){
      final rows=(jsonDecode(await rootBundle.loadString('assets/legacy/headings.json')) as List).cast<Map<String,dynamic>>();
      final ids=(await db.query('documents',columns:['id'])).map((r)=>r['id']).toSet();
      await db.transaction((tx) async {
        final batch=tx.batch();
        for(final r in rows){
          final id='arabic:${r['code']}';
          if(!ids.contains(id))continue;
          batch.insert('original_headings',{'document_id':id,'sequence':r['sequence'],'title':r['title'],
            'date_text':r['date'],'classification':r['classification']},conflictAlgorithm:ConflictAlgorithm.ignore);
        }
        await batch.commit(noResult:true);
        await tx.insert('local_meta',{'key':'v7_original_headings','value':DateTime.now().toIso8601String()});
      });
    }
  }

  Future<Map<String,String>> preferences() async => {
    for(final r in await db.query('reader_preferences'))r['key'].toString():r['value'].toString(),
  };
  Future<void> setPreference(String key,String value) async {
    await db.insert('reader_preferences',{'key':key,'value':value},conflictAlgorithm:ConflictAlgorithm.replace);
  }
  Future<void> remember(String id,{String sequence='',double position=0}) async {
    await db.insert('reader_history',{'document_id':id,'sequence':sequence,'position':position,
      'opened_at':DateTime.now().toUtc().toIso8601String()},conflictAlgorithm:ConflictAlgorithm.replace);
  }
  Future<Map<String,Object?>?> lastPosition(String id) async {
    final rows=await db.query('reader_history',where:'document_id=?',whereArgs:[id]);
    return rows.isEmpty?null:rows.first;
  }
  Future<List<Map<String,Object?>>> history() => db.rawQuery('''SELECT d.id,d.title,d.code,d.date_text,h.sequence,h.position,h.opened_at
    FROM reader_history h JOIN documents d ON d.id=h.document_id ORDER BY h.opened_at DESC''');
  Future<void> bookmark(String id,{String sequence='',String collection='علامات عامة',String note=''}) async {
    await db.insert('reader_bookmarks',{'document_id':id,'sequence':sequence,'collection':collection.trim().isEmpty?'علامات عامة':collection.trim(),
      'note':note,'created_at':DateTime.now().toUtc().toIso8601String()},conflictAlgorithm:ConflictAlgorithm.replace);
  }
  Future<void> removeBookmark(int id) async { await db.delete('reader_bookmarks',where:'id=?',whereArgs:[id]); }
  Future<List<Map<String,Object?>>> bookmarks({String? collection}) => db.rawQuery('''SELECT b.*,d.title,d.code,d.date_text,
    (SELECT body FROM segments WHERE document_id=b.document_id AND sequence=b.sequence ORDER BY LENGTH(body) DESC LIMIT 1) AS body
    FROM reader_bookmarks b JOIN documents d ON d.id=b.document_id
    ${collection==null?'':'WHERE b.collection=?'} ORDER BY b.id DESC''',collection==null?[]:[collection]);
  Future<String> bookmarkText() async => (await bookmarks()).map((b)=>'${b['collection']}\n${b['title']}\n${b['body']??''}\n${b['note']}').join('\n\n──────────\n\n');
  Future<List<Map<String,Object?>>> concepts({String query=''}) async {
    final rows=await db.rawQuery('''SELECT h.document_id,h.sequence,h.title,d.title AS document_title,d.code
      FROM original_headings h JOIN documents d ON d.id=h.document_id
      WHERE h.sequence<>'000' ORDER BY CAST(d.code AS INTEGER) DESC,CAST(h.sequence AS INTEGER)''');
    final q=normalizeArabic(query.trim());
    return q.isEmpty?rows:rows.where((r)=>normalizeArabic(r['title'].toString()).contains(q)).toList();
  }

  // SQLite LIKE does not normalize Arabic. Scan a bounded result window using
  // the same normalization for title, subtitles and actual paragraph content.
  // Query candidates in batches; never interpolate user input into SQL.
  Future<List<Map<String,Object?>>> search(String query,{String mode='all',String scope='all',String language='arabic',int limit=300,Set<String>? documentIds}) async {
    final normalized=normalizeArabic(query.trim());
    if(normalized.isEmpty||limit<=0||documentIds?.isEmpty==true)return [];
    final restriction=documentIds==null?'':' AND d.id IN (${List.filled(documentIds.length,'?').join(',')})';
    final scopeArgs=<Object?>[language,...?documentIds];
    bool matches(String text)=>matchesArabicSearch(text,query,mode:mode);
    final result=<Map<String,Object?>>[];
    final seen=<(String,String)>{};
    bool add(Map<String,Object?> row) {
      final key=(row['document_id'].toString(),row['sequence'].toString());
      if(!seen.add(key))return false;
      result.add(row);
      return true;
    }
    if(scope=='all'||scope=='title'){
      for(final d in await db.rawQuery('SELECT d.* FROM documents d WHERE d.kind=?$restriction ORDER BY CAST(d.code AS INTEGER) DESC',scopeArgs)){
        if(matches('${d['title']} ${d['subtitle']}')) {
          add({'document_id':d['id'],'sequence':'000','title':d['title'],
            'body':d['subtitle'],'document_title':d['title'],'code':d['code']});
        }
        if(result.length>=limit)return result;
      }
    }
    if((scope=='subtitle'||scope=='all')&&language=='arabic') {
      for(final row in await concepts()) {
        if((documentIds==null||documentIds.contains(row['document_id']))&&matches(row['title'].toString()))add(row);
        if(result.length>=limit)return result;
      }
    }
    if(scope=='all'||scope=='body'){
      var afterId=0;
      while(result.length<limit) {
        final rows=await db.rawQuery('''SELECT s.id AS segment_id,s.document_id,s.sequence,s.body,d.title AS document_title,d.code
          FROM segments s JOIN documents d ON d.id=s.document_id WHERE d.kind=?$restriction AND s.id>?
          ORDER BY s.id LIMIT 500''',[...scopeArgs,afterId]);
        for(final row in rows){
          if(matches(row['body'].toString())){
            add({...row,'title':row['document_title']});
            if(result.length>=limit)break;
          }
        }
        if(rows.length<500)break;
        afterId=rows.last['segment_id'] as int;
      }
    }
    return result;
  }
}
