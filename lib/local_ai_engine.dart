import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'local_ai_options.dart';

abstract class AiBackend {
  Future<List<double>> embed(String text);
  Future<String> complete(List<Map<String,String>> messages,{int maxTokens=700});
  void cancel();
  Future<void> stop();
}

abstract interface class AiStreamingBackend {
  Future<String> completeStreaming(List<Map<String,String>> messages,{int maxTokens=160,void Function(String text)? onText});
}
/// Research uses bounded per-section calls, independent of the quick-chat cap.
abstract interface class AiResearchBackend {
  Future<String> completeResearch(List<Map<String,String>> messages,{int maxTokens=768,void Function(String text)? onText});
}
abstract interface class AiBatchBackend {
  Future<List<List<double>>> embedMany(List<String> texts);
}

/// SSE parsing is independent of the HTTP client, including split UTF-8 bytes.
/// Content progress resets the idle deadline; heartbeats cannot hide a stall.
Future<String> readAiSse(Stream<List<int>> bytes,{
  required Duration firstTokenTimeout,required Duration idleTimeout,
  Duration totalTimeout=const Duration(minutes:30),void Function(String)? onText,
  void Function(Map<String,dynamic>)? onTimings,void Function()? abort,
}) {
  final done=Completer<String>();
  final text=StringBuffer();final event=<String>[];
  Timer? idle,wall;StreamSubscription<String>? subscription;
  var finished=false,received=0;
  void cleanup(){idle?.cancel();wall?.cancel();unawaited(subscription?.cancel()??Future<void>.value());}
  void fail(Object error,StackTrace stack){if(done.isCompleted)return;cleanup();abort?.call();done.completeError(error,stack);}
  void arm(Duration duration,String phase){idle?.cancel();idle=Timer(duration,()=>fail(TimeoutException('$phase. جرّب الوضع السريع/CPU أو قلّل السياق، ثم انسخ التشخيص. النص الظاهر جزئي وليس إجابة مكتملة.',duration),StackTrace.current));}
  void flush() {
    if(event.isEmpty||done.isCompleted)return;
    final data=event.join('\n');event.clear();
    if(data=='[DONE]'){finished=true;cleanup();done.complete(text.toString());return;}
    try {
      final value=jsonDecode(data) as Map<String,dynamic>;
      if(value['error']!=null)throw StateError('خطأ المحرك المحلي: ${value['error']}');
      if(value['timings'] is Map)onTimings?.call(Map<String,dynamic>.from(value['timings'] as Map));
      final choices=value['choices'] as List? ?? [];
      if(choices.isNotEmpty){
        final choice=choices.first as Map;
        final delta=choice['delta'] as Map? ?? {};
        final content=delta['content'];
        if(content is String&&content.isNotEmpty){text.write(content);arm(idleTimeout,'توقف توليد الإجابة');onText?.call(text.toString());}
        if(choice['finish_reason']!=null)finished=true;
      }
    } catch(e,stack){fail(e,stack);}
  }
  arm(firstTokenTimeout,'لم يبدأ المحرك توليد النص ضمن مهلة تجهيز السؤال');
  wall=Timer(totalTimeout,()=>fail(TimeoutException('تجاوزت العملية حد الأمان الكلي',totalTimeout),StackTrace.current));
  subscription=bytes.transform(utf8.decoder).transform(const LineSplitter()).listen((line){
    received+=line.length;
    if(received>8*1024*1024){fail(const FormatException('البث تجاوز الحد الآمن'),StackTrace.current);return;}
    if(line.isEmpty){flush();}else if(line.startsWith('data:')){event.add(line.substring(5).trimLeft());}
  },onError:(Object e,StackTrace stack)=>fail(e,stack),onDone:(){
    flush();if(done.isCompleted)return;
    if(finished){cleanup();done.complete(text.toString());}
    else {fail(StateError('انقطع الاتصال قبل اكتمال الإجابة؛ النص الظاهر جزئي. أعد المحاولة أو انسخ التشخيص.'),StackTrace.current);}
  });
  return done.future;
}

class AiCancelled implements Exception {
  @override String toString()=>'أُوقفت العملية؛ يمكنك المتابعة لاحقًا.';
}

