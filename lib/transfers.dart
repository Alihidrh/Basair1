import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:csv/csv.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'original_data.dart';
import 'package:excel/excel.dart';
import 'package:file_selector/file_selector.dart';
import 'database.dart';
import 'model.dart';

class TransferService {
  const TransferService(this.store);
  final LibraryDatabase store;

  Future<List<LibraryItem>> allFiltered({String search='',int? type,int? occasion,int? year}) async {
    final result=<LibraryItem>[];
    for(int offset=0;offset<20000;offset+=200){
      final page=await store.documents(search:search,type:type,occasion:occasion,year:year,limit:200,offset:offset);
      result.addAll(page);if(page.length<200)break;
    }
    return result;
  }

  Future<String?> export({required String format,required List<LibraryItem> items}) async {
    if(items.isEmpty)throw StateError('لا توجد مواد للتصدير');
    final extension=switch(format){'Excel'=>'xlsx','JSON'=>'json',_=>'csv'};
    final location=await getSaveLocation(suggestedName:'albaynat_${DateTime.now().millisecondsSinceEpoch}.$extension',
      acceptedTypeGroups:[XTypeGroup(label:format,extensions:[extension])]);
    if(location==null)return null;
    if(format=='Excel'){
      final x=Excel.createExcel();
      final master=x['المواد'];
      master.appendRow(_headers.map(TextCellValue.new).toList());
      for(final d in items){master.appendRow(_itemRow(d).map(TextCellValue.new).toList());}
      final categorySheet=x['ربط التصنيفات'];
      categorySheet.appendRow(['رقم المادة','البعد','اسم التصنيف الكامل'].map(TextCellValue.new).toList());
      for(final d in items){for(final cat in d.categories){
        categorySheet.appendRow([d.code,cat.dimension,cat.path].map(TextCellValue.new).toList());
      }}
      final texts=x['المقاطع'];
      texts.appendRow(['رقم المادة','رقم المقطع','النص'].map(TextCellValue.new).toList());
      for(final d in items){
        for(final seg in await store.segments(d.id)){
          texts.appendRow([d.code,seg.sequence,seg.body].map(TextCellValue.new).toList());
        }
      }
      final settings=x['تهيئات التصنيفات'];
      settings.appendRow(['المعرف','البعد','الاسم','المعرف الأب','الاسم الكامل'].map(TextCellValue.new).toList());
      for(final c in await store.categories()){
        settings.appendRow(['${c.id}',c.dimension,c.name,'${c.parentId??''}',c.path].map(TextCellValue.new).toList());
      }
      final bytes=x.encode();if(bytes==null)throw StateError('تعذر إنشاء Excel');
      await File(location.path).writeAsBytes(bytes,flush:true);
    }else if(format=='JSON'){
      final entries=<Map<String,dynamic>>[];
      for(final d in items){
        entries.add({'code':d.code,'language':d.language,'title':d.title,'subtitle':d.subtitle,
          'date':d.date,'audio':d.audio,'video':d.video,
          'legacy':d.legacy,'categories':{
            'type':d.forDimension('type').map((e)=>e.path).toList(),
            'occasion':d.forDimension('occasion').map((e)=>e.path).toList(),
            'year':d.forDimension('year').map((e)=>e.path).toList(),
          },'headings':[for(final h in await store.headings(d.id)){'sequence':h['sequence'],'title':h['title'],'date':h['date_text'],'classification':h['classification']}],'segments':[for(final s in await store.segments(d.id)){'sequence':s.sequence,'body':s.body}]});
      }
      await File(location.path).writeAsString(const JsonEncoder.withIndent('  ').convert({
        'format':'AlbaynatRebuiltV6','exported_at':DateTime.now().toUtc().toIso8601String(),
        'documents':entries}),encoding:utf8,flush:true);
    }else{
      final all=[_headers,...items.map(_itemRow)];
      final csv=const ListToCsvConverter().convert(all);
      await File(location.path).writeAsBytes([0xEF,0xBB,0xBF,...utf8.encode(csv)],flush:true);
    }
    return location.path;
  }
  static const _headers=['code','title','subtitle','type','occasion','year','date','audio','video','language'];
  List<String> _itemRow(LibraryItem d)=>[d.code,d.title,d.subtitle,
    d.forDimension('type').map((e)=>e.path).join('|'),
    d.forDimension('occasion').map((e)=>e.path).join('|'),
    d.forDimension('year').map((e)=>e.path).join('|'),
    d.date,d.audio,d.video,d.language];

  Future<List<ImportEntry>> readImportFile() async {
    final chosen=await openFile(acceptedTypeGroups:[const XTypeGroup(label:'بيانات البينات',extensions:['json','csv','xlsx'])]);
    if(chosen==null)return [];
    final data=await chosen.readAsBytes();
    if(data.length>60*1024*1024)throw StateError('حجم الملف كبير جدًا');
    if(chosen.path.toLowerCase().endsWith('.json'))return _fromJson(utf8.decode(data,allowMalformed:false));
    if(chosen.path.toLowerCase().endsWith('.xlsx'))return _fromExcel(data);
    return _fromCsv(utf8.decode(data,allowMalformed:false).replaceFirst('\uFEFF',''));
  }

