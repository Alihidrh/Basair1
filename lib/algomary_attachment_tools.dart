import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';

/// Explicitly selected attachments only; never receives library/database paths.
const algomaryAttachmentTypes=XTypeGroup(label:'أدوات الغماري: PDF وصور وصوت',
  extensions:['pdf','png','jpg','jpeg','webp','wav','mp3','m4a','flac','ogg','opus','aac']);
String algomaryAttachmentKind(String name){
  final ext=name.split('.').last.toLowerCase();
  if(!name.contains('.')||!(algomaryAttachmentTypes.extensions?.contains(ext)??false))return '';
  if(ext=='pdf')return 'pdf';
  if(['png','jpg','jpeg','webp'].contains(ext))return 'image';
  return 'audio';
}

Uri privateAttachmentEndpoint(String raw){
  final u=Uri.tryParse(raw.trim());
  if(u==null||u.host.isEmpty||u.userInfo.isNotEmpty||u.hasQuery||u.hasFragment||
      (u.path!=''&&u.path!='/')||
      !(u.scheme=='https'||(u.scheme=='http'&&u.host=='127.0.0.1'))||
      u.port<1||u.port>65535){
    throw const FormatException('يلزم عنوان HTTPS موثوق أو 127.0.0.1 محلي؛ لا يُرسل الملف عبر HTTP شبكي.');
  }
  return u.replace(path:'');
}
typedef AttachmentRequest=Future<Map<String,dynamic>> Function(Uri base,String route,
  String? token,Map<String,dynamic>? body);
const _allowedRoutes={'/api/accounts/login','/api/accounts/me','/api/accounts/logout',
  '/api/status','/api/documents/read','/api/ocr','/api/studio/prepare','/api/stt'};
Future<Map<String,dynamic>> _request(Uri base,String route,String? token,Map<String,dynamic>? body)async{
  if(!_allowedRoutes.contains(route))throw StateError('unsupported_route');
  final client=HttpClient()..connectionTimeout=const Duration(seconds:10)..findProxy=(_)=>'DIRECT';
  try{
    final target=base.replace(path:route);
    final req=await client.openUrl(body==null?'GET':'POST',target).timeout(const Duration(seconds:15));
    req.followRedirects=false;req.headers.set(HttpHeaders.acceptHeader,'application/json');
    if(token!=null)req.headers.set(HttpHeaders.authorizationHeader,'Bearer $token');
    if(body!=null){
      final data=utf8.encode(jsonEncode(body));
      if(data.length>24*1024*1024)throw const FormatException('حجم الطلب أكبر من الحد المسموح');
      req.headers.contentType=ContentType.json;req.contentLength=data.length;req.add(data);
    }
    final res=await req.close().timeout(const Duration(minutes:4));
    if(res.statusCode!=200||res.headers.contentType?.mimeType!='application/json'){
      throw StateError('رفض الخادم الطلب أو الأداة غير متاحة');
    }
    final accumulated=BytesBuilder(copy:false);
    await for(final chunk in res.timeout(const Duration(seconds:45))){
      if(accumulated.length+chunk.length>35*1024*1024)throw const FormatException('نتيجة الأداة كبيرة جدًا');
      accumulated.add(chunk);
    }
    final json=jsonDecode(utf8.decode(accumulated.takeBytes()));
    if(json is! Map<String,dynamic>)throw const FormatException('استجابة الأداة غير صالحة');
    return json;
  }finally{client.close(force:true);}
}

class AlgomaryAttachmentSession {
  AlgomaryAttachmentSession._(this.base,this._token,this._id,this._expires,this._transport);
  final Uri base;
  String _token;
  final String _id;
  final int _expires;
  final AttachmentRequest _transport;
  bool _busy=false;
  bool get active=>_token.isNotEmpty&&DateTime.now().millisecondsSinceEpoch~/1000<_expires;
  static final _tokenPattern=RegExp(r'^alg-account-[A-Za-z0-9_-]{43}$');

