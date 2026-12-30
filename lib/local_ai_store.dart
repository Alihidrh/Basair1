import 'dart:convert';
import 'dart:isolate';
import 'local_ai_search.dart';
import 'ai_scope.dart';
import 'ai_runtime_identity.dart';
import 'ai_answer_segments.dart' show StructuredAnswer;
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'database.dart';
import 'original_data.dart';
import 'reader_store.dart' show normalizeArabic;

import 'ai_source.dart';
export 'ai_source.dart' show AiSource;

const semanticModelId='qwen3-embedding-0.6b-q8_0-1024-chunk650-v1';

List<String> semanticChunks(String input,{int size=650,int overlap=80}) {
  if(size<2||overlap<0||overlap>=size)throw ArgumentError('Invalid chunk bounds');
  final text=cleanOriginalText(input).trim();
  if(text.isEmpty)return [];
  final runes=text.runes.toList();
  final chunks=<String>[];
  for(var start=0;start<runes.length;) {
    var end=math.min(start+size,runes.length);
    if(end<runes.length) {
      for(var i=end;i>start+size~/2;i--) {
        if(runes[i-1]==32||runes[i-1]==10){end=i;break;}
      }
    }
    chunks.add(String.fromCharCodes(runes.sublist(start,end)).trim());
    if(end==runes.length)break;
    start=math.max(start+1,end-overlap);
  }
  return chunks;
}

List<double> unitVector(List<double> input) {
  if(input.isEmpty||input.any((v)=>!v.isFinite))throw const FormatException('متجه دلالي غير صالح');
  final norm=math.sqrt(input.fold<double>(0,(a,b)=>a+b*b));
  if(norm<1e-12)throw const FormatException('متجه دلالي صفري');
  return input.map((v)=>v/norm).toList();
}
Uint8List encodeVector(List<double> vector) {
  final data=ByteData(vector.length*4);
  for(var i=0;i<vector.length;i++){data.setFloat32(i*4,vector[i],Endian.little);}
  return data.buffer.asUint8List();
}
List<double> decodeVector(Uint8List bytes) {
  if(bytes.length%4!=0)throw const FormatException('فهرس دلالي تالف');
  final data=ByteData.sublistView(bytes);
  return List.generate(bytes.length~/4,(i)=>data.getFloat32(i*4,Endian.little));
}

/// Immutable transaction snapshot used to reject stale chat writers.
class AiChatSnapshot {
  AiChatSnapshot._(this.session, this.encodedContext, List<Map<String, Object?>> rows)
      : messages = List.unmodifiable(rows.map((row) => Map<String, Object?>.unmodifiable(row)));
  final int? session;
  final String encodedContext;
  final List<Map<String, Object?>> messages;
  Map<String, dynamic> get context => LocalAiStore.decodeChatContext(encodedContext);
  String? get runtimeIdentity => parseChatRuntimeIdentity(context[chatRuntimeContextKey]);
}

/// Readiness of the persisted lexical index; only the owner may explicitly
/// prepare a missing index. Invalid existing state is never rebuilt silently.
enum BridgeLexicalReadiness { ready, needsPreparation, unavailable }

