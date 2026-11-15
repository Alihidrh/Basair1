import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:path/path.dart' as p;

abstract class AiBackend {
  Future<List<double>> embed(String text);
  Future<String> complete(List<Map<String,String>> messages,{int maxTokens=700});
  void cancel();
  Future<void> stop();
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
  int? exit;
  void capture(String text) { log='$log$text';if(log.length>4000)log=log.substring(log.length-4000); }
  Future<void> close() async {
    client.close(force:true);
    process.kill();
    try {await process.exitCode.timeout(const Duration(seconds:3));}
    catch(_){process.kill(ProcessSignal.sigkill);}
  }
}

/// Bundled llama.cpp only. No remote URL, cloud API, model downloader or shell.
/// Every child binds loopback, uses a fresh secret, and is stopped by the owner.
class LocalAiEngine implements AiBackend {
  LocalAiEngine({Directory? directory,this.acceleration='auto',this.onStatus}):
    directory=directory??Directory(p.join(p.dirname(Platform.resolvedExecutable),'ai'));
  final Directory directory;
  final String acceleration;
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
    '--parallel','1','--threads','${min(8,Platform.numberOfProcessors)}',
    '--ctx-size',role=='embedding'?'1024':'16384',
    '--batch-size',role=='embedding'?'1024':'256',
    '--ubatch-size',role=='embedding'?'1024':'128',
    '--n-gpu-layers',gpu?'99':'0','--no-warmup',
    if(!gpu)...['--device','none'],
    if(role=='embedding')...['--embeddings','--pooling','last'],
  ];

  Future<Map<String,dynamic>> _request(_EngineSession session,String route,{Map<String,dynamic>? body,Duration timeout=const Duration(minutes:8),bool terminateOnTimeout=true}) async {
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
        await for(final chunk in response.timeout(const Duration(minutes:3))) {
          if(buffer.length+chunk.length>8*1024*1024)throw const FormatException('استجابة المحرك تجاوزت الحد الآمن');
          buffer.add(chunk);
        }
        final text=utf8.decode(buffer.takeBytes());
        if(response.statusCode!=200)throw StateError('المحرك المحلي HTTP ${response.statusCode}: ${text.substring(0,min(500,text.length))}');
        return jsonDecode(text) as Map<String,dynamic>;
      })().timeout(timeout);
    } on TimeoutException {
      if(terminateOnTimeout){await session.close();_sessions.removeWhere((_,v)=>identical(v,session));}
      rethrow;
    }
  }

  Future<_EngineSession> _session(String role) async {
    if(_closed)throw AiCancelled();
    final existing=_sessions[role];
    if(existing!=null&&existing.exit==null)return existing;
    final epoch=_epoch;
    final model=role=='embedding'?embeddingPath:chatPath;
    if(!await File(model).exists())throw StateError('ملف النموذج غير موجود: $model. فك جميع ملحقات الإصدار بجوار التطبيق.');
    final modes=acceleration=='cpu'?['cpu']:acceleration=='gpu'?['vulkan']:['vulkan','cpu'];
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
        onStatus?.call('تحميل ${role=='embedding'?'نموذج البحث الدلالي':'نموذج المحادثة'} — $mode');
        final process=await Process.start(executable,arguments(role,port,model,mode=='vulkan'),
          workingDirectory:p.dirname(executable),environment:{'LLAMA_API_KEY':token,'LLAMA_LOG_COLORS':'0'},runInShell:false);
        session=_EngineSession(process,port,token);
        _sessions[role]=session;
        process.stdout.transform(utf8.decoder).listen(session.capture,onError:(_){});
        process.stderr.transform(utf8.decoder).listen(session.capture,onError:(_){});
        unawaited(process.exitCode.then((code)=>session!.exit=code));
        for(var i=0;i<180;i++) {
          if(epoch!=_epoch||_closed)throw AiCancelled();
          if(session.exit!=null)throw StateError('تعذر تحميل المحرك ($mode): ${session.log}');
          try {
            await _request(session,'/health',timeout:const Duration(seconds:2),terminateOnTimeout:false);
            if(epoch!=_epoch||_closed)throw AiCancelled();
            onStatus?.call('المحرك المحلي جاهز — $mode');
            return session;
          } on AiCancelled {rethrow;} catch(_){}
          await Future<void>.delayed(const Duration(seconds:1));
        }
        throw TimeoutException('تحميل النموذج استغرق أكثر من ثلاث دقائق؛ جرّب وضع CPU أو راجع الذاكرة وتعريف الشاشة.');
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

  @override Future<List<double>> embed(String text) async {
    final epoch=_epoch;
    final session=await _session('embedding');
    final result=await _request(session,'/v1/embeddings',body:{'input':text,'model':'local-embedding','encoding_format':'float'});
    if(epoch!=_epoch||_closed)throw AiCancelled();
    final vector=((result['data'] as List).single['embedding'] as List).map((n)=>(n as num).toDouble()).toList();
    if(vector.length!=1024||vector.any((v)=>!v.isFinite))throw const FormatException('أبعاد نموذج البحث لا تطابق الإصدار: يلزم Qwen3 Embedding 0.6B، 1024 بعدًا');
    return vector;
  }
  @override Future<String> complete(List<Map<String,String>> messages,{int maxTokens=700}) async {
    final epoch=_epoch;
    final session=await _session('chat');
    final result=await _request(session,'/v1/chat/completions',body:{'model':'local-chat','messages':messages,
      'temperature':0.25,'top_p':0.8,'max_tokens':maxTokens,'stream':false});
    if(epoch!=_epoch||_closed)throw AiCancelled();
    final content=(result['choices'] as List).first['message']['content'] as String?;
    if(content==null||content.trim().isEmpty)throw const FormatException('أعاد المحرك إجابة فارغة');
    return content.trim();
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