class _EngineSession {
  _EngineSession(this.process,this.port,this.token);
  final Process process;
  final int port;
  final String token;
  final client=HttpClient()..connectionTimeout=const Duration(seconds:3);
  String log='';
  String hardware='';
  final safeLog=<String>[];
  int? exit;
  void capture(String text) {
    log='$log$text';if(log.length>4000)log=log.substring(log.length-4000);
    for(final line in text.split('\n')){
      if(RegExp(r'ggml_vulkan:|offloaded \d+/\d+|loaded CPU backend|model buffer size|KV buffer size').hasMatch(line)) {
        safeLog.add(line.replaceAll(token,'[secret]'));if(safeLog.length>16)safeLog.removeAt(0);
        final match=RegExp(r'offloaded (\d+)/(\d+) layers').firstMatch(line);
        if(match!=null)hardware='${match[1]}/${match[2]} طبقة على GPU حسب سجل المحرك';
      }
    }
  }
  Future<void> close() async {
    client.close(force:true);
    process.kill();
    try {await process.exitCode.timeout(const Duration(seconds:3));}
    catch(_){process.kill(ProcessSignal.sigkill);}
  }
}

/// Bundled llama.cpp only. No remote URL, cloud API, model downloader or shell.
/// Every child binds loopback, uses a fresh secret, and is stopped by the owner.
class LocalAiEngine implements AiBackend,AiStreamingBackend,AiBatchBackend,AiResearchBackend {
  LocalAiEngine({Directory? directory,this.acceleration='auto',this.onStatus,this.options=const AiOptions()}):
    directory=directory??Directory(p.join(p.dirname(Platform.resolvedExecutable),'ai'));
  final Directory directory;
  final String acceleration;
  final AiOptions options;
  String lastTiming='';
  final stages=<String>[];
  String diagnosticReport()=>[
    'Albaynat AI 9.2 — محلي فقط',jsonEncode(options.toJson()),'المسرّع المطلوب: $acceleration',lastTiming,
    ...stages,
    for(final entry in _sessions.entries)...['${entry.key}: ${entry.value.exit==null?'عملية تعمل':'توقفت'}؛ ${entry.value.hardware.isEmpty?'لم يؤكد السجل عدد طبقات GPU':entry.value.hardware}',...entry.value.safeLog],
  ].join('\n');
  void stage(String text){stages.add(text);if(stages.length>12)stages.removeAt(0);onStatus?.call(text);}
  final void Function(String)? onStatus;
  final _sessions=<String,_EngineSession>{};
  int _epoch=0;
  bool _closed=false;
  String get embeddingPath=>p.join(directory.path,'models','embedding.gguf');
  String get chatPath=>p.join(directory.path,'models','chat-00001-of-00002.gguf');

  Future<void> checkFiles() async {
    for(final name in [embeddingPath,chatPath,p.join(directory.path,'models','chat-00002-of-00002.gguf')]) {
      final file=File(name);
      if(!await file.exists())throw StateError('ملحق محلي مفقود: $name\nفك حزم التطبيق والنموذج الثلاث في المجلد نفسه. لا يجري تنزيل تلقائي.');
      final handle=await file.open();
      try {
        if(ascii.decode(await handle.read(4),allowInvalid:true)!='GGUF')throw FormatException('ملف نموذج غير صالح: $name');
      } finally {await handle.close();}
    }
  }

  List<String> arguments(String role,int port,String model,bool gpu)=>[
    '--model',model,'--alias',role=='embedding'?'local-embedding':'local-chat','--host','127.0.0.1','--port','$port','--no-webui',
    '--parallel','1','--threads','${options.effectiveThreads}',
    '--ctx-size',role=='embedding'?'1024':'${options.context}',
    '--batch-size',role=='embedding'?'${1024*options.embeddingBatch}':'256',
    '--ubatch-size',role=='embedding'?'${1024*options.embeddingBatch}':'128',
    '--n-gpu-layers',gpu?'${options.gpuLayers}':'0','--no-warmup',
    if(!gpu)...['--device','none'],
    if(role=='embedding')...['--embeddings','--pooling','last'],
  ];

  Future<Map<String,dynamic>> _request(_EngineSession session,String route,{Map<String,dynamic>? body,Duration? timeout,bool terminateOnTimeout=true}) async {
    // Neither a model nor a UI setting can choose the network destination.
    final uri=Uri(scheme:'http',host:'127.0.0.1',port:session.port,path:route);
    try {
      return await (() async {
        final request=await session.client.openUrl(body==null?'GET':'POST',uri);
        request.followRedirects=false;
        request.headers.set(HttpHeaders.authorizationHeader,'Bearer ${session.token}');
        if(body!=null){request.headers.contentType=ContentType.json;request.write(jsonEncode(body));}
        final response=await request.close();
        final buffer=BytesBuilder(copy:false);
        await for(final chunk in response.timeout(Duration(seconds:options.idleSeconds))) {
          if(buffer.length+chunk.length>8*1024*1024)throw const FormatException('استجابة المحرك تجاوزت الحد الآمن');
          buffer.add(chunk);
        }
        final text=utf8.decode(buffer.takeBytes());
        if(response.statusCode!=200)throw StateError('المحرك المحلي HTTP ${response.statusCode}: ${text.substring(0,min(500,text.length))}');
        return jsonDecode(text) as Map<String,dynamic>;
      })().timeout(timeout??Duration(seconds:options.prefillSeconds));
    } on TimeoutException {
      if(terminateOnTimeout){await session.close();_sessions.removeWhere((_,v)=>identical(v,session));}
      rethrow;
    }
  }