class LocalAiStore {
  LocalAiStore(this.library);
  final LibraryDatabase library;
  Database get db=>library.db;
  bool _initialized=false;
  /// Allows the opt-in research bridge to refuse uninitialized stores without writes.
  bool get initializedForResearchBridge=>_initialized;
  final _worker=AiVectorWorker();
  String lastSearchInfo='';
  void closeSearch()=>_worker.close();
  Future<void> initialize() async {
    if(_initialized)return;
    await db.execute('''CREATE TABLE IF NOT EXISTS ai_indexed(
      segment_id INTEGER PRIMARY KEY REFERENCES segments(id) ON DELETE CASCADE,
      document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
      model TEXT NOT NULL,indexed_at TEXT NOT NULL)''');
    await db.execute('''CREATE TABLE IF NOT EXISTS ai_vectors(
      id INTEGER PRIMARY KEY AUTOINCREMENT,segment_id INTEGER NOT NULL REFERENCES ai_indexed(segment_id) ON DELETE CASCADE,
      part INTEGER NOT NULL,body TEXT NOT NULL,vector BLOB NOT NULL,UNIQUE(segment_id,part))''');
    await db.execute('''CREATE TRIGGER IF NOT EXISTS ai_invalidate_segment AFTER UPDATE OF body,sequence,document_id ON segments
      BEGIN DELETE FROM ai_indexed WHERE segment_id=OLD.id; END''');
    await db.execute('''CREATE TRIGGER IF NOT EXISTS ai_invalidate_document AFTER UPDATE OF title,subtitle,date_text ON documents
      BEGIN DELETE FROM ai_indexed WHERE document_id=OLD.id; END''');
    await db.execute('''CREATE TABLE IF NOT EXISTS ai_sessions(
      id INTEGER PRIMARY KEY AUTOINCREMENT,title TEXT NOT NULL,created_at TEXT NOT NULL)''');
    await db.execute('''CREATE TABLE IF NOT EXISTS ai_messages(
      id INTEGER PRIMARY KEY AUTOINCREMENT,session_id INTEGER NOT NULL REFERENCES ai_sessions(id) ON DELETE CASCADE,
      role TEXT NOT NULL,content TEXT NOT NULL,sources TEXT NOT NULL DEFAULT '[]',created_at TEXT NOT NULL)''');
    await db.execute('''CREATE TABLE IF NOT EXISTS ai_pending_vectors(
      segment_id INTEGER NOT NULL REFERENCES segments(id) ON DELETE CASCADE,document_id TEXT NOT NULL,
      part INTEGER NOT NULL,body TEXT NOT NULL,model TEXT NOT NULL,vector BLOB NOT NULL,PRIMARY KEY(segment_id,part))''');
    await db.execute('''CREATE TRIGGER IF NOT EXISTS ai_pending_segment AFTER UPDATE OF body,sequence,document_id ON segments
      BEGIN DELETE FROM ai_pending_vectors WHERE segment_id=OLD.id; END''');
    await db.execute('''CREATE TRIGGER IF NOT EXISTS ai_pending_document AFTER UPDATE OF title,subtitle,date_text ON documents
      BEGIN DELETE FROM ai_pending_vectors WHERE document_id=OLD.id; END''');
    await db.execute('CREATE TABLE IF NOT EXISTS ai_search_revision(id INTEGER PRIMARY KEY,value INTEGER NOT NULL)');
    await db.rawInsert('INSERT OR IGNORE INTO ai_search_revision(id,value) VALUES(1,0)');
    for(final event in ['INSERT','UPDATE','DELETE']){
      await db.execute('CREATE TRIGGER IF NOT EXISTS ai_vector_revision_$event AFTER $event ON ai_vectors BEGIN UPDATE ai_search_revision SET value=value+1 WHERE id=1; END');
    }
    await db.delete('ai_indexed',where:'model<>?',whereArgs:[semanticModelId]);
    await db.delete('ai_pending_vectors',where:'model<>?',whereArgs:[semanticModelId]);
    final cols=(await db.rawQuery('PRAGMA table_info(ai_sessions)')).map((r)=>r['name']).toSet();
    if(!cols.contains('context'))await db.execute("ALTER TABLE ai_sessions ADD COLUMN context TEXT NOT NULL DEFAULT '{}'");
    // IA-28: the structured answer (typed segments / the parse failure) of a chat message, additive and nullable:
    // existing rows and databases keep working and simply have no structured answer.
    final messageCols=(await db.rawQuery('PRAGMA table_info(ai_messages)')).map((r)=>r['name']).toSet();
    if(!messageCols.contains('structured'))await db.execute('ALTER TABLE ai_messages ADD COLUMN structured TEXT');
    await db.execute('CREATE TABLE IF NOT EXISTS ai_corpus_revision(id INTEGER PRIMARY KEY,value INTEGER NOT NULL)');
    await db.rawInsert('INSERT OR IGNORE INTO ai_corpus_revision VALUES(1,0)');
    for(final table in ['segments','documents','document_categories','category_nodes']){for(final event in ['INSERT','UPDATE','DELETE']){await db.execute('CREATE TRIGGER IF NOT EXISTS ai_corpus_${table}_$event AFTER $event ON $table BEGIN UPDATE ai_corpus_revision SET value=value+1 WHERE id=1; END');}}
    _initialized=true;
  }
  bool? ftsAvailable;