  List<ImportEntry> _fromJson(String data){
    final root=jsonDecode(data);
    if(root is! Map)throw FormatException('الملف ليس JSON صالحًا');
    final items=root['documents'];if(items is! List)throw FormatException('ملف JSON لا يحتوي على documents');
    // V5 exports use categoryIds and a separate categories registry.
    final nodes=<String,Map<String,dynamic>>{};
    if(root['categories'] is List){
      for(final raw in root['categories'] as List){
        if(raw is Map && raw['id']!=null)nodes[raw['id'].toString()]=raw.cast<String,dynamic>();
      }
    }
    String resolvePath(String id,[Set<String>? visited]){
      final category=nodes[id];if(category==null)return '';
      final seen=visited??<String>{};if(!seen.add(id))return category['name'].toString();
      final parent=(category['parentId']??'').toString();
      return parent.isEmpty?category['name'].toString():
        '${resolvePath(parent,seen)} / ${category['name']}';
    }
    return [for(final raw in items.take(15000))if(raw is Map)
      _fromMap({
        ...raw.cast<String,dynamic>(),
        if(raw['categoryIds'] is List && nodes.isNotEmpty)
          'categories':{
            for(final dim in ['type','occasion','year'])dim:[
              for(final id in (raw['categoryIds'] as List))
                if(nodes[id.toString()]?['dimension']==dim)resolvePath(id.toString()),
            ],
          },
      })];
  }
  ImportEntry _fromMap(Map<String,dynamic> raw){
    final c=raw['categories'];
    final cc=c is Map?c:<String,dynamic>{};
    List<String> names(String dim){
      final value=cc[dim]??raw[dim]??'';
      if(value is List)return value.map((e)=>e.toString()).where((e)=>e.isNotEmpty).toList();
      return splitCategoryNames(value.toString());
    }
    final chunks=raw['segments'];
    final headings=raw['headings'];
    return ImportEntry(code:(raw['code']??'').toString().trim(),title:(raw['title']??'').toString(),
      subtitle:(raw['subtitle']??raw['notes']??'').toString(),language:(raw['language']??raw['kind']??'arabic').toString(),
      date:(raw['date']??'').toString(),audio:(raw['audio']??'').toString(),video:(raw['video']??'').toString(),
      type:names('type'),occasion:names('occasion'),year:names('year'),legacy:(raw['legacy']??'').toString(),
      headings:headings is List?[for(final h in headings)if(h is Map){'sequence':(h['sequence']??'').toString(),
        'title':(h['title']??'').toString(),'date':(h['date']??'').toString(),'classification':(h['classification']??'').toString()}]:const [],
      segments:chunks is List?[for(final s in chunks)if(s is Map){'sequence':(s['sequence']??s['seq']??'').toString(),
        'body':(s['body']??s['text']??'').toString()}]:const []);
  }
  List<ImportEntry> _fromCsv(String contents){
    final rows=const CsvToListConverter(shouldParseNumbers:false).convert(contents);
    return _fromTable(rows.map((r)=>r.map((e)=>e?.toString()??'').toList()).toList());
  }
  List<ImportEntry> _fromExcel(Uint8List bytes){
    final excel=Excel.decodeBytes(bytes);
    final sheet=excel.tables['المواد']??excel.tables.values.first;
    if(sheet.rows.isEmpty)return [];
    final rows=sheet.rows.map((r)=>r.map((c){
      final v=c?.value;
      if(v is TextCellValue)return v.value.toString();
      return v?.toString()??'';
    }).toList()).toList();
    return _fromTable(rows);
  }
  List<ImportEntry> _fromTable(List<List<String>> rows){
    if(rows.isEmpty)return [];
    final aliases=<String,String>{'رقم المادة':'code','الرقم':'code','عنوان المادة':'title','العنوان الأول':'title',
      'العنوان الثاني':'subtitle','النوع':'type','المناسبة':'occasion','العام الهجري':'year',
      'التاريخ':'date','الصوت':'audio','الفيديو':'video','اللغة':'language'};
    final header=rows.first.map((e)=>aliases[e.trim()]??e.trim().toLowerCase()).toList();
    return [for(final row in rows.skip(1).take(15000)) _fromMap({
      for(var i=0;i<header.length;i++)if(i<row.length)header[i]:row[i],
    })].where((e)=>e.code.isNotEmpty&&e.title.isNotEmpty).toList();
  }

  Future<int> importOriginalFiles(Map<String,Uint8List> files,{Map<String,String> metadata=const {}}) async {
    final catalog=OriginalCatalog(jsonDecode(await rootBundle.loadString('assets/legacy/localization.json')) as Map<String,dynamic>);
    final batch=parseOriginalUpdate(files,catalog);
    return store.importEntries(batch.entries,source:'original_update_files',originalTags:batch.tags,metadata:metadata);
  }
}
