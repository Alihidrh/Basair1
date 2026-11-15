import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as path;
import 'package:http/http.dart' as http;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm;
import 'database.dart';
import 'original_data.dart';

class DownloadStatus {
  const DownloadStatus(this.filename,this.status,this.bytes,this.message);
  final String filename,status,message;
  final int bytes;
}
class UpdateFailure implements Exception {
  const UpdateFailure(this.code,this.uri,this.message,{this.retryable=false});
  final String code,message;
  final Uri uri;
  final bool retryable;
  @override String toString()=>'$message\nالرابط: $uri\nرمز التشخيص: $code';
}
class UpdateResult {
  const UpdateResult({required this.materials,required this.addedDocuments,required this.addedSegments,required this.backupPath,this.warnings=const []});
  final int materials,addedDocuments,addedSegments;
  final String backupPath;
  final List<String> warnings;
  String get summary=>'تم دمج التحديث في قاعدة التطبيق الداخلية: $addedDocuments مادة جديدة و$addedSegments مقطع جديد، مع مراجعة $materials مادة وحماية التعديلات الحالية.${warnings.isEmpty?'':'\nاكتمل تحديث النصوص والعناوين مع تنبيهات للوسائط الاختيارية: ${warnings.join('؛ ')}'}';
}

class UpdateService {
  UpdateService(this.store,{this.client,this.source,this.requestTimeout=const Duration(seconds:30),
    this.transferTimeout=const Duration(minutes:3),this.idleTimeout=const Duration(seconds:25),
    this.retryCount=1,this.retryDelay=const Duration(milliseconds:700)});
  final LibraryDatabase store;
  final http.Client? client;
  final Uri? source;
  final Duration requestTimeout,transferTimeout,idleTimeout,retryDelay;
  final int retryCount;
  static const baseUrl='https://edu.albayynat.net.ye/text/';
  // my_tags is a local/original-import file, not an online update dependency.
  static const names=<String>['new_ar_words.txt','new_ar_words_h.txt','new_s_link.txt','new_v_link.txt','my_tags.txt'];
  static const remoteNames=<String>['new_ar_words.txt','new_ar_words_h.txt','new_s_link.txt','new_v_link.txt'];
  // Observed in the original executable before content requests. Their response
  // schema is not yet verified, so diagnostics must not use them as a manifest.
  static const protocolNames=<String>['vr_new.txt','index_new.txt'];
  static const maxDownload=35*1024*1024;
  static final Set<String> _activeDatabases={};

  static Uri validateSource(String value) {
    final uri=Uri.tryParse(value.trim());
    if(uri==null||uri.scheme!='https'||uri.host.isEmpty||uri.userInfo.isNotEmpty||uri.hasQuery||uri.hasFragment||uri.path.toLowerCase().endsWith('.txt')) {
      throw const FormatException('أدخل رابط مجلد التحديث الموثوق بصيغة https://host/text/ دون اسم ملف أو بيانات دخول');
    }
    return uri.replace(path:uri.path.endsWith('/')?uri.path:'${uri.path}/');
  }
  Future<Uri> configuredSource() async {
    if(source!=null)return validateSource(source.toString());
    final saved=await store.db.query('local_meta',where:'key=?',whereArgs:['content_update_base_url']);
    return validateSource(saved.isEmpty?baseUrl:saved.single['value'].toString());
  }
  Future<void> saveSource(String value) async {
    final uri=validateSource(value);
    await store.db.insert('local_meta',{'key':'content_update_base_url','value':uri.toString()},conflictAlgorithm:ConflictAlgorithm.replace);
  }
  bool _allowedRedirect(Uri target,Uri base)=>target.scheme=='https'&&target.userInfo.isEmpty&&
    target.host==base.host&&target.port==base.port;

