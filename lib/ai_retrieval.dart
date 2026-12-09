import 'ai_source.dart' show paragraphDigest;
import 'ai_rerank_cache.dart';
import 'dart:math' as math;
import 'dart:isolate';
import 'reader_store.dart' show normalizeArabic;
import 'local_ai_store.dart';
import 'local_ai_options.dart';
import 'local_ai_engine.dart';
import 'reader_store.dart' show searchExcerpt;
import 'ai_scope.dart';

String _word(String s)=>s.startsWith('ال')&&s.length>4?s.substring(2):s;
List<String> retrievalTerms(String text) {
  const stop={'في','من','عن','على','الى','ما','ماذا','كيف','هل','هو','هي','هذا','هذه','مع','بين','ابحث','المكتبة','اشرح','اذكر','وضح','لي'};
  return normalizeArabic(text).split(RegExp(r'[^\u0621-\u064Aa-z0-9]+')).where((s)=>s.length>1&&!stop.contains(s)).map(_word).toSet().take(32).toList();
}
double lexicalRelevance(String query,String title,String body) {
  final terms=retrievalTerms(query);if(terms.isEmpty)return 0;
  final words=retrievalTerms(body).toSet(); // Full body tokens below, not query's 32-term bound.
  words.addAll(normalizeArabic(body).split(RegExp(r'[^\u0621-\u064Aa-z0-9]+')).map(_word));
  final titles=normalizeArabic(title).split(RegExp(r'[^\u0621-\u064Aa-z0-9]+')).map(_word).toSet();
  final matched=terms.where((t)=>words.contains(t)||titles.contains(t)).length;
  if(matched==0)return 0;
  final coverage=matched/terms.length;
  final phrase=normalizeArabic(query).trim();
  return coverage*2+terms.where(titles.contains).length/terms.length+(phrase.length>3&&normalizeArabic(body).contains(phrase)?1:0);
}
// Historical IA-01 draft key only; never use it to resolve a citation.
String sourceKey(AiSource s)=>'${s.documentId}\u0000${s.sequence}';
String evidenceSourceKey(AiSource s)=>s.segmentId==null?'${sourceKey(s)}\u0000${paragraphDigest(s.body)}':'row:${s.segmentId}';

/// Bounded lexical scan plus exact vector candidates, fused and reranked without
/// extra model loads. Original cosine scores remain cosine, never probabilities.
Future<List<AiSource>> retrieveEvidence(LocalAiStore store,String query,{
  List<double>? vector,List<String>? documentIds,int limit=8,
  AiOptions options=const AiOptions(),bool Function()? cancelled,
}) async {
  if(limit<=0||documentIds!=null&&documentIds.isEmpty)return [];
  final revision=(await store.db.rawQuery('SELECT value FROM ai_corpus_revision WHERE id=1')).single['value'];
  final budget=math.max(96,math.min(384,limit*4));
  final semantic=vector==null?<AiSource>[]:await store.nearest(vector,limit:budget,documentIds:documentIds,cancelled:cancelled,cacheMegabytes:options.cacheMegabytes);
  if(options.retrieval=='semantic')return semantic.where((s)=>s.score>=options.minSimilarity).take(limit).toList();
  final fts=await store.lexicalCandidates(query,documentIds:documentIds,limit:budget);
  final lexical=<({AiSource source,double rank})>[];var after=0,scanned=0;
  while(true) {
    if(cancelled?.call()==true)throw StateError('أُوقف البحث');
    final rows=await store.db.rawQuery('SELECT s.id,s.document_id,s.sequence,s.body,d.title,d.date_text FROM segments s JOIN documents d ON d.id=s.document_id WHERE s.id>?${scopeSql(documentIds)} ORDER BY s.id LIMIT 256',[after,...scopeArgs(documentIds)]);
    if(rows.isEmpty)break;
    lexical.addAll(await _scorePageInBackground(rows,query,budget));
    lexical.sort((a,b)=>b.rank.compareTo(a.rank));
    if(lexical.length>budget)lexical.removeRange(budget,lexical.length);
    scanned+=rows.length;after=rows.last['id'] as int;
  }
  if((await store.db.rawQuery('SELECT value FROM ai_corpus_revision WHERE id=1')).single['value']!=revision)throw StateError('تغيرت المكتبة أثناء البحث؛ أعد المحاولة');
  final sources=<String,AiSource>{},scores=<String,double>{},cosines=<String,double>{};
  for(var i=0;i<semantic.length;i++) {
    final s=semantic[i],key=evidenceSourceKey(s);cosines[key]=s.score;
    if(s.score<options.minSimilarity&&lexicalRelevance(query,s.title,s.body)==0)continue;
    sources[key]=s;scores[key]=1/(60+i)+.015*lexicalRelevance(query,s.title,s.body)+.01*s.score;
  }
  for(var i=0;i<lexical.length;i++) {
    final s=lexical[i].source,key=evidenceSourceKey(s);
    // Use the best lexical chunk when semantic retrieval picked another part.
    if(!sources.containsKey(key)||lexicalRelevance(query,sources[key]!.title,sources[key]!.body)<lexical[i].rank)sources[key]=AiSource(segmentId:s.segmentId,documentId:s.documentId,sequence:s.sequence,title:s.title,body:s.body,date:s.date,score:sources[key]?.body==s.body?(cosines[key]??0):0);
    scores[key]=(scores[key]??0)+1/(60+i)+.015*lexical[i].rank;
  }
  final ftsHits={for(final hit in await _scorePageInBackground(fts,query,budget))evidenceSourceKey(hit.source):hit.source};
  for(var i=0;i<fts.length;i++) {
    final key='row:${fts[i]['id']}';
    final s=ftsHits[key];if(s==null)continue;
    sources.putIfAbsent(key,()=>s);
    scores[key]=(scores[key]??0)+1/(60+i);
  }
  final remaining=sources.keys.toList();final selected=<AiSource>[],perDoc=<String,int>{};
  while(selected.length<limit&&remaining.isNotEmpty) {
    remaining.sort((a,b){double rank(String k)=>(scores[k]??0)/(options.diversify?1+.35*(perDoc[sources[k]!.documentId]??0):1);final c=rank(b).compareTo(rank(a));return c==0?a.compareTo(b):c;});
    final s=sources[remaining.removeAt(0)]!;
    if(selected.any((old)=>normalizeArabic(old.body)==normalizeArabic(s.body)))continue;
    selected.add(s);perDoc[s.documentId]=(perDoc[s.documentId]??0)+1;
  }
  store.lastSearchInfo='بحث هجين + ${store.ftsAvailable==true?'FTS5/BM25':'مسح لفظي بديل'}: $scanned فقرة ممسوحة؛ ${semantic.length} مرشح دلالي و${lexical.length} لفظي؛ ${selected.length} نتائج بعد الدمج وإزالة التكرار. الصفر الدلالي يعني مطابقة لفظية دون متجه فائز.';
  if(cancelled?.call()==true)throw AiCancelled();
  if((await store.db.rawQuery('SELECT value FROM ai_corpus_revision WHERE id=1')).single['value']!=revision)throw StateError('تغيرت المكتبة أثناء ترتيب البحث؛ أعد المحاولة');
  return selected;
}

