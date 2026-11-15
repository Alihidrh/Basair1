import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'database.dart';
import 'original_data.dart';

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

class AiSource {
  const AiSource({required this.documentId,required this.sequence,required this.title,required this.body,required this.score,this.date=''});
  final String documentId,sequence,title,body,date;
  final double score;
  Map<String,dynamic> toJson()=>{'documentId':documentId,'sequence':sequence,'title':title,'body':body,'score':score,'date':date};
  factory AiSource.fromJson(Map<String,dynamic> value)=>AiSource(documentId:value['documentId'] as String,sequence:value['sequence'] as String,
    title:value['title'] as String,body:value['body'] as String,score:(value['score'] as num).toDouble(),date:value['date'] as String? ?? '');
}

class LocalAiStore {
  LocalAiStore(this.library);
  final LibraryDatabase library;
  Database get db=>library.db;
  Future<void> initialize() async {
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
    await db.delete('ai_indexed',where:'model<>?',whereArgs:[semanticModelId]);
  }
  Future<({int total,int indexed,int chunks})> counts() async {
    final row=(await db.rawQuery('''SELECT (SELECT COUNT(*) FROM segments) AS total,
      (SELECT COUNT(*) FROM ai_indexed WHERE model=?) AS indexed,(SELECT COUNT(*) FROM ai_vectors) AS chunks''',[semanticModelId])).single;
    return (total:row['total'] as int,indexed:row['indexed'] as int,chunks:row['chunks'] as int);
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
      return true;
    });
  }
  Future<void> clearIndex() async {await db.delete('ai_indexed');}

  /// Bounded memory scan of every indexed chunk, not a keyword candidate subset.
  /// Small top-k buffers avoid loading the entire corpus of vectors into RAM.
  Future<List<AiSource>> nearest(List<double> query,{int limit=10,bool Function()? cancelled}) async {
    final q=unitVector(query);
    if(q.length!=1024)throw const FormatException('أبعاد الاستعلام غير متوافقة');
    final best=<AiSource>[];
    var after=0;
    while(true) {
      if(cancelled?.call()==true)throw StateError('أُوقف البحث الدلالي');
      final rows=await db.rawQuery('''SELECT v.id,v.vector,v.body,s.document_id,s.sequence,d.title,d.date_text
        FROM ai_vectors v JOIN ai_indexed a ON a.segment_id=v.segment_id
        JOIN segments s ON s.id=a.segment_id JOIN documents d ON d.id=s.document_id
        WHERE v.id>? AND a.model=? ORDER BY v.id LIMIT 256''',[after,semanticModelId]);
      for(final row in rows) {
        final data=ByteData.sublistView(row['vector'] as Uint8List);
        if(data.lengthInBytes!=q.length*4)throw const FormatException('أبعاد الفهرس تالفة؛ أعد الفهرسة');
        var score=0.0;
        for(var i=0;i<q.length;i++){score+=q[i]*data.getFloat32(i*4,Endian.little);}
        if(!score.isFinite)throw const FormatException('فهرس دلالي غير صالح');
        if(best.length>=limit&&score<=best.last.score)continue;
        final source=AiSource(documentId:row['document_id'] as String,sequence:row['sequence'] as String,
          title:row['title'] as String,body:row['body'] as String,date:row['date_text'] as String,score:score);
        final old=best.indexWhere((v)=>v.documentId==source.documentId&&v.sequence==source.sequence);
        if(old>=0){if(best[old].score>=score)continue;best.removeAt(old);}
        best.add(source);best.sort((a,b)=>b.score.compareTo(a.score));
        if(best.length>limit)best.removeLast();
      }
      if(rows.length<256)break;
      after=rows.last['id'] as int;
    }
    return best;
  }
  Future<int> createSession(String title)=>db.insert('ai_sessions',{'title':title,'created_at':DateTime.now().toUtc().toIso8601String()});
  Future<List<Map<String,Object?>>> sessions()=>db.query('ai_sessions',orderBy:'id DESC');
  Future<List<Map<String,Object?>>> messages(int session)=>db.query('ai_messages',where:'session_id=?',whereArgs:[session],orderBy:'id');
  Future<void> addMessage(int session,String role,String content,{List<AiSource> sources=const []}) async {
    await db.insert('ai_messages',{'session_id':session,'role':role,'content':content,
      'sources':jsonEncode(sources.map((s)=>s.toJson()).toList()),'created_at':DateTime.now().toUtc().toIso8601String()});
  }
  Future<void> deleteSession(int session) async {await db.delete('ai_sessions',where:'id=?',whereArgs:[session]);}
}