  UpdateFailure _describe(Object error,Uri uri) {
    if(error is UpdateFailure)return error;
    if(error is HandshakeException||error is TlsException||RegExp('certificate|handshake|CERTIFICATE_VERIFY',caseSensitive:false).hasMatch(error.toString())) {
      return UpdateFailure('tls',uri,'فشل التحقق الآمن من شهادة الخادم. لم يتم تجاوز الحماية؛ يلزم رابط بشهادة صالحة أو إصلاح شهادة الموقع.');
    }
    if(error is TimeoutException)return UpdateFailure('timeout',uri,'انتهت مهلة الاتصال أو توقف الخادم عن إرسال البيانات. قد يكون المصدر متوقفًا أو غير متاح من شبكتك.',retryable:true);
    final detail=error.toString();
    if(error is SocketException||error is http.ClientException) {
      final dns=RegExp('host lookup|name or service|resolve|nodename',caseSensitive:false).hasMatch(detail);
      return UpdateFailure(dns?'dns':'network',uri,dns?'تعذر العثور على عنوان خادم التحديث. تحقق من الرابط وDNS والاتصال.':'تعذر الاتصال بخادم التحديث. تحقق من توفر الموقع والاتصال وإعدادات الشبكة.\n$detail',retryable:true);
    }
    return UpdateFailure('invalid_response',uri,'تعذر قبول استجابة التحديث: $detail');
  }
  Future<Uint8List> _download(http.Client active,Uri original,void Function(int)? progress,{int maxBytes=maxDownload}) async {
    var uri=original;
    final visited=<Uri>{};
    for(var redirects=0;redirects<=3;redirects++) {
      if(!visited.add(uri))throw UpdateFailure('redirect_loop',uri,'الخادم يعيد التحويل إلى الرابط نفسه');
      final abort=Completer<void>();
      try {
        final request=http.AbortableRequest('GET',uri,abortTrigger:abort.future)..followRedirects=false;
        request.headers.addAll({'accept':'text/plain, application/octet-stream;q=0.8','user-agent':'Albaynat/8.2 (Flutter Windows Desktop)','cache-control':'no-cache'});
        final response=await active.send(request).timeout(requestTimeout);
        if([301,302,303,307,308].contains(response.statusCode)) {
          final location=response.headers['location'];
          if(location==null)throw UpdateFailure('redirect_missing',uri,'تحويل من الخادم دون رابط وجهة');
          final target=uri.resolve(location);
          if(!_allowedRedirect(target,original))throw UpdateFailure('redirect_untrusted',uri,'الخادم يحوّل إلى $target. لن يتم الانتقال تلقائيًا إلى نطاق آخر أو HTTP؛ اضبط رابط HTTPS الجديد الموثوق يدويًا.');
          uri=target;
          continue;
        }
        if(response.statusCode!=200) {
          throw UpdateFailure('http_${response.statusCode}',uri,'الخادم أعاد HTTP ${response.statusCode}',
            retryable:[408,429,500,502,503,504].contains(response.statusCode));
        }
        if((response.contentLength??0)>maxBytes)throw UpdateFailure('too_large',uri,'حجم التحديث يتجاوز الحد الآمن');
        final type=(response.headers['content-type']??'').toLowerCase();
        if(type.contains('text/html'))throw UpdateFailure('html_response',uri,'الخادم أعاد صفحة HTML وليس بيانات التطبيق؛ تحقق من رابط مجلد التحديث');
        final data=await (() async {
          final buffer=BytesBuilder(copy:false);
          var lastReport=0;
          await for(final chunk in response.stream.timeout(idleTimeout)) {
            if(buffer.length+chunk.length>maxBytes)throw UpdateFailure('too_large',uri,'حجم التحديث يتجاوز الحد الآمن');
            buffer.add(chunk);
            if(buffer.length-lastReport>=256*1024){lastReport=buffer.length;progress?.call(buffer.length);}
          }
          return buffer.takeBytes();
        })().timeout(transferTimeout);
        if(data.isEmpty)throw UpdateFailure('empty',uri,'الخادم أعاد محتوى فارغًا');
        return data;
      } finally {
        // Also cancels response streams on redirect, timeout and size rejection.
        if(!abort.isCompleted)abort.complete();
      }
    }
    throw UpdateFailure('redirect_limit',uri,'تجاوز الخادم عدد التحويلات المسموح');
  }
  Future<Uint8List> _withRetry(http.Client active,Uri uri,void Function(DownloadStatus)? report,{int maxBytes=maxDownload}) async {
    for(var attempt=0;;attempt++) {
      try {
        return await _download(active,uri,(bytes)=>report?.call(DownloadStatus(uri.pathSegments.last,'جارٍ التنزيل',bytes,'تم استلام $bytes بايت من $uri')),maxBytes:maxBytes);
      } catch(e) {
        final failure=_describe(e,uri);
        if(!failure.retryable||attempt>=retryCount)throw failure;
        report?.call(DownloadStatus(uri.pathSegments.last,'إعادة المحاولة',0,'${failure.message}\n$uri'));
        await Future<void>.delayed(retryDelay);
      }
    }
  }