  /// Recover an already prepared index after reopening Basair, with reads only.
  /// Check the marker, FTS schema, maintenance triggers and a real FTS query.
  /// No model load, index rebuild or write is performed by this method.
  Future<BridgeLexicalReadiness> inspectBridgeLexicalReadiness() async {
    if (!_initialized || ftsAvailable == false) {
      return BridgeLexicalReadiness.unavailable;
    }
    try {
      final ready = await db.query('local_meta', columns: ['value'],
          where: 'key=?', whereArgs: ['ai_fts_v1_ready']);
      if (ready.isEmpty) return BridgeLexicalReadiness.needsPreparation;
      if (ready.length != 1 || ready.single['value'] != '1') {
        return BridgeLexicalReadiness.unavailable;
      }
      final rows = await db.rawQuery(
          "SELECT name,type FROM sqlite_master WHERE name IN ('ai_fts_v1','ai_fts_insert','ai_fts_update','ai_fts_delete','ai_fts_title')");
      final found = {for (final row in rows) row['name']: row['type']};
      if (found['ai_fts_v1'] != 'table' ||
          !['ai_fts_insert','ai_fts_update','ai_fts_delete','ai_fts_title']
              .every((name) => found[name] == 'trigger')) {
        return BridgeLexicalReadiness.unavailable;
      }
      await db.rawQuery(
          'SELECT rowid FROM ai_fts_v1 WHERE ai_fts_v1 MATCH ? LIMIT 1',
          ['"basair_bridge_readiness"']);
      // An existing marker with empty FTS but nonempty corpus is not ready.
      final corpus = await db.rawQuery('SELECT id FROM segments LIMIT 1');
      final indexed = await db.rawQuery('SELECT rowid FROM ai_fts_v1 LIMIT 1');
      if (corpus.isNotEmpty && indexed.isEmpty) {
        return BridgeLexicalReadiness.unavailable;
      }
      ftsAvailable = true;
      return BridgeLexicalReadiness.ready;
    } on DatabaseException {
      return BridgeLexicalReadiness.unavailable;
    }
  }