  Future<_EngineSession> _session(String role) async {
    if(_closed)throw AiCancelled();
    final existing=_sessions[role];
    if(existing!=null&&existing.exit==null)return existing;
    if(options.singleModel){
      for(final key in _sessions.keys.where((k)=>k!=role).toList()){
        final other=_sessions.remove(key)!;await other.close();
      }
    }
    final epoch=_epoch;
    final model=role=='embedding'?embeddingPath:chatPath;
    if(!await File(model).exists())throw StateError('ملف النموذج غير موجود: $model. فك جميع ملحقات الإصدار بجوار التطبيق.');
    final modes=acceleration=='cpu'||options.gpuLayers==0?['cpu']:acceleration=='gpu'?['vulkan']:['vulkan','cpu'];
    Object? lastError;
    for(final mode in modes) {
      if(epoch!=_epoch||_closed)throw AiCancelled();
      final executable=p.join(directory.path,'engine',mode,Platform.isWindows?'llama-server.exe':'llama-server');
      if(!await File(executable).exists()){lastError=StateError('مكتبات المحرك مفقودة: $executable');continue;}
      final socket=await ServerSocket.bind(InternetAddress.loopbackIPv4,0);
      final port=socket.port;await socket.close();
      final random=Random.secure();
      final token=base64Url.encode(List.generate(32,(_)=>random.nextInt(256)));
      _EngineSession? session;
      try {
        stage('تحميل ${role=='embedding'?'نموذج البحث':'نموذج المحادثة'} — مطلوب $mode؛ سياق ${role=='embedding'?1024:options.context}؛ ${options.effectiveThreads} خيط');
        final process=await Process.start(executable,arguments(role,port,model,mode=='vulkan'),
          workingDirectory:p.dirname(executable),environment:{'LLAMA_API_KEY':token,'LLAMA_LOG_COLORS':'0'},runInShell:false);
        session=_EngineSession(process,port,token);
        _sessions[role]=session;
        process.stdout.transform(utf8.decoder).listen(session.capture,onError:(_){});
        process.stderr.transform(utf8.decoder).listen(session.capture,onError:(_){});
        unawaited(process.exitCode.then((code)=>session!.exit=code));
        final startup=Stopwatch()..start();
        while(startup.elapsed<Duration(seconds:options.prefillSeconds)) {
          if(epoch!=_epoch||_closed)throw AiCancelled();
          if(session.exit!=null)throw StateError('تعذر تحميل المحرك ($mode): ${session.log}');
          try {
            await _request(session,'/health',timeout:const Duration(seconds:2),terminateOnTimeout:false);
            if(epoch!=_epoch||_closed)throw AiCancelled();
            stage('جاهز: $role عبر $mode؛ ${session.hardware.isEmpty?'تخصيص GPU غير مؤكد — راجع التشخيص':session.hardware}');
            return session;
          } on AiCancelled {rethrow;} catch(_){}
          await Future<void>.delayed(const Duration(seconds:1));
        }
        throw TimeoutException('تجاوز تحميل النموذج مهلة البدء (${options.prefillSeconds} ثانية). جرّب CPU أو راجع تعريف الشاشة والذاكرة.');
      } catch(e) {
        lastError=e;
        if(session!=null)await session.close();
        _sessions.remove(role);
        if(e is AiCancelled)rethrow;
        onStatus?.call('تعذر $mode؛ ${mode=='vulkan'&&acceleration=='auto'?'ستُجرّب نسخة CPU':'راجع الملحقات والتعريفات'}');
      }
    }
    throw StateError('لم يعمل المحرك المحلي: $lastError');
  }