  /// Read the two observed original endpoints without guessing their format or
  /// marking the library as synchronized. Intended for copyable diagnostics.
  Future<void> inspectOriginalProtocol({required void Function(DownloadStatus) onResult}) async {
    if(!_activeDatabases.add(store.databasePath))throw StateError('يوجد تحديث أو فحص جارٍ لهذه المكتبة');
    final active=client??http.Client();
    try {
      final base=await configuredSource();
      for(final name in protocolNames) {
        final uri=base.resolve(name);
        onResult(DownloadStatus(name,'فحص الأصل',0,uri.toString()));
        try {
          final data=await _withRetry(active,uri,onResult,maxBytes:64*1024);
          final value=utf8.decode(data).replaceFirst('\uFEFF','');
          if(RegExp(r'^\s*<(?:!doctype|html|head|body)\b',caseSensitive:false).hasMatch(value)) {
            throw UpdateFailure('html_response',uri,'استجابة HTML غير صالحة لفحص بروتوكول الأصل');
          }
          final preview=value.length>1200?'${value.substring(0,1200)}…':value;
          onResult(DownloadStatus(name,'تم الفحص فقط',data.length,'$uri\n$preview\nهذه استجابة تشخيصية؛ لم تُفسّر كقائمة ملفات ولم تُغيّر القاعدة.'));
        } catch(e) {
          onResult(DownloadStatus(name,'فشل الفحص',0,'$e'));
          rethrow;
        }
      }
    } finally {
      if(client==null)active.close();
      _activeDatabases.remove(store.databasePath);
    }
  }

  /// Import only the named payloads from a folder chosen by the user. Never
  /// traverse the original browser profile, modify its files, or trust manifest
  /// paths. Snapshot file metadata before/after all reads to reject in-progress
  /// downloads; parsing and the database transaction remain all-or-nothing.
  Future<UpdateResult> mergeOriginalDownloads(Directory directory,{void Function(DownloadStatus)? onResult}) async {
    if(!_activeDatabases.add(store.databasePath))throw StateError('يوجد تحديث جارٍ لهذه المكتبة؛ انتظر اكتماله');
    try {
      final files=<String,Uint8List>{};
      final snapshots=<String,FileStat>{};
      for(final name in names) {
        final file=File(path.join(directory.absolute.path,name));
        final kind=await FileSystemEntity.type(file.path,followLinks:false);
        if(kind==FileSystemEntityType.notFound&&name!='new_ar_words.txt'&&name!='new_ar_words_h.txt')continue;
        if(kind!=FileSystemEntityType.file)throw FormatException('ملف أصلي مطلوب غير متوفر أو ليس ملفًا عاديًا: $name');
        final stat=await file.stat();
        if(stat.size==0||stat.size>maxDownload)throw FormatException('حجم غير صالح لملف التنزيل: $name');
        final buffer=BytesBuilder(copy:false);
        await for(final chunk in file.openRead()) {
          if(buffer.length+chunk.length>maxDownload)throw FormatException('تجاوز ملف التنزيل الحجم الآمن: $name');
          buffer.add(chunk);
        }
        files[name]=buffer.takeBytes();
        snapshots[name]=stat;
        onResult?.call(DownloadStatus(name,'تمت القراءة',files[name]!.length,'قراءة تنزيل الأصل في الذاكرة فقط؛ لا تعديل لملف المصدر'));
      }
      for(final entry in snapshots.entries) {
        final stat=await File(path.join(directory.absolute.path,entry.key)).stat();
        if(stat.type!=FileSystemEntityType.file||stat.size!=entry.value.size||stat.modified!=entry.value.modified||files[entry.key]!.length!=stat.size) {
          throw FormatException('ملف التنزيل ما زال يتغير: ${entry.key}. انتظر اكتمال تنزيل التطبيق الأصلي ثم أعد المحاولة.');
        }
      }
      final catalog=OriginalCatalog(jsonDecode(await rootBundle.loadString('assets/legacy/localization.json')) as Map<String,dynamic>);
      final batch=parseOriginalUpdate(files,catalog);
      final before=await store.statistics();
      final backup=await store.backup();
      final n=await store.importEntries(batch.entries,source:'original_download_folder',originalTags:batch.tags,
        metadata:{'last_content_update':DateTime.now().toUtc().toIso8601String(),'last_content_update_source':'original_download_folder'});
      final after=await store.statistics();
      onResult?.call(const DownloadStatus('قاعدة البيانات الداخلية','تم الدمج',0,'دُمجت تنزيلات الأصل دون نسخها إلى ملفات تحديث جديدة أو تعديلها'));
      return UpdateResult(materials:n,addedDocuments:after['documents']!-before['documents']!,
        addedSegments:after['segments']!-before['segments']!,backupPath:backup);
    } finally {
      _activeDatabases.remove(store.databasePath);
    }
  }