  Future<void> ensureLexicalIndex() async {
    if(ftsAvailable!=null)return;
    String textSql(String value) {
      for(final c in ['أ','إ','آ','ٱ']) {value="replace($value,'$c','ا')";}
      value="replace($value,'ى','ي')";
      for(final rune in [...List.generate(21,(i)=>0x64b+i),0x670,0x640]) {
        value="replace($value,'${String.fromCharCode(rune)}','')";
      }
      return 'lower($value)';
    }
    try {
      await db.transaction((tx) async {
        await tx.execute("CREATE VIRTUAL TABLE IF NOT EXISTS ai_fts_v1 USING fts5(title,body,tokenize='unicode61')");
        final title=textSql('(SELECT title FROM documents WHERE id=NEW.document_id)');
        final body=textSql('NEW.body');
        await tx.execute('CREATE TRIGGER IF NOT EXISTS ai_fts_insert AFTER INSERT ON segments BEGIN INSERT INTO ai_fts_v1(rowid,title,body) VALUES(NEW.id,$title,$body); END');
        await tx.execute('CREATE TRIGGER IF NOT EXISTS ai_fts_update AFTER UPDATE OF body,document_id ON segments BEGIN DELETE FROM ai_fts_v1 WHERE rowid=OLD.id; INSERT INTO ai_fts_v1(rowid,title,body) VALUES(NEW.id,$title,$body); END');
        await tx.execute('CREATE TRIGGER IF NOT EXISTS ai_fts_delete AFTER DELETE ON segments BEGIN DELETE FROM ai_fts_v1 WHERE rowid=OLD.id; END');
        await tx.execute('CREATE TRIGGER IF NOT EXISTS ai_fts_title AFTER UPDATE OF title ON documents BEGIN UPDATE ai_fts_v1 SET title=${textSql('NEW.title')} WHERE rowid IN (SELECT id FROM segments WHERE document_id=NEW.id); END');
        final ready=await tx.query('local_meta',where:'key=?',whereArgs:['ai_fts_v1_ready']);
        if(ready.isEmpty) {
          await tx.delete('ai_fts_v1');
          await tx.execute('INSERT INTO ai_fts_v1(rowid,title,body) SELECT s.id,${textSql('d.title')},${textSql('s.body')} FROM segments s JOIN documents d ON d.id=s.document_id');
          await tx.insert('local_meta',{'key':'ai_fts_v1_ready','value':'1'});
        }
      });
      ftsAvailable=true;
    } on DatabaseException catch(e) {
      if(!e.toString().contains('no such module: fts5'))rethrow;
      ftsAvailable=false; // The existing full lexical scan remains available.
    }
  }
  Future<List<Map<String,Object?>>> lexicalCandidates(String query,{List<String>? documentIds,int limit=96}) async {
    await ensureLexicalIndex();
    if(ftsAvailable!=true||limit<=0)return [];
    final terms=normalizeArabic(query).split(RegExp(r'[^\u0621-\u064Aa-z0-9]+')).where((t)=>t.length>1).toSet().take(24);
    if(terms.isEmpty)return [];
    // Quoted individual tokens prevent user text becoming an FTS expression.
    final match=terms.map((t)=>'"$t"').join(' OR ');
    return db.rawQuery('SELECT s.id,s.document_id,s.sequence,s.body,d.title,d.date_text FROM ai_fts_v1 JOIN segments s ON s.id=ai_fts_v1.rowid JOIN documents d ON d.id=s.document_id WHERE ai_fts_v1 MATCH ?${scopeSql(documentIds)} ORDER BY bm25(ai_fts_v1,2.0,1.0),s.id LIMIT ?',[match,...scopeArgs(documentIds),limit.clamp(1,384)]);
  }
  Future<Map<int,List<double>>> partialVectors(int segment,List<String> chunks) async {
    final rows=await db.query('ai_pending_vectors',where:'segment_id=? AND model=?',whereArgs:[segment,semanticModelId]);
    return {for(final row in rows)if((row['part'] as int)<chunks.length&&row['body']==chunks[row['part'] as int])row['part'] as int:decodeVector(row['vector'] as Uint8List)};
  }
  Future<bool> savePartial(Map<String,Object?> original,Map<int,({String body,List<double> vector})> values) async=>db.transaction((tx) async {
    final fresh=await tx.rawQuery('SELECT s.body,s.sequence,s.document_id,d.title,d.date_text FROM segments s JOIN documents d ON d.id=s.document_id WHERE s.id=?',[original['id']]);
    if(fresh.isEmpty||['body','sequence','document_id','title','date_text'].any((k)=>fresh.single[k]!=original[k]))return false;
    final batch=tx.batch();
    for(final entry in values.entries){
      if(entry.value.vector.length!=1024)throw const FormatException('أبعاد دفعة غير متوافقة');
      batch.insert('ai_pending_vectors',{'segment_id':original['id'],'document_id':original['document_id'],'part':entry.key,'body':entry.value.body,
        'model':semanticModelId,'vector':encodeVector(unitVector(entry.value.vector))},conflictAlgorithm:ConflictAlgorithm.replace);
    }
    await batch.commit(noResult:true);return true;
  });
  Future<({int total,int indexed,int chunks})> counts({List<String>? documentIds}) async {
    final clause=scopeSql(documentIds),args=scopeArgs(documentIds);
    Future<int> count(String sql,List<Object?> values) async=>(await db.rawQuery(sql,values)).single['n'] as int;
    return (total:await count('SELECT COUNT(*) n FROM segments s WHERE 1=1$clause',args),
      indexed:await count('SELECT COUNT(*) n FROM ai_indexed a JOIN segments s ON s.id=a.segment_id WHERE a.model=?$clause',[semanticModelId,...args]),
      chunks:await count('SELECT COUNT(*) n FROM ai_vectors v JOIN segments s ON s.id=v.segment_id WHERE 1=1$clause',args));
  }
  Future<List<Map<String,Object?>>> pending({int limit=20})=>db.rawQuery('''
    SELECT s.id,s.body,s.document_id,s.sequence,d.title,d.date_text FROM segments s JOIN documents d ON d.id=s.document_id
    LEFT JOIN ai_indexed a ON a.segment_id=s.id WHERE a.segment_id IS NULL ORDER BY s.id LIMIT ?''',[limit]);
  Future<bool> saveVectors(Map<String,Object?> original,List<String> chunks,List<List<double>> vectors) async {
    if(chunks.length!=vectors.length)throw ArgumentError('Vector count mismatch');
    if(vectors.any((v)=>v.length!=1024))throw const FormatException('أبعاد فهرس غير متوافقة');
    return db.transaction((tx) async {
      final fresh=await tx.rawQuery('''SELECT s.body,s.sequence,s.document_id,d.title,d.date_text FROM segments s
        JOIN documents d ON d.id=s.document_id WHERE s.id=?''',[original['id']]);
      if(fresh.isEmpty||['body','sequence','document_id','title','date_text'].any((k)=>fresh.single[k]!=original[k]))return false;
      await tx.delete('ai_indexed',where:'segment_id=?',whereArgs:[original['id']]);
      await tx.insert('ai_indexed',{'segment_id':original['id'],'document_id':original['document_id'],
        'model':semanticModelId,'indexed_at':DateTime.now().toUtc().toIso8601String()});
      final batch=tx.batch();
      for(var i=0;i<chunks.length;i++) {
        batch.insert('ai_vectors',{'segment_id':original['id'],'part':i,'body':chunks[i],'vector':encodeVector(unitVector(vectors[i]))});
      }
      await batch.commit(noResult:true);
      await tx.delete('ai_pending_vectors',where:'segment_id=?',whereArgs:[original['id']]);
      return true;
    });
  }
  Future<void> clearIndex() async {await db.transaction((tx) async {await tx.delete('ai_indexed');await tx.delete('ai_pending_vectors');});}

