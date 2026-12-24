import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:xml/xml.dart';

const _maxOfficeInput=16*1024*1024;
const _maxOfficeUnpacked=64*1024*1024;
const _maxXmlPart=8*1024*1024;
const _maxText=500000;
const _mainContentType='application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml';

/// Only the two OPC parts needed to read body text are decompressed. No
/// relationship is followed, no image or formula/field is evaluated.
class _CapSink extends ByteConversionSinkBase {
  _CapSink(this.limit);
  final int limit;
  final BytesBuilder builder=BytesBuilder(copy:false);
  @override void add(List<int> chunk) {
    if(builder.length+chunk.length>limit)throw const FormatException('حجم XML غير مسموح');
    builder.add(chunk);
  }
  @override void addSlice(List<int> chunk,int start,int end,bool isLast) {
    add(chunk.sublist(start,end));if(isLast)close();
  }
  @override void close(){}
}
int _crc(List<int> bytes){
  var crc=0xffffffff;
  final table=List<int>.generate(256,(i){
    var x=i;
    for(var j=0;j<8;j++){x=(x&1)==1?(x>>1)^0xedb88320:x>>1;}
    return x;
  });
  for(final b in bytes){crc=table[(crc^b)&255]^(crc>>8);}
  return (crc^0xffffffff)&0xffffffff;
}

Map<String,List<int>> _wordParts(List<int> input) {
  if(input.length<22||input.length>_maxOfficeInput)throw const FormatException('حجم ملف Word غير مدعوم');
  final bytes=Uint8List.fromList(input),d=ByteData.sublistView(bytes);
  int u16(int p)=>d.getUint16(p,Endian.little);
  int u32(int p)=>d.getUint32(p,Endian.little);
  void range(int p,int n){if(p<0||n<0||p+n>bytes.length)throw const FormatException('حزمة Word غير صالحة');}
  var end=-1;
  for(var p=bytes.length-22;p>=0&&p>=bytes.length-65557;p--){
    if(u32(p)==0x06054b50&&p+22+u16(p+20)==bytes.length){end=p;break;}
  }
  if(end<0||u16(end+4)!=0||u16(end+6)!=0||u16(end+8)!=u16(end+10)){
    throw const FormatException('حزمة Word غير صالحة أو متعددة الأجزاء');
  }
  final count=u16(end+10),cdSize=u32(end+12),cdOffset=u32(end+16);
  if(count==0||count>3000||cdOffset+cdSize!=end)throw const FormatException('فهرس حزمة Word غير صالح');
  var pos=cdOffset,total=0;
  final seen=<String>{},parts=<String,List<int>>{};
  for(var i=0;i<count;i++){
    range(pos,46);
    if(u32(pos)!=0x02014b50)throw const FormatException('فهرس حزمة Word غير صالح');
    final flags=u16(pos+8),method=u16(pos+10),crc=u32(pos+16),
      compressed=u32(pos+20),size=u32(pos+24),nameSize=u16(pos+28),
      extra=u16(pos+30),comment=u16(pos+32),disk=u16(pos+34),local=u32(pos+42);
    range(pos+46,nameSize+extra+comment);
    if(pos+46+nameSize+extra+comment>end||(flags&1)!=0||disk!=0||![0,8].contains(method)){
      throw const FormatException('ترميز أو تشفير حزمة Word غير مدعوم');
    }
    final name=utf8.decode(bytes.sublist(pos+46,pos+46+nameSize)),lower=name.toLowerCase();
    if(!seen.add(name)||name.startsWith('/')||name.contains('\\')||name.split('/').contains('..')||
        ['vbaproject','activex','oleobject','customui'].any(lower.contains)){
      throw const FormatException('محتوى Word نشط أو مسار غير آمن');
    }
    total+=size;
    if(total>_maxOfficeUnpacked||compressed>_maxOfficeInput)throw const FormatException('حزمة Word أوسع من الحدود الآمنة');
    pos+=46+nameSize+extra+comment;
    if(name!='word/document.xml'&&name!='[Content_Types].xml')continue;
    if(size>_maxXmlPart)throw const FormatException('متن Word كبير جدًا؛ قسّم المستند');
    range(local,30);
    if(local>=cdOffset||u32(local)!=0x04034b50||u16(local+8)!=method||(u16(local+6)&1)!=0){
      throw const FormatException('جزء Word غير صالح');
    }
    final n=u16(local+26),e=u16(local+28);
    range(local+30,n+e+compressed);
    final begin=local+30+n+e;
    if(begin+compressed>cdOffset||utf8.decode(bytes.sublist(local+30,local+30+n))!=name){
      throw const FormatException('مرجع جزء Word غير صالح');
    }
    final packed=bytes.sublist(begin,begin+compressed);
    final List<int> unpacked;
    if(method==0){
      if(compressed!=size)throw const FormatException('حجم جزء Word غير مطابق');
      unpacked=packed;
    }else{
      final output=_CapSink(size);
      final decoder=ZLibDecoder(raw:true).startChunkedConversion(output);
      decoder.add(packed);decoder.close();unpacked=output.builder.takeBytes();
    }
    if(unpacked.length!=size||_crc(unpacked)!=crc)throw const FormatException('بصمة جزء Word غير مطابقة');
    parts[name]=unpacked;
  }
  if(pos!=end||!parts.containsKey('word/document.xml')||!parts.containsKey('[Content_Types].xml')){
    throw const FormatException('متن مستند Word غير متاح');
  }
  return parts;
}