Future<List<({AiSource source,double rank})>> _scorePageInBackground(List<Map<String,Object?>> rows,String query,int budget)=>Isolate.run(()=>_scorePage(rows,query,budget));
List<({AiSource source,double rank})> _scorePage(List<Map<String,Object?>> rows,String query,int budget) {
  final lexical=<({AiSource source,double rank})>[];
    for(final r in rows) {
      final parts=semanticChunks(r['body'] as String);
      double best=0;
      for(final part in parts) {
        final score=lexicalRelevance(query,r['title'] as String,part);
        if(score>best){best=score;}
      }
      if(best>0)lexical.add((source:AiSource(segmentId:r['id'] as int,documentId:r['document_id'] as String,sequence:r['sequence'] as String,title:r['title'] as String,body:r['body'] as String,date:r['date_text'] as String,score:0),rank:best));
    }
  lexical.sort((a,b)=>b.rank.compareTo(a.rank));
  return lexical.take(budget).toList();
}

/// Model reranking changes order only: source IDs, body and cosine are preserved.
/// Failure is explicit; it is never presented as successful model reranking.
Future<List<AiSource>> rerankEvidence(AiBackend backend, String query,
  List<AiSource> candidates, {int batchSize=32, bool Function()? cancelled}) async {
  if (candidates.isEmpty) return [];
  if(backend is RerankCacheBackend&&!(backend as RerankCacheBackend).rerankAllowed)return candidates;
  if (backend is! AiRerankBackend) throw StateError('المحرك لا يدعم إعادة الترتيب');
  final scores=<int,double>{};
  for(var start=0;start<candidates.length;start+=batchSize.clamp(1,64)) {
    if(cancelled?.call()==true) throw AiCancelled();
    final batch=candidates.skip(start).take(batchSize.clamp(1,64)).toList();
    final documents=[for(final s in batch)
      searchExcerpt(s.body,retrievalTerms(query).join(' '),mode:'any',maxLength:1000)];
    final result=await (backend as AiRerankBackend).rerank(query,documents);
    if(cancelled?.call()==true) throw AiCancelled();
    final checked=parseAiRanks({'results':[for(final r in result){'index':r.index,'relevance_score':r.score}]},batch.length);
    for(final r in checked) {scores[start+r.index]=r.score;}
  }
  final indices=List.generate(candidates.length,(i)=>i)..sort((a,b){final c=scores[b]!.compareTo(scores[a]!);return c==0?a.compareTo(b):c;});
  return [for(final i in indices)candidates[i]];
}