  Future<String> _revision() async=>(await db.rawQuery('SELECT value FROM ai_search_revision WHERE id=1')).single['value'].toString();
  /// Exact retrieval remains compatible with V9 vectors; no re-embedding needed.
  /// Only winning text rows are fetched. Math/cache live outside the UI isolate.
  Future<List<AiSource>> nearest(List<double> query,{int limit=10,bool Function()? cancelled,int cacheMegabytes=64,List<String>? documentIds}) async {
    if(limit<=0)return [];
    final q=unitVector(query);
    if(q.length!=1024)throw const FormatException('أبعاد الاستعلام غير متوافقة');
    final timer=Stopwatch()..start();final revision=await _revision();
    final begin=await _worker.request({'op':'begin','documentIds':documentIds,'query':q,'limit':limit,'version':revision,'capacity':cacheMegabytes.clamp(0,256)*1024*1024});
    var after=begin['after'] as int,loaded=0;
    if(begin['complete']!=true){while(true) {
      if(cancelled?.call()==true)throw StateError('أُوقف البحث الدلالي');
      final rows=await db.rawQuery('''SELECT v.id,v.vector,s.id AS segment_id,s.document_id,s.sequence FROM ai_vectors v
        JOIN ai_indexed a ON a.segment_id=v.segment_id JOIN segments s ON s.id=a.segment_id
        WHERE v.id>? AND a.model=? ORDER BY v.id LIMIT 512''',[after,semanticModelId]);
      if(rows.isEmpty)break;
      final vectors=BytesBuilder(copy:false);final ids=<int>[],keys=<String>[];
      for(final row in rows){
        final data=row['vector'] as Uint8List;
        if(data.length!=4096)throw const FormatException('أبعاد الفهرس تالفة؛ أعد الفهرسة');
        ids.add(row['id'] as int);keys.add(jsonEncode([row['document_id'],row['sequence'],row['segment_id']]));vectors.add(data);
      }
      await _worker.request({'op':'page','ids':ids,'keys':keys,'vectors':TransferableTypedData.fromList([vectors.takeBytes()])});
      loaded+=rows.length;after=rows.last['id'] as int;
      if(rows.length<512)break;
    }}
    final end=await _worker.request({'op':'finish'});
    if(cancelled?.call()==true)throw StateError('أُوقف البحث الدلالي');
    if(await _revision()!=revision)throw StateError('تغير الفهرس أثناء البحث؛ أعد السؤال للحصول على مصادر حديثة.');
    final winners=(end['results'] as List).cast<Map>();
    lastSearchInfo='بحث متجهي ${timer.elapsedMilliseconds} ms؛ قرئت $loaded متجهات من SQLite؛ cache ${end['cachedBytes']} بايت';
    if(winners.isEmpty)return [];
    final rows=await db.rawQuery('''SELECT v.id,s.id AS segment_id,s.body,s.document_id,s.sequence,d.title,d.date_text FROM ai_vectors v
      JOIN segments s ON s.id=v.segment_id JOIN documents d ON d.id=s.document_id
      WHERE v.id IN (${List.filled(winners.length,'?').join(',')})''',winners.map((w)=>w['id']).toList());
    final byId={for(final row in rows)row['id']:row};
    return [for(final winner in winners)if(byId.containsKey(winner['id']))
      AiSource(segmentId:byId[winner['id']]!['segment_id'] as int,documentId:byId[winner['id']]!['document_id'] as String,sequence:byId[winner['id']]!['sequence'] as String,
        title:byId[winner['id']]!['title'] as String,body:byId[winner['id']]!['body'] as String,
        date:byId[winner['id']]!['date_text'] as String,score:(winner['score'] as num).toDouble())];
  }
  static Map<String, dynamic> decodeChatContext(String raw) {
    final value = jsonDecode(raw);
    if (value is! Map<String, dynamic>) {
      throw const FormatException('سياق المحادثة المحفوظ غير صالح؛ لم يُحذف');
    }
    parseChatRuntimeIdentity(value[chatRuntimeContextKey]);
    return value;
  }

