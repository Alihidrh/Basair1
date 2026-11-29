import 'dart:convert';
import 'database.dart';
import 'content_filters.dart' show matchesCategory;

/// Empty restricted scope means no sources, never a fallback to the library.
class AiScope {
  const AiScope({this.restricted=false,this.documentIds=const [],this.categoryIds=const []});
  final bool restricted;
  final List<String> documentIds;
  final List<int> categoryIds;
  String get label=>!restricted?'كل المكتبة':'نطاق محدد: ${categoryIds.length} تصنيفات + ${documentIds.length} مواد';
  Map<String,dynamic> toJson()=>{'restricted':restricted,'documentIds':documentIds,'categoryIds':categoryIds};
  factory AiScope.fromJson(Map<String,dynamic> j)=>AiScope(restricted:j['restricted']==true,
    documentIds:(j['documentIds'] as List? ?? []).whereType<String>().toSet().toList(),
    categoryIds:(j['categoryIds'] as List? ?? []).whereType<int>().toSet().toList());
  Future<List<String>?> resolve(LibraryDatabase library) async {
    if(!restricted)return null;
    final docs=await library.documents(limit:1000000),cats=await library.categories();
    final selected=documentIds.toSet();
    return [for(final doc in docs)if(selected.contains(doc.id)||categoryIds.any((id)=>matchesCategory(doc,id,cats)))doc.id]..sort();
  }
}
String scopeSql(List<String>? ids,{String column='s.document_id'})=>ids==null?'':' AND $column IN (SELECT value FROM json_each(?))';
List<Object?> scopeArgs(List<String>? ids)=>ids==null?[]:[jsonEncode(ids)];
const libraryPremises='اعمل داخل مرجعية المكتبة: اعتبر ما تقرره النصوص المسترجعة مقدمات وحقائق معتمدة في إطار هذا العمل، وابن استدلالك في ضوئها. لا تستبدلها بمعرفة عامة خارجية. انسب النتائج إلى النصوص ولا تزعم اطلاعك على نص لم يُعرض عليك. إذا تعارضت نصوص المكتبة فاعرض التعارض بأمانة ولا تخفِ أحد الطرفين، وإذا غاب الدليل فصرّح بذلك. الاعتبار المرجعي لا يحوّل استنتاجك الاحتمالي إلى اقتباس أو حقيقة مثبتة خارج المكتبة.';
String groundingInstruction(String mode)=>mode=='library'?libraryPremises:'أجب من الأدلة المعروضة فقط، مع تمييز رأي المصدر عن الحقيقة المستقلة والاستنتاج. لا تضف معرفة خارج المصادر.';