XmlDocument _xml(List<int> bytes){
  final text=utf8.decode(bytes);
  final upper=text.toUpperCase();
  if(upper.contains('<!DOCTYPE')||upper.contains('<!ENTITY')){
    throw const FormatException('تعريف XML غير آمن');
  }
  return XmlDocument.parse(text);
}
String _visible(XmlElement node){
  final result=StringBuffer();
  void walk(XmlElement part){
    final name=part.name.local;
    if(['del','instrText','drawing','pict','object'].contains(name))return;
    if(name=='t'){result.write(part.innerText);return;}
    if(name=='tab'){result.write('\t');return;}
    if(name=='br'||name=='cr'){result.writeln();return;}
    for(final child in part.childElements){walk(child);}
  }
  walk(node);return result.toString();
}

/// Reading only; retain order, Arabic, physical cell positions. This is body
/// evidence, not a rendering, macro evaluation, OCR or a replay of directions.
String aiWordAttachmentText(List<int> bytes){
  try{
    final parts=_wordParts(bytes);
    final types=_xml(parts['[Content_Types].xml']!);
    if(!types.rootElement.childElements.any((e)=>e.name.local=='Override'&&
        e.getAttribute('PartName')=='/word/document.xml'&&e.getAttribute('ContentType')==_mainContentType)){
      throw const FormatException('ملف Word ليس DOCX نصيًا معتمدًا');
    }
    final document=_xml(parts['word/document.xml']!);
    if(document.rootElement.name.local!='document')throw const FormatException('متن Word غير صالح');
    final bodies=document.rootElement.childElements.where((e)=>e.name.local=='body').toList();
    if(bodies.length!=1)throw const FormatException('متن Word غير متاح');
    final text=StringBuffer();var paragraph=0,table=0,hasText=false;
    void add(String value){
      if(text.length+value.length+1>_maxText)throw const FormatException('متن Word يتجاوز حد الإرفاق؛ قسّم الملف');
      text.writeln(value);
    }
    for(final block in bodies.single.childElements){
      if(block.name.local=='p'){
        paragraph++;
        final value=_visible(block);
        if(value.trim().isNotEmpty){hasText=true;add('[فقرة $paragraph] $value');}
      }else if(block.name.local=='tbl'){
        table++;var row=0;
        for(final tr in block.childElements.where((e)=>e.name.local=='tr')){
          row++;
          final cells=<String>[];
          for(final cell in tr.childElements.where((e)=>e.name.local=='tc')){
            // Body paragraphs only; nested tables aren't silently interpreted.
            cells.add(cell.childElements.where((e)=>e.name.local=='p').map(_visible).join('\n'));
          }
          if(cells.any((v)=>v.trim().isNotEmpty)){hasText=true;add('[جدول $table، صف $row] ${jsonEncode(cells)}');}
        }
      }
    }
    if(!hasText)throw const FormatException('مستند Word لا يحتوي على متن نصي قابل للقراءة');
    add('[حدود القراءة: فقرات المتن والجداول المباشرة فقط؛ لا تشمل الصور وOCR والرؤوس والتذييلات والجداول المتداخلة وحقول الحساب.]');
    return text.toString().trimRight();
  }on FormatException{rethrow;}
  catch(_){throw const FormatException('تعذر قراءة مستند Word بأمان');}
}