  Future<AiChatSnapshot> _chatSnapshot(DatabaseExecutor tx, int session) async {
    final rows = await tx.query('ai_sessions', columns: ['context'], where: 'id=?', whereArgs: [session]);
    if (rows.isEmpty) throw StateError('المحادثة غير موجودة؛ لم تُنشأ بديلة');
    final raw = rows.single['context'] as String;
    decodeChatContext(raw);
    return AiChatSnapshot._(session, raw, await tx.query('ai_messages', where: 'session_id=?', whereArgs: [session], orderBy: 'id'));
  }

  Future<AiChatSnapshot> chatSnapshot(int? session) async {
    if (session == null) return AiChatSnapshot._(null, '{}', const []);
    return db.transaction((tx) => _chatSnapshot(tx, session));
  }

  Future<void> _checkChatSnapshot(DatabaseExecutor tx, AiChatSnapshot expected) async {
    if (expected.session == null) return;
    final fresh = await _chatSnapshot(tx, expected.session!);
    if (fresh.encodedContext != expected.encodedContext || jsonEncode(fresh.messages) != jsonEncode(expected.messages)) {
      throw StateError('تغير سجل المحادثة أثناء الطلب؛ لم تُضف نتيجة إلى سجل مختلف');
    }
  }

  /// Identity/context and the first user message are committed together.
  Future<AiChatSnapshot> beginChatTurn(AiChatSnapshot expected, {
    required String title, required String content,
    required Map<String, dynamic> context, required String? runtimeIdentity,
    required void Function() checkCancelled,
  }) => db.transaction((tx) async {
    checkCancelled();
    await _checkChatSnapshot(tx, expected);
    final saved = expected.runtimeIdentity;
    parseChatRuntimeIdentity(runtimeIdentity);
    if ((saved != null && saved != runtimeIdentity) ||
        (saved == null && runtimeIdentity != null && expected.messages.isNotEmpty)) {
      throw StateError('لا إعادة ختم لمحادثة قديمة أو مختلفة البيئة؛ ابدأ محادثة جديدة');
    }
    final next = {...expected.context, ...context}..remove(chatRuntimeContextKey);
    if (runtimeIdentity != null) next[chatRuntimeContextKey] = runtimeIdentity;
    final id = expected.session ?? await tx.insert('ai_sessions', {
      'title': title, 'created_at': DateTime.now().toUtc().toIso8601String(), 'context': jsonEncode(next),
    });
    await tx.update('ai_sessions', {'context': jsonEncode(next)}, where: 'id=?', whereArgs: [id]);
    await tx.insert('ai_messages', {'session_id': id, 'role': 'user', 'content': content,
      'sources': '[]', 'created_at': DateTime.now().toUtc().toIso8601String()});
    checkCancelled();
    return _chatSnapshot(tx, id);
  });