  @override Future<List<double>> embed(String text) async => (await embedMany([text])).single;
  @override Future<List<List<double>>> embedMany(List<String> texts) async {
    if(texts.isEmpty)return [];
    if(texts.length>options.embeddingBatch)throw ArgumentError('دفعة الفهرسة أكبر من الإعداد الحالي');
    final epoch=_epoch;
    final session=await _session('embedding');
    final timer=Stopwatch()..start();
    final result=await _request(session,'/v1/embeddings',body:{'input':texts,'model':'local-embedding','encoding_format':'float'});
    if(epoch!=_epoch||_closed)throw AiCancelled();
    final rows=(result['data'] as List).cast<Map<String,dynamic>>().toList()..sort((a,b)=>(a['index'] as int).compareTo(b['index'] as int));
    if(rows.length!=texts.length)throw const FormatException('عدد متجهات الدفعة غير صحيح');
    final vectors=<List<double>>[];
    for(var i=0;i<rows.length;i++){
      if(rows[i]['index']!=i)throw const FormatException('ترتيب متجهات الدفعة غير صحيح');
      final v=(rows[i]['embedding'] as List).map((n)=>(n as num).toDouble()).toList();
      if(v.length!=1024||v.any((n)=>!n.isFinite))throw const FormatException('أبعاد نموذج البحث لا تطابق متجهات V9');
      vectors.add(v);
    }
    lastTiming='آخر دفعة: ${texts.length} جزء في ${timer.elapsedMilliseconds} ms';
    return vectors;
  }
  @override Future<String> complete(List<Map<String,String>> messages,{int maxTokens=700})=>completeStreaming(messages,maxTokens:maxTokens);
  @override Future<String> completeStreaming(List<Map<String,String>> messages,{int maxTokens=160,void Function(String)? onText})=>_stream(messages,maxTokens:min(maxTokens,options.outputTokens),onText:onText);
  @override Future<String> completeResearch(List<Map<String,String>> messages,{int maxTokens=768,void Function(String)? onText})=>_stream(messages,maxTokens:maxTokens.clamp(64,1024),onText:onText);
  Future<String> _stream(List<Map<String,String>> messages,{required int maxTokens,void Function(String)? onText}) async {
    final epoch=_epoch;
    final session=await _session('chat');
    final timer=Stopwatch()..start();
    HttpClientRequest? request;
    try {
      request=await session.client.postUrl(Uri(scheme:'http',host:'127.0.0.1',port:session.port,path:'/v1/chat/completions'));
      request.followRedirects=false;
      request.headers.set(HttpHeaders.authorizationHeader,'Bearer ${session.token}');request.headers.contentType=ContentType.json;
      request.write(jsonEncode({'model':'local-chat','messages':messages,'temperature':0.25,'top_p':0.8,
        'max_tokens':maxTokens,'stream':true,'cache_prompt':true}));
      final response=await request.close().timeout(Duration(seconds:options.prefillSeconds),onTimeout:()=>throw TimeoutException('لم يبدأ المحرك الرد خلال ${options.prefillSeconds} ثانية. جرّب سريع وCPU أو قلّل طبقات GPU، ثم انسخ تشخيص الأداء؛ لم تُرسل البيانات إلى الإنترنت.',Duration(seconds:options.prefillSeconds)));
      if(response.statusCode!=200){request.abort();throw StateError('المحرك المحلي HTTP ${response.statusCode} — قلّل السياق أو راجع التشخيص');}
      var first=true;
      final content=await readAiSse(response,firstTokenTimeout:Duration(seconds:options.prefillSeconds),idleTimeout:Duration(seconds:options.idleSeconds),
        abort:()=>request?.abort(),onTimings:(timings){
          final speed=timings['predicted_per_second'];if(speed is num)lastTiming='$lastTiming؛ توليد ${speed.toStringAsFixed(2)} رمز/ثانية';
        },onText:(text){
          if(epoch!=_epoch||_closed)throw AiCancelled();
          if(first){first=false;lastTiming='أول نص بعد ${(timer.elapsedMilliseconds/1000).toStringAsFixed(1)} ثانية';stage(lastTiming);}
          onText?.call(text);
        });
      if(epoch!=_epoch||_closed)throw AiCancelled();
      if(content.trim().isEmpty)throw const FormatException('أعاد المحرك إجابة فارغة');
      return content.trim();
    } catch(e){
      request?.abort();
      // A cancelled/failed stream must not keep generating in the background.
      await session.close();_sessions.removeWhere((_,s)=>identical(s,session));
      if(epoch!=_epoch||_closed)throw AiCancelled();
      rethrow;
    }
  }
  @override void cancel() {
    _epoch++;
    final sessions=_sessions.values.toList();_sessions.clear();
    for(final session in sessions){unawaited(session.close());}
  }
  @override Future<void> stop() async {
    _closed=true;_epoch++;
    final sessions=_sessions.values.toList();_sessions.clear();
    await Future.wait(sessions.map((s)=>s.close()));
  }
}
