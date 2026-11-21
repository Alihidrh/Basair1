import 'dart:io';
import 'dart:convert';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'model.dart';
import 'original_data.dart';

class LibraryDatabase {
  LibraryDatabase._(this.db,this.folder);
  final Database db;
  final Directory folder;
  static const String databaseFile='basair.sqlite';
  static const String legacyDatabaseFile='albaynat.sqlite';
  String get databasePath=>p.join(folder.path,databaseFile);
  String get downloadsPath=>p.join(folder.path,'staged_updates');

  // Windows path_provider derives its folder from executable version metadata.
  // Visible rebranding must never redirect an existing SQLite library. Prefer
  // published legacy locations, open in place, and never copy/merge live files.
  static Future<Directory> resolveWindowsSupportDirectory({
    required Directory roaming,
    required Directory currentSupport,
  }) async {
    final legacy = Directory(p.join(roaming.path, 'albaynat_true_rebuild'));
    final candidates = [
      legacy,
      Directory(p.join(roaming.path, 'com.example', 'albaynat_true_rebuild')),
      currentSupport,
      Directory(p.join(roaming.path, 'com.example', 'Basair')),
    ];
    for (final candidate in candidates) {
      if (await File(p.join(candidate.path, 'AlbaynatFlutterRebuiltV6', legacyDatabaseFile)).exists()) {
        return candidate;
      }
    }
    // A fixed location for new installations, independent of future branding.
    return legacy;
  }