  Future<void> finishChatTurn(AiChatSnapshot pending, String content, {
    List<AiSource> sources = const [], bool partial = false, StructuredAnswer? structured,
    required void Function() checkCancelled,
  }) => db.transaction((tx) async {
    checkCancelled();
    await _checkChatSnapshot(tx, pending);
    await tx.insert('ai_messages', {'session_id': pending.session!,
      'role': partial ? 'assistant_partial' : 'assistant', 'content': content,
      'sources': jsonEncode(sources.map((s) => s.toJson()).toList()),
      if (structured != null) 'structured': jsonEncode(structured.toJson()),
      'created_at': DateTime.now().toUtc().toIso8601String()});
    checkCancelled();
  });

  Future<void> saveContext(int session, Map<String, dynamic> context) => db.transaction((tx) async {
    final snapshot = await _chatSnapshot(tx, session);
    // General UI settings cannot overwrite or drop the protected binding.
    final next = {...snapshot.context, ...Map<String, dynamic>.from(context)..remove(chatRuntimeContextKey)};
    await tx.update('ai_sessions', {'context': jsonEncode(next)}, where: 'id=?', whereArgs: [session]);
  });
  Future<Map<String,dynamic>> sessionContext(int session) async {final rows=await db.query('ai_sessions',columns:['context'],where:'id=?',whereArgs:[session]);return rows.isEmpty?{}:decodeChatContext(rows.single['context'] as String);}
  Future<int> createSession(String title)=>db.insert('ai_sessions',{'title':title,'created_at':DateTime.now().toUtc().toIso8601String()});
  Future<List<Map<String,Object?>>> sessions()=>db.query('ai_sessions',orderBy:'id DESC');
  Future<bool> renameSession(int session, String title) async {
    final name=title.trim();
    if(name.isEmpty || name.runes.length>120) {
      throw const FormatException('اسم المحادثة يجب أن يكون بين 1 و120 حرفًا');
    }
    return await db.update('ai_sessions',{'title':name},where:'id=?',whereArgs:[session])==1;
  }
  Future<List<Map<String,Object?>>> messages(int session)=>db.query('ai_messages',where:'session_id=?',whereArgs:[session],orderBy:'id');
  Future<void> addMessage(int session,String role,String content,{List<AiSource> sources=const []}) async {
    await db.insert('ai_messages',{'session_id':session,'role':role,'content':content,
      'sources':jsonEncode(sources.map((s)=>s.toJson()).toList()),'created_at':DateTime.now().toUtc().toIso8601String()});
  }
  Future<void> deleteSession(int session) async {await db.delete('ai_sessions',where:'id=?',whereArgs:[session]);}
}
