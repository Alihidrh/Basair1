import 'package:flutter/material.dart';
import 'database.dart';
import 'model.dart';
import 'ai_scope.dart';
import 'reader_store.dart' show normalizeArabic;

Future<AiScope?> chooseAiScope(BuildContext context,LibraryDatabase library,AiScope initial)=>showDialog<AiScope>(context:context,builder:(_)=>_ScopeDialog(library:library,initial:initial));
class _ScopeDialog extends StatefulWidget {
  const _ScopeDialog({required this.library,required this.initial});
  final LibraryDatabase library;final AiScope initial;
  @override State<_ScopeDialog> createState()=>_ScopeDialogState();
}
class _ScopeDialogState extends State<_ScopeDialog> {
  final query=TextEditingController();late bool restricted;
  late Set<String> selected;late Set<int> categories;
  List<LibraryItem> docs=[];List<Category> cats=[];bool ready=false;String? error;int tab=0;
  @override void initState(){super.initState();restricted=widget.initial.restricted;selected=widget.initial.documentIds.toSet();categories=widget.initial.categoryIds.toSet();load();}
  Future<void> load() async {try{final d=await widget.library.documents(limit:1000000),c=await widget.library.categories();if(mounted)setState((){docs=d;cats=c;ready=true;});}catch(e){if(mounted)setState(()=>error='$e');}}
  @override void dispose(){query.dispose();super.dispose();}
  @override Widget build(BuildContext context) {
    final term=normalizeArabic(query.text);
    final shownDocs=docs.where((d)=>normalizeArabic('${d.title} ${d.code} ${d.date}').contains(term)).toList();
    final shownCats=cats.where((c)=>normalizeArabic('${c.path} ${c.dimension}').contains(term)).toList();
    return AlertDialog(title:const Text('مصادر مساعد بصائر'),content:SizedBox(width:720,height:480,child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      SwitchListTile(key:const Key('ai-scope-restricted'),contentPadding:EdgeInsets.zero,title:const Text('الاعتماد على مصادر محددة فقط'),value:restricted,onChanged:(v)=>setState(()=>restricted=v)),
      const Text('التصنيف يشمل فروعه. تُجمع مواد التصنيفات المختارة مع المواد المحددة مباشرة (اتحاد). لا تُضاف مصادر خارجها تلقائيًا.',style:TextStyle(fontSize:13)),
      if(!restricted)const Text('النطاق الفعلي الآن: كل المكتبة؛ لن يطبق التحديد إلا عند تفعيل المفتاح.',style:TextStyle(fontSize:12)),
      TextField(key:const Key('ai-scope-search'),controller:query,onChanged:(_)=>setState((){}),decoration:const InputDecoration(prefixIcon:Icon(Icons.search),hintText:'بحث في عناوين المواد أو أسماء التصنيفات')),
      Row(children:[Expanded(child:SegmentedButton<int>(segments:const [ButtonSegment(value:0,label:Text('المواد')),ButtonSegment(value:1,label:Text('التصنيفات'))],selected:{tab},onSelectionChanged:(v)=>setState(()=>tab=v.first))),TextButton(onPressed:()=>setState((){selected.clear();categories.clear();}),child:const Text('مسح التحديد'))]),
      Text('${selected.length} مواد مباشرة • ${categories.length} تصنيفات. التحديد الفارغ المقيّد لا يعادل كل المكتبة.',style:const TextStyle(fontSize:12)),
      Expanded(child:error!=null?SelectableText(error!):!ready?const Center(child:CircularProgressIndicator()):ListView.builder(itemCount:tab==0?shownDocs.length:shownCats.length,itemBuilder:(_,i){
        if(tab==0){final d=shownDocs[i];return CheckboxListTile(key:ValueKey('scope-doc-${d.id}'),dense:true,value:selected.contains(d.id),title:Text(d.title,maxLines:2,overflow:TextOverflow.ellipsis),subtitle:Text('${d.code} • ${d.date}',style:const TextStyle(fontSize:12)),onChanged:!restricted?null:(v)=>setState((){if(v==true){selected.add(d.id);}else{selected.remove(d.id);}}));}
        final c=shownCats[i];return CheckboxListTile(key:ValueKey('scope-category-${c.id}'),dense:true,value:categories.contains(c.id),title:Text(c.path),subtitle:Text('${c.dimension} • ${c.count} مواد',style:const TextStyle(fontSize:12)),onChanged:!restricted?null:(v)=>setState((){if(v==true){categories.add(c.id);}else{categories.remove(c.id);}}));
      })),
    ])),actions:[TextButton(onPressed:()=>Navigator.pop(context),child:const Text('إلغاء')),FilledButton(key:const Key('ai-scope-save'),onPressed:!ready?null:()=>Navigator.pop(context,AiScope(restricted:restricted,documentIds:selected.toList()..sort(),categoryIds:categories.toList()..sort())),child:const Text('اعتماد المصادر'))]);
  }
}