  /// Required text and index data are validated together; optional media never
  /// prevents a valid text update. No download is written as a separate file.
  Future<UpdateResult> updateDatabase({void Function(DownloadStatus)? onResult}) async {
    if(!_activeDatabases.add(store.databasePath))throw StateError('يوجد تحديث جارٍ لهذه المكتبة؛ انتظر اكتماله');
    final active=client??http.Client();
    try {
      final base=await configuredSource();
      final files=<String,Uint8List>{};
      final warnings=<String>[];
      final catalog=OriginalCatalog(jsonDecode(await rootBundle.loadString('assets/legacy/localization.json')) as Map<String,dynamic>);
      for(final name in remoteNames) {
        final required=name=='new_ar_words.txt'||name=='new_ar_words_h.txt';
        final uri=base.resolve(name);
        onResult?.call(DownloadStatus(name,'جارٍ الاتصال',0,uri.toString()));
        try {
          final data=await _withRetry(active,uri,onResult);
          files[name]=data;
          if(!required) {
            // Validate each optional addition independently, preserving text sync.
            try {parseOriginalUpdate(files,catalog);} catch(_) {files.remove(name);rethrow;}
          }
          onResult?.call(DownloadStatus(name,'تم الاستلام',data.length,'استُلمت البيانات في الذاكرة من $uri'));
        } catch(e) {
          if(required) {
            onResult?.call(DownloadStatus(name,'فشل',0,'$e\nلم يتم دمج التحديث'));
            rethrow;
          }
          warnings.add('$name: $e');
          onResult?.call(DownloadStatus(name,'تنبيه اختياري',0,'تعذر تحديث هذا الملف؛ سيستمر تحديث النصوص والعناوين.\n$e'));
        }
        // Catch invalid required data before waiting for optional media requests.
        if(name=='new_ar_words_h.txt')parseOriginalUpdate(files,catalog);
      }
      final batch=parseOriginalUpdate(files,catalog);
      final before=await store.statistics();
      final backup=await store.backup();
      final n=await store.importEntries(batch.entries,source:'online_direct_database',originalTags:batch.tags,
        metadata:{'last_content_update':DateTime.now().toUtc().toIso8601String(),'last_content_update_source':base.toString()});
      final after=await store.statistics();
      onResult?.call(DownloadStatus('قاعدة البيانات الداخلية','تم الدمج',0,'اكتملت المعاملة؛ لم تُنشأ ملفات تحديث منفصلة'));
      return UpdateResult(materials:n,addedDocuments:after['documents']!-before['documents']!,
        addedSegments:after['segments']!-before['segments']!,backupPath:backup,warnings:warnings);
    } finally {
      if(client==null)active.close();
      _activeDatabases.remove(store.databasePath);
    }
  }
}