  /// VACUUM INTO reads a consistent SQLite snapshot, including committed WAL.
  /// The old database is retained. A failed or interrupted copy never replaces
  /// the canonical file, and an existing Basair database is never overwritten.
  static Future<void> migrateLegacyDatabase(File source,File target) async {
    if(await target.exists())return;
    final temporary=File('${target.path}.migrating');
    if(await temporary.exists())await temporary.delete();
    final old=await databaseFactory.openDatabase(source.path,options:OpenDatabaseOptions(readOnly:true,singleInstance:false));
    try {
      await old.execute("VACUUM INTO '${temporary.path.replaceAll("'","''")}'");
    } finally {await old.close();}
    final check=await databaseFactory.openDatabase(temporary.path,options:OpenDatabaseOptions(readOnly:true,singleInstance:false));
    try {
      final result=await check.rawQuery('PRAGMA integrity_check');
      if(result.length!=1||result.single.values.first!='ok')throw StateError('تعذر التحقق من سلامة نسخة بصائر؛ بقيت القاعدة القديمة دون استبدال.');
      final tables=(await check.rawQuery("SELECT name FROM sqlite_master WHERE type='table'")).map((r)=>r['name']).toSet();
      if(!tables.containsAll({'documents','segments'}))throw StateError('القاعدة القديمة ليست مكتبة متوافقة؛ لم يتم استبدال بياناتك.');
    } finally {await check.close();}
    if(await target.exists()){await temporary.delete();return;}
    await temporary.rename(target.path);
  }

  static Future<LibraryDatabase> open({Directory? supportDirectory}) async {
    sqfliteFfiInit();
    databaseFactory=databaseFactoryFfi;
    final current=supportDirectory ?? await getApplicationSupportDirectory();
    var support=current;
    Directory? roamingRoot;
    if (supportDirectory == null && Platform.isWindows) {
      final roaming = Platform.environment['APPDATA'];
      if (roaming != null && roaming.isNotEmpty) {
        roamingRoot=Directory(roaming);
        support = await resolveWindowsSupportDirectory(
          roaming: Directory(roaming), currentSupport: support);
      }
    }
    final folder=Directory(p.join((roamingRoot??support).absolute.path,'Basair'));
    await folder.create(recursive:true);
    final target=File(p.join(folder.path,databaseFile));
    final gate=await File(p.join(folder.path,'.startup.lock')).open(mode:FileMode.append);
    await gate.lock(FileLock.blockingExclusive);
    try {
    if(!await target.exists()){
      final candidates=[support,current,if(roamingRoot!=null)...[Directory(p.join(roamingRoot.path,'albaynat_true_rebuild')),Directory(p.join(roamingRoot.path,'com.example','albaynat_true_rebuild')),Directory(p.join(roamingRoot.path,'com.example','Basair'))]];
      for(final oldSupport in candidates){final old=File(p.join(oldSupport.path,'AlbaynatFlutterRebuiltV6',legacyDatabaseFile));if(await old.exists()){await migrateLegacyDatabase(old,target);break;}}
    }
    if(!await target.exists()){
      final bytes=await rootBundle.load('assets/initial_data/bootstrap.sqlite.gz');
      final temporary=File('${target.path}.installing');
      try {
        final compressed=bytes.buffer.asUint8List(bytes.offsetInBytes,bytes.lengthInBytes);
        final sink=temporary.openWrite();
        try {
          Stream<List<int>> chunks() async* {
            const chunkSize=64*1024;
            for(var offset=0;offset<compressed.length;offset+=chunkSize){
              final end=(offset+chunkSize).clamp(0,compressed.length);
              yield compressed.sublist(offset,end);
            }
          }
          await sink.addStream(chunks().transform(gzip.decoder));
          await sink.flush();
        } finally {
          await sink.close();
        }
        await temporary.rename(target.path);
      } catch (_) {
        if(await temporary.exists())await temporary.delete();
        rethrow;
      }
    }
    } finally {await gate.unlock();await gate.close();}
    final db=await databaseFactory.openDatabase(target.path);
    await db.execute('PRAGMA foreign_keys = ON');
    final store=LibraryDatabase._(db,folder);
    try {
      await store._migrate();
      await store._recoverOriginalMetadata();
      return store;
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<void> _migrate() async {
    final oldCols=(await db.rawQuery('PRAGMA table_info(documents)'))
        .map((e)=>e['name'].toString()).toSet();
    for(final column in <String,String>{
      'subtitle':"TEXT NOT NULL DEFAULT ''",
      'date_text':"TEXT NOT NULL DEFAULT ''",
      'audio_url':"TEXT NOT NULL DEFAULT ''",
      'video_url':"TEXT NOT NULL DEFAULT ''",
      'legacy_classification':"TEXT NOT NULL DEFAULT ''",
    }.entries) {
      if(!oldCols.contains(column.key)){
        await db.execute('ALTER TABLE documents ADD COLUMN ${column.key} ${column.value}');
      }
    }
    await db.execute('''CREATE TABLE IF NOT EXISTS category_nodes(
      id INTEGER PRIMARY KEY AUTOINCREMENT,dimension TEXT NOT NULL,
      name TEXT NOT NULL,parent_id INTEGER REFERENCES category_nodes(id),
      UNIQUE(dimension,name,parent_id))''');
    await db.execute('''CREATE TABLE IF NOT EXISTS document_categories(
      document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
      category_id INTEGER NOT NULL REFERENCES category_nodes(id) ON DELETE CASCADE,
      PRIMARY KEY(document_id,category_id))''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_dc_category ON document_categories(category_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_doc_code ON documents(code)');
    await db.execute('''CREATE TABLE IF NOT EXISTS local_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL)''');
    await db.execute('''CREATE TABLE IF NOT EXISTS import_logs(
      id INTEGER PRIMARY KEY AUTOINCREMENT,created_at TEXT NOT NULL,
      source TEXT NOT NULL,summary TEXT NOT NULL)''');
    final done=await db.query('local_meta',where:'key=?',whereArgs:['v6_bootstrap'],limit:1);
    if(done.isNotEmpty)return;
    await db.transaction((txn) async {
      for(final t in ['محاضرات','دروس','كلمات','خطابات','لقاءات','مقابلات','أخرى']){
        await _findOrCreateCategory(txn,'type',t,null);
      }
      final lectures=await _findCategoryId(txn,'type','محاضرات',null);
      final lessons=await _findCategoryId(txn,'type','دروس',null);
      for(final name in ['سلسلة المحاضرات الرمضانية','سلسلة محاضرات الرسول والرسالة']){
        await _findOrCreateCategory(txn,'type',name,lectures);
      }
      for(final name in ['دروس عهد الإمام علي لمالك الأشتر','دروس وصية الإمام علي لابنه الحسن']){
        await _findOrCreateCategory(txn,'type',name,lessons);
      }
      for(final name in ['يوم القدس العالمي','ذكرى الهجرة','المولد النبوي الشريف','شهر رمضان']){
        await _findOrCreateCategory(txn,'occasion',name,null);
      }
      for(var year=1430;year<=1455;year++){
        await _findOrCreateCategory(txn,'year','$year',null);
      }
      final docs=await txn.query('documents',columns:['id','title','notes']);
      final headingRows=await txn.query('original_headings',where:'sequence=?',whereArgs:['000']);
      final headings=<String,Map<String,Object?>>{};
      for(final h in headingRows){headings[h['document_id'].toString()]=h;}
      final originalAudio=await txn.query('original_media_links');
      final media=<String,Map<String,Object?>>{};
      for(final item in originalAudio){media[item['document_id'].toString()]=item;}
      final originalTags=await txn.query('original_tags');
      final tagsByCode=<String,List<String>>{};
      for(final item in originalTags){
        tagsByCode.putIfAbsent(item['code'].toString(),()=>[]).add(item['tag'].toString());
      }
      final regex=RegExp(r'(?<!\d)14\d{2}(?!\d)');
      for(final item in docs){
        final id=item['id'].toString(),title=item['title'].toString();
        final code=id.split(':').last;
        final h=headings[id];
        final classification=h?['classification']?.toString()??'';
        final date=h?['date_text']?.toString()??'';
        final split=title.split('\n');
        final headline=split.first.trim();
        final sub=split.length>1?split.skip(1).join('\n').trim():(item['notes']?.toString()??'');
        final link=media[id];
        await txn.update('documents',{
          'title':headline,'subtitle':sub,'date_text':date,
          'audio_url':link?['audio_url']?.toString()??'',
          'video_url':link?['video_url']?.toString()??'',
          'legacy_classification':classification,
        },where:'id=?',whereArgs:[id]);
        final cleaned=classification.trim();
        String type='';
        if(cleaned.startsWith('محاضرات')||cleaned.startsWith('محاضرت')){type='محاضرات';}
        else if(cleaned.startsWith('دُروس')||cleaned.startsWith('دروس')){type='دروس';}
        else if(cleaned.startsWith('كلمات')){type='كلمات';}
        else if(cleaned.startsWith('خطابات')){type='خطابات';}
        else if(cleaned.startsWith('لقاءات')){type='لقاءات';}
        if(type.isNotEmpty){
          final cid=await _findCategoryId(txn,'type',type,null);
          if(cid!=null)await txn.insert('document_categories',{'document_id':id,'category_id':cid},conflictAlgorithm:ConflictAlgorithm.ignore);
        }
        final year=regex.firstMatch('$date\n$title')?.group(0);
        if(year!=null){
          final cid=await _findCategoryId(txn,'year',year,null);
          if(cid!=null)await txn.insert('document_categories',{'document_id':id,'category_id':cid},conflictAlgorithm:ConflictAlgorithm.ignore);
        }
        for(final tag in tagsByCode[code]??const <String>[]){
          if(tag.startsWith('المولد')){
            final cid=await _findCategoryId(txn,'occasion','المولد النبوي الشريف',null);
            if(cid!=null)await txn.insert('document_categories',{'document_id':id,'category_id':cid},conflictAlgorithm:ConflictAlgorithm.ignore);
          }
        }
      }
      await txn.insert('local_meta',{'key':'v6_bootstrap','value':DateTime.now().toIso8601String()},conflictAlgorithm:ConflictAlgorithm.replace);
    });
  }

  Future<void> _recoverOriginalMetadata() async {
    if((await db.query('local_meta',where:'key=?',whereArgs:['v8_metadata'])).isNotEmpty)return;
    final catalog=OriginalCatalog(jsonDecode(await rootBundle.loadString('assets/legacy/localization.json')) as Map<String,dynamic>);
    final recovered=(jsonDecode(await rootBundle.loadString('assets/legacy/headings.json')) as List).cast<Map<String,dynamic>>();
    await db.transaction((tx) async {
      final documents=await tx.query('documents');
      final known=documents.map((d)=>d['id']).toSet();
      final batch=tx.batch();
      for(final h in recovered) {
        final id='arabic:${h['code']}';
        if(!known.contains(id))continue;
        batch.insert('original_headings',{'document_id':id,'sequence':h['sequence'],'title':h['title'],
          'date_text':h['date'],'classification':h['classification']},conflictAlgorithm:ConflictAlgorithm.ignore);
      }
      await batch.commit(noResult:true);
      final indexes=<String,List<Map<String,Object?>>>{};
      for(final h in await tx.query('original_headings',orderBy:'CAST(sequence AS INTEGER)')) {
        indexes.putIfAbsent(h['document_id'].toString(),()=>[]).add(h);
      }
      final edited=(await tx.query('audit',columns:['detail'],where:'event=?',whereArgs:['save_document'])).map((r)=>r['detail']).toSet();
      for(final doc in documents) {
        final id=doc['id'].toString();
        final originalTitle=cleanOriginalText(doc['title'].toString()).split('\n');
        final raw=(await tx.query('segments',columns:['body'],where:'document_id=? AND sequence=?',whereArgs:[id,'000'],limit:1)).firstOrNull;
        final cover=cleanOriginalText(raw?['body']?.toString()??'').split('\n');
        final index=indexes[id]??[];
        final dated=index.where((h)=>h['date_text'].toString().trim().isNotEmpty).firstOrNull;
        final classified=index.where((h)=>h['classification'].toString().trim().isNotEmpty).firstOrNull;
        final date=doc['date_text'].toString().trim().isNotEmpty?doc['date_text'].toString():
          dated?['date_text']?.toString()??(originalTitle.length>1?originalTitle.skip(1).join('\n'):cover.skip(1).join('\n'));
        var legacy=doc['legacy_classification'].toString();
        if(legacy.isEmpty)legacy=classified?['classification']?.toString()??'';
        final values=<String,Object?>{};
        if(!edited.contains(id)) {
          if(originalTitle.length>1) {
            values['title']=originalTitle.first;
            if(doc['subtitle'].toString().isEmpty && originalTitle.skip(1).join('\n')!=date)values['subtitle']=originalTitle.skip(1).join('\n');
          }
          if(doc['date_text'].toString().isEmpty)values['date_text']=date;
        }
        if(doc['legacy_classification'].toString().isEmpty)values['legacy_classification']=legacy;
        if(values.isNotEmpty)await tx.update('documents',values,where:'id=?',whereArgs:[id]);
        // Add recovered links only; never clear user classifications during migration.
        final entry=ImportEntry(code:doc['code'].toString(),title:originalTitle.first,
          type:catalog.types(legacy),occasion:catalog.occasionNames(legacy),year:catalog.years(date));
        await _linkEntryCategories(tx,id,entry);
      }
      await tx.insert('local_meta',{'key':'v8_metadata','value':DateTime.now().toUtc().toIso8601String()});
    });
  }

  Future<void> _linkEntryCategories(DatabaseExecutor tx,String id,ImportEntry e) async {
    for(final dimension in ['type','occasion','year']) {
      final names=switch(dimension){'type'=>e.type,'occasion'=>e.occasion,_=>e.year};
      for(final path in names) {
        int? parent;
        for(final node in path.split('/').map((s)=>s.trim()).where((s)=>s.isNotEmpty)) {
          parent=await _findOrCreateCategory(tx,dimension,node,parent);
        }
        if(parent!=null)await tx.insert('document_categories',{'document_id':id,'category_id':parent},conflictAlgorithm:ConflictAlgorithm.ignore);
      }
    }
  }

  Future<int?> _findCategoryId(DatabaseExecutor tx,String dim,String name,int? parent) async {
    final found=await tx.rawQuery('SELECT id FROM category_nodes WHERE dimension=? AND name=? AND parent_id ${parent==null?'IS NULL':'=?'} LIMIT 1',
      parent==null?[dim,name]:[dim,name,parent]);
    return found.isEmpty?null:(found.first['id'] as int);
  }
  Future<int> _findOrCreateCategory(DatabaseExecutor tx,String dim,String name,int? parent) async {
    final id=await _findCategoryId(tx,dim,name,parent);
    if(id!=null)return id;
    return tx.insert('category_nodes',{'dimension':dim,'name':name,'parent_id':parent});
  }

  Future<List<Category>> categories() async {
    final rows=await db.rawQuery('''SELECT c.*,(
      SELECT COUNT(*) FROM document_categories dc WHERE dc.category_id=c.id) AS uses
      FROM category_nodes c ORDER BY c.dimension,c.name''');
    final data=<int,Map<String,Object?>>{};
    for(final row in rows){data[row['id'] as int]=row;}
    String path(int id,[Set<int>? visited]){
      final current=data[id];if(current==null)return '';
      final seen=visited??<int>{};if(!seen.add(id))return current['name'].toString();
      final parent=current['parent_id'] as int?;
      return parent==null?current['name'].toString():'${path(parent,seen)} / ${current['name']}';
    }
    return rows.map((e)=>Category(id:e['id'] as int,dimension:e['dimension'].toString(),
      name:e['name'].toString(),parentId:e['parent_id'] as int?,
      path:path(e['id'] as int),count:(e['uses'] as int?)??0)).toList();
  }

  Future<int> addCategory(String dimension,String name,{int? parent}) async {
    if(!['type','occasion','year'].contains(dimension))throw StateError('نوع تصنيف غير معروف');
    if(name.trim().isEmpty||name.length>150)throw StateError('اسم التصنيف غير صالح');
    if(parent!=null){
      final pRows=await db.query('category_nodes',where:'id=? AND dimension=?',whereArgs:[parent,dimension]);
      if(pRows.isEmpty)throw StateError('التصنيف الأب غير موجود أو لا ينتمي للقسم');
    }
    return db.transaction((tx)=>_findOrCreateCategory(tx,dimension,name.trim(),parent));
  }
  Future<void> renameCategory(int id,String name) async {
    if(name.trim().isEmpty)throw StateError('الاسم مطلوب');
    await db.update('category_nodes',{'name':name.trim()},where:'id=?',whereArgs:[id]);
  }
  Future<void> deleteCategory(int id) async {
    final used=_count(await db.rawQuery('SELECT COUNT(*) AS total FROM document_categories WHERE category_id=?',[id]));
    final children=_count(await db.rawQuery('SELECT COUNT(*) AS total FROM category_nodes WHERE parent_id=?',[id]));
    if(used>0||children>0)throw StateError('لا يمكن حذف تصنيف مستخدم أو له فروع. انقل الروابط أولًا.');
    await db.delete('category_nodes',where:'id=?',whereArgs:[id]);
  }

  Future<List<LibraryItem>> documents({String search='',int? type,int? occasion,int? year,
    int limit=250,int offset=0}) async {
    final filters=<String>['1=1'];final args=<Object?>[];
    if(search.trim().isNotEmpty){
      filters.add('''(d.code LIKE ? OR d.title LIKE ? OR d.subtitle LIKE ? OR EXISTS
        (SELECT 1 FROM segments s WHERE s.document_id=d.id AND s.body LIKE ?))''');
      args.addAll(List.filled(4,'%${search.trim()}%'));
    }
    final cats=await categories();
    for(final filter in [type,occasion,year]){
      if(filter==null)continue;
      final children=<int>{filter};
      bool changing=true;
      while(changing){
        changing=false;
        for(final c in cats){
          if(c.parentId!=null && children.contains(c.parentId) && children.add(c.id))changing=true;
        }
      }
      filters.add('EXISTS (SELECT 1 FROM document_categories dc WHERE dc.document_id=d.id AND dc.category_id IN (${List.filled(children.length,'?').join(',')}))');
      args.addAll(children);
    }
    args.addAll([limit,offset]);
    final rows=await db.rawQuery('''SELECT d.*,
      (SELECT COUNT(*) FROM segments s WHERE s.document_id=d.id) AS segment_total
      FROM documents d WHERE ${filters.join(' AND ')}
      ORDER BY (CASE WHEN d.code GLOB '[0-9]*' THEN CAST(d.code AS INTEGER) ELSE 0 END) DESC,d.code DESC LIMIT ? OFFSET ?''',args);
    final ids=rows.map((e)=>e['id'].toString()).toList();
    final relation=<String,List<Category>>{};
    if(ids.isNotEmpty){
      final r=await db.rawQuery('SELECT document_id,category_id FROM document_categories WHERE document_id IN (${List.filled(ids.length,'?').join(',')})',ids);
      final catById={for(final c in cats)c.id:c};
      for(final link in r){
        final cat=catById[link['category_id']];if(cat==null)continue;
        relation.putIfAbsent(link['document_id'].toString(),()=>[]).add(cat);
      }
    }
    return rows.map((row)=>LibraryItem(
      id:row['id'].toString(),code:row['code'].toString(),title:row['title'].toString(),
      subtitle:row['subtitle'].toString(),date:row['date_text'].toString(),
      audio:row['audio_url'].toString(),video:row['video_url'].toString(),
      language:row['kind'].toString(),legacy:row['legacy_classification'].toString(),
      segmentCount:(row['segment_total'] as int?)??0,
      categories:relation[row['id'].toString()]??const [],
    )).toList();
  }

  Future<LibraryItem?> documentById(String id) async {
    final rows=await db.query('documents',where:'id=?',whereArgs:[id],limit:1);
    if(rows.isEmpty)return null;
    final row=rows.single;
    final cats=await categories();
    final rel=await db.rawQuery('SELECT category_id FROM document_categories WHERE document_id=?',[id]);
    final map={for(final c in cats)c.id:c};
    final segments=await db.rawQuery('SELECT COUNT(*) AS n FROM segments WHERE document_id=?',[id]);
    return LibraryItem(id:id,code:row['code'].toString(),title:row['title'].toString(),
      subtitle:row['subtitle'].toString(),date:row['date_text'].toString(),audio:row['audio_url'].toString(),
      video:row['video_url'].toString(),language:row['kind'].toString(),legacy:row['legacy_classification'].toString(),
      segmentCount:segments.first['n'] as int, categories:[for(final r in rel)if(map.containsKey(r['category_id']))map[r['category_id']]!]);
  }
  Future<List<TextPart>> segments(String id) async {
    final rows=await db.rawQuery('''SELECT id,sequence,body,source FROM segments WHERE document_id=?
      ORDER BY CAST(sequence AS INTEGER),id''',[id]);
    return rows.map((e)=>TextPart(id:e['id'] as int,sequence:e['sequence'].toString(),
      body:e['body'].toString(),source:e['source'].toString())).toList();
  }
  Future<List<Map<String,Object?>>> headings(String id)=>db.query('original_headings',where:'document_id=?',whereArgs:[id],orderBy:'CAST(sequence AS INTEGER)');

  Future<void> saveDocument({String? originalId,required String code,required String title,
    required String subtitle,required String date,required String audio,required String video,
    String language='arabic',required Set<int> categoryIds}) async {
    if(code.trim().isEmpty||title.trim().isEmpty)throw StateError('الرقم والعنوان مطلوبان');
    final id=originalId??'$language:${code.trim()}';
    final now=DateTime.now().toUtc().toIso8601String();
    await db.transaction((tx) async {
      final exists=await tx.query('documents',columns:['id'],where:'id=?',whereArgs:[id]);
      if(exists.isEmpty){
        await tx.insert('documents',{'id':id,'code':code.trim(),'kind':language,'title':title.trim(),
          'subtitle':subtitle.trim(),'date_text':date.trim(),'audio_url':audio.trim(),'video_url':video.trim(),
          'notes':'','legacy_classification':'','created_at':now,'modified_at':now});
      }else{
        await tx.update('documents',{'title':title.trim(),'subtitle':subtitle.trim(),'date_text':date.trim(),
          'audio_url':audio.trim(),'video_url':video.trim(),'modified_at':now},where:'id=?',whereArgs:[id]);
      }
      await tx.delete('document_categories',where:'document_id=?',whereArgs:[id]);
      for(final cid in categoryIds){
        await tx.insert('document_categories',{'document_id':id,'category_id':cid},conflictAlgorithm:ConflictAlgorithm.ignore);
      }
      await tx.insert('audit',{'event':'save_document','detail':id,'happened_at':now});
    });
  }
  Future<void> deleteDocument(String id) async {
    await db.transaction((tx) async {
      await tx.delete('documents',where:'id=?',whereArgs:[id]);
      await tx.insert('audit',{'event':'delete_document','detail':id,'happened_at':DateTime.now().toUtc().toIso8601String()});
    });
  }
  Future<void> saveSegment(String documentId,{int? id,required String sequence,required String body}) async {
    if(sequence.trim().isEmpty)throw StateError('رقم المقطع مطلوب');
    final now=DateTime.now().toUtc().toIso8601String();
    if(id==null){
      await db.insert('segments',{'document_id':documentId,'sequence':sequence.trim(),
        'body':body,'raw_content':body,'source':'manual','modified_at':now});
    }else{
      await db.update('segments',{'sequence':sequence.trim(),'body':body,'source':'manual','modified_at':now},
        where:'id=? AND document_id=?',whereArgs:[id,documentId]);
    }
  }
  Future<void> deleteSegment(int id)=>db.delete('segments',where:'id=?',whereArgs:[id]).then((_){ });

  Future<int> bulkCategories(Set<String> docIds,int categoryId,{bool replaceDimension=false}) async {
    if(docIds.isEmpty)return 0;
    final dimensionRows=await db.query('category_nodes',columns:['dimension'],where:'id=?',whereArgs:[categoryId]);
    if(dimensionRows.isEmpty)throw StateError('التصنيف غير معروف');
    final dim=dimensionRows.first['dimension'].toString();
    await db.transaction((tx) async {
      for(final id in docIds){
        if(replaceDimension){
          await tx.rawDelete('''DELETE FROM document_categories WHERE document_id=? AND
            category_id IN (SELECT id FROM category_nodes WHERE dimension=?)''',[id,dim]);
        }
        await tx.insert('document_categories',{'document_id':id,'category_id':categoryId},conflictAlgorithm:ConflictAlgorithm.ignore);
      }
      await tx.insert('audit',{'event':'bulk_category','detail':'$categoryId × ${docIds.length}','happened_at':DateTime.now().toUtc().toIso8601String()});
    });
    return docIds.length;
  }

  Future<String> backup() async {
    final dir=Directory(p.join(folder.path,'backups'));await dir.create(recursive:true);
    final timestamp=DateTime.now().toIso8601String().replaceAll(RegExp(r'[:.]'),'_');
    final target=p.join(dir.path,'Basair_backup_$timestamp.sqlite');
    await db.execute("VACUUM INTO '${target.replaceAll("'","''")}'");
    return target;
  }

  Future<int> importEntries(List<ImportEntry> entries,{String source='manual',
    List<Map<String,String>> originalTags=const [],Map<String,String> metadata=const {}}) async {
    if(entries.length>15000)throw StateError('عدد مواد الاستيراد أكبر من الحد الآمن');
    var processed=0;
    final now=DateTime.now().toUtc().toIso8601String();
    await db.transaction((tx) async {
      for(final e in entries){
        if(e.code.isEmpty||e.title.isEmpty)continue;
        final id='${e.language}:${e.code}';
        final exists=await tx.query('documents',columns:['id'],where:'id=?',whereArgs:[id]);
        if(exists.isEmpty){
          await tx.insert('documents',{'id':id,'code':e.code,'kind':e.language,'title':e.title,
            'subtitle':e.subtitle,'date_text':e.date,'audio_url':e.audio,'video_url':e.video,
            'notes':'','legacy_classification':e.legacy,'created_at':now,'modified_at':now});
        }else{
          // Only fill missing metadata; preserve users' edits on existing materials.
          final previous=(await tx.query('documents',where:'id=?',whereArgs:[id])).single;
          final update=<String,Object?>{'modified_at':now};
          for(final field in <String,String>{'title':e.title,'subtitle':e.subtitle,'date_text':e.date,
            'audio_url':e.audio,'video_url':e.video,'legacy_classification':e.legacy}.entries){
            if((previous[field.key]??'').toString().trim().isEmpty && field.value.isNotEmpty){
              update[field.key]=field.value;
            }
          }
          await tx.update('documents',update,where:'id=?',whereArgs:[id]);
        }
        await _linkEntryCategories(tx,id,e);
        for(final h in e.headings) {
          if((h['sequence']??'').isEmpty||(h['title']??'').isEmpty)continue;
          await tx.insert('original_headings',{'document_id':id,'sequence':h['sequence'],
            'title':h['title'],'date_text':h['date']??'','classification':h['classification']??e.legacy},conflictAlgorithm:ConflictAlgorithm.ignore);
        }
        for(final part in e.segments.take(2000)){
          final seq=part['sequence']??'',body=part['body']??'';
          if(seq.isEmpty||body.length>1000000)continue;
          final prior=await tx.rawQuery('SELECT id FROM segments WHERE document_id=? AND sequence=? LIMIT 1',[id,seq]);
          if(prior.isEmpty){
            await tx.insert('segments',{'document_id':id,'sequence':seq,'body':body,
              'raw_content':body,'source':'import','modified_at':now});
          }
        }
        processed++;
      }
      for(final tag in originalTags) {
        if((tag['code']??'').isEmpty||(tag['tag']??'').isEmpty)continue;
        if((await tx.query('original_tags',where:'code=? AND tag=?',whereArgs:[tag['code'],tag['tag']],limit:1)).isEmpty) {
          await tx.insert('original_tags',{'code':tag['code'],'title':tag['title']??'','tag':tag['tag']});
        }
      }
      for(final entry in metadata.entries) {
        await tx.insert('local_meta',{'key':entry.key,'value':entry.value},conflictAlgorithm:ConflictAlgorithm.replace);
      }
      await tx.insert('import_logs',{'created_at':now,'source':source,'summary':'$processed materials'});
    });
    return processed;
  }

  Future<List<Map<String,Object?>>> legacyGroups() async {
    final legacy=await db.rawQuery('''SELECT legacy_classification AS legacy,COUNT(*) AS n
      FROM documents WHERE legacy_classification <> ''
      GROUP BY legacy_classification ORDER BY n DESC''');
    final userTags=await db.rawQuery('''SELECT t.tag AS legacy, COUNT(DISTINCT d.id) AS n FROM original_tags t
      JOIN documents d ON d.code=t.code
      GROUP BY t.tag ORDER BY n DESC''');
    final compiledTags=await db.rawQuery('''SELECT t.name AS legacy,COUNT(DISTINCT dt.document_id) AS n
      FROM tags t JOIN document_tags dt ON dt.tag_id=t.id
      GROUP BY t.id ORDER BY n DESC''');
    return [for(final row in legacy){'legacy':row['legacy'],'n':row['n'],'origin':'classification'},
      for(final row in userTags){'legacy':row['legacy'],'n':row['n'],'origin':'user_tag'},
      for(final row in compiledTags){'legacy':row['legacy'],'n':row['n'],'origin':'compiled_tag'}];
  }

  Future<int> mapLegacyCategory(String legacy,String origin,int categoryId) async {
    final rows=origin=='user_tag'
      ? await db.rawQuery('''SELECT DISTINCT d.id FROM documents d JOIN original_tags t
         ON t.code=d.code WHERE t.tag=?''',[legacy])
      : origin=='compiled_tag'
        ? await db.rawQuery('''SELECT DISTINCT dt.document_id AS id FROM document_tags dt
            JOIN tags t ON t.id=dt.tag_id WHERE t.name=?''',[legacy])
        : await db.query('documents',columns:['id'],where:'legacy_classification=?',whereArgs:[legacy]);
    return bulkCategories(rows.map((e)=>e['id'].toString()).toSet(),categoryId);
  }
  Future<int> importOriginalTagRows(List<Map<String,String>> rows) async {
    var n=0;
    await db.transaction((tx)async{
      for(final r in rows){
        final code=r['code']??'', tag=r['tag']??'',title=r['title']??'';
        if(code.isEmpty||tag.isEmpty)continue;
        final old=await tx.query('original_tags',columns:['code'],
          where:'code=? AND tag=?',whereArgs:[code,tag],limit:1);
        if(old.isNotEmpty)continue;
        await tx.insert('original_tags',{'code':code,'title':title,'tag':tag});n++;
      }
    });
    return n;
  }

  int _count(List<Map<String,Object?>> rows){
    if(rows.isEmpty)return 0;
    final value=rows.first.values.first;
    return value is num?value.toInt():int.tryParse('$value')??0;
  }

  Future<Map<String,int>> statistics() async {
    final map=<String,int>{};
    for(final table in ['documents','segments','category_nodes','document_categories']){
      map[table]=_count(await db.rawQuery('SELECT COUNT(*) AS total FROM $table'));
    }
    return map;
  }
  Future<void> close()=>db.close();
}