  static Future<AlgomaryAttachmentSession> login({
    required String endpoint,required String username,required String password,
    required bool ownerConfirmedInternalServer,AttachmentRequest transport=_request,
  })async{
    if(!ownerConfirmedInternalServer||username.trim().isEmpty||password.isEmpty||
        password.length>256||username.length>64){throw const FormatException('حدد الخادم الداخلي ووافق عليه');}
    final base=privateAttachmentEndpoint(endpoint);
    String? token;
    try{
      final r=await transport(base,'/api/accounts/login',null,{'username':username.trim(),'password':password});
      final candidate=r['token'],expires=r['expires'],account=r['account'];
      if(candidate is! String||!_tokenPattern.hasMatch(candidate)||expires is! int||
          expires<=DateTime.now().millisecondsSinceEpoch~/1000||
          expires>DateTime.now().millisecondsSinceEpoch~/1000+86400||
          account is! Map||account['id'] is! String||account['enabled']!=true){
        throw StateError('account_not_verified');
      }
      token=candidate;
      final s=AlgomaryAttachmentSession._(base,candidate,account['id'] as String,expires,transport);
      await s._capabilities();
      return s;
    }catch(_){
      if(token!=null){try{await transport(base,'/api/accounts/logout',token,{});}catch(_){}}
      throw StateError('تعذر التحقق من حساب أدوات الغماري الداخلي');
    }
  }
  Future<Map<String,dynamic>> _call(String path,[Map<String,dynamic>? body])async{
    if(!active)throw StateError('انتهت جلسة الغماري؛ أعد الاتصال');
    return _transport(base,path,_token,body);
  }
  Future<({Set<String> tools,Set<String> advertised})> _capabilities()async{
    final me=await _call('/api/accounts/me'),status=await _call('/api/status');
    final acc=me['account'];
    if(acc is! Map||acc['id']!=_id||acc['enabled']!=true||acc['policy'] is! Map||
        status['engine']!='llama.cpp-direct'||status['tools'] is! List){
      throw StateError('لا توجد هوية خادم غماري محلية موثقة');
    }
    final policy=acc['policy'] as Map;
    if(policy['tools'] is! List)throw StateError('لا توجد صلاحيات أداة محققة');
    return (tools:(policy['tools'] as List).whereType<String>().toSet(),
      advertised:(status['tools'] as List).whereType<String>().toSet());
  }
  Future<void> close()async{
    final token=_token;_token='';
    if(token.isNotEmpty){try{await _transport(base,'/api/accounts/logout',token,{});}catch(_){}}
  }
  String _text(Map<String,dynamic> data){
    final value=data['text'];
    if(value is! String||value.trim().isEmpty||value.length>60000)throw const FormatException('لا يوجد نص قابل للقراءة أو تجاوزت النتيجة الحد');
    return value;
  }
  /// This explicit approval is produced by a native user confirmation, not file text.
  Future<String> read(XFile file,{required bool approvedSelectedFileUpload})async{
    if(!approvedSelectedFileUpload||!active||_busy)throw StateError('يلزم موافقة صريحة لهذه المرفقات وجلسة صالحة');
    _busy=true;
    try{
      final kind=algomaryAttachmentKind(file.name),size=await file.length();
      if(kind.isEmpty||size<=0||size>16*1024*1024)throw const FormatException('نوع أو حجم الملف غير مدعوم');
      final flags=await _capabilities();
      final need=switch(kind){'pdf'=>'documents.read','image'=>'ocr',_=>'stt'};
      final advertised=switch(kind){'pdf'=>'documents','image'=>'ocr',_=>'stt-wav'};
      if(!flags.tools.contains(need)||!flags.advertised.contains(advertised))throw StateError('الأداة غير مصرح بها للحساب');
      final bytes=await file.readAsBytes();
      if(bytes.isEmpty||bytes.length>16*1024*1024)throw const FormatException('حجم الملف تغير');
      final hash=sha256.convert(bytes).toString(),encoded=base64Encode(bytes);
      String text,note;
      if(kind=='pdf'){
        if(bytes.length<5||ascii.decode(bytes.take(5).toList(),allowInvalid:true)!='%PDF-')throw const FormatException('PDF غير صالح');
        final r=await _call('/api/documents/read',{'format':'pdf','data':encoded});
        // Old direct worker falsely reported truncated:false for >30 pages.
        // Require the bounded reader's explicit warnings/coverage metadata.
        if(r['truncated']!=false||r['warnings'] is! List||(r['warnings'] as List).isNotEmpty||
            r['limits'] is! String||!(r['limits'] as String).contains('PDF first 30 pages')){
          throw StateError('قراءة PDF غير مكتملة أو عقد القراءة القديمة غير مؤهل');
        }
        text=_text(r);note='نص PDF قابل للاستخراج ضمن أول 30 صفحة؛ لا OCR ولا تفسير صور.';
      }else if(kind=='image'){
        final png=bytes.length>=8&&bytes[0]==137&&bytes[1]==80&&bytes[2]==78&&bytes[3]==71;
        final jpg=bytes.length>=3&&bytes[0]==255&&bytes[1]==216&&bytes[2]==255;
        final webp=bytes.length>=12&&ascii.decode(bytes.sublist(0,4),allowInvalid:true)=='RIFF'&&ascii.decode(bytes.sublist(8,12),allowInvalid:true)=='WEBP';
        if(!png&&!jpg&&!webp)throw const FormatException('صورة غير صالحة');
        text=_text(await _call('/api/ocr',{'data':encoded,'lang':'ara+eng'}));
        note='OCR آلي دون توثيق دقة؛ راجع الصورة الأصلية وصحح النص قبل الإرسال.';
      }else{
        final r=await _call('/api/studio/prepare',{'kind':'audio','data':encoded});
        final duration=r['duration'],parts=r['audio'];
        if(duration is! num||!duration.isFinite||duration<=0||duration>480||
            r['has_audio']!=true||r['audio_error']!=null||parts is! List||
            parts.isEmpty||parts.length>12){throw StateError('لم يكتمل تجهيز الصوت');}
        var position=0.0;final lines=<String>[];
        for(final p in parts){
          if(p is! Map||p['start'] is! num||p['end'] is! num||p['data'] is! String){
            throw StateError('مقطع صوت غير صالح');
          }
          final start=(p['start'] as num).toDouble(),end=(p['end'] as num).toDouble();
          if(!start.isFinite||!end.isFinite||(start-position).abs()>.25||end<=start||end-start>46||
              (p['data'] as String).length>2800000){throw StateError('مقاطع الصوت غير متصلة');}
          final wav=base64Decode(p['data'] as String);
          if(wav.length<44||wav.length>2*1024*1024||ascii.decode(wav.sublist(0,4),allowInvalid:true)!='RIFF'||
              ascii.decode(wav.sublist(8,12),allowInvalid:true)!='WAVE'){throw StateError('مقطع WAV غير صالح');}
          final part=_text(await _call('/api/stt',{'data':p['data']}));
          lines.add('[${start.toStringAsFixed(2)}–${end.toStringAsFixed(2)} ثانية] $part');
          position=end;
        }
        if((position-duration.toDouble()).abs()>.75)throw StateError('تفريغ الصوت غير مكتمل');
        text=lines.join('\n');note='تفريغ آلي بأزمنة المقاطع؛ راجع الأسماء والأرقام قبل الإرسال.';
      }
      if(!active||text.length>500000)throw StateError('جلسة غير صالحة أو نص كبير جدًا');
      return '[ملف محدد: ${jsonEncode(file.name)}، SHA-256: $hash]\n[أداة الغماري المحلية: $kind — $note]\n$text';
    }finally{_busy=false;}
  }
}
