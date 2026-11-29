import 'dart:convert';

class LibraryItem {
  const LibraryItem({required this.id,required this.code,required this.title,
    required this.subtitle,required this.date,required this.audio,required this.video,
    required this.language,required this.legacy,required this.segmentCount,
    required this.categories});
  final String id,code,title,subtitle,date,audio,video,language,legacy;
  final int segmentCount;
  final List<Category> categories;
  List<Category> forDimension(String dimension) => categories.where((e)=>e.dimension==dimension).toList();
  String names(String dimension)=>forDimension(dimension).map((e)=>e.path).join('، ');
}

class Category {
  const Category({required this.id,required this.dimension,required this.name,
    required this.parentId,required this.path,required this.count});
  final int id;
  final String dimension,name,path;
  final int? parentId;
  final int count;
}

class TextPart {
  const TextPart({required this.id,required this.sequence,required this.body,required this.source});
  final int id;
  final String sequence,body,source;
}

class ImportEntry {
  const ImportEntry({required this.code,required this.title,this.subtitle='',this.language='arabic',
    this.date='',this.audio='',this.video='',this.type=const [],this.occasion=const [],
    this.year=const [],this.segments=const [],this.legacy='',this.headings=const []});
  final String code,title,subtitle,language,date,audio,video,legacy;
  final List<String> type,occasion,year;
  final List<Map<String,String>> segments,headings;
  Map<String,dynamic> toJson()=>{
    'code':code,'title':title,'subtitle':subtitle,'language':language,'date':date,
    'audio':audio,'video':video,'legacy':legacy,'headings':headings,
    'categories':{'type':type,'occasion':occasion,'year':year},'segments':segments,
  };
}

List<String> splitCategoryNames(String input) => input.split(RegExp(r'[|؛;]'))
    .map((e)=>e.trim()).where((e)=>e.isNotEmpty).toSet().toList();
String restoreLiteralNewLines(String value)=>value.replaceAll(r'\n','\n');
String flattenLiteralNewLines(String value)=>value.replaceAll('\r\n','\n').replaceAll('\n',r'\n');

List<Map<String,String>> parseOriginalRows(String content,{int maxRows=100000}) {
  final rows=<Map<String,String>>[];
  for(final line in const LineSplitter().convert(content)) {
    final s=line.trimRight(); if(s.isEmpty)continue;
    final a=s.indexOf('^'); if(a<1)continue;
    final b=s.indexOf('^',a+1); if(b<0)continue;
    final code=s.substring(0,a).trim();
    final seq=s.substring(a+1,b).trim();
    if(code.isEmpty || seq.isEmpty)continue;
    rows.add({'code':code,'sequence':seq,'body':restoreLiteralNewLines(s.substring(b+1))});
    if(rows.length>=maxRows)break;
  }
  return rows;
}
