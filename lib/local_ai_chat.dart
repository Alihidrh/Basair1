import 'ai_engine_adapter.dart' show AiAssignedTaskBackend;
import 'dart:async';
import 'ai_execution_event.dart';
import 'ai_runtime_identity.dart';
import 'local_ai_engine.dart';
import 'local_ai_service.dart';
import 'ai_pipeline_progress.dart' show AnswerStateText;
import 'local_ai_store.dart';

/// Persistence boundary for interactive chat. Raw answer()/benchmark calls are
/// deliberately separate and do not acquire a persisted session identity.
class LocalAiChat {
  LocalAiChat(this.store, this.service, {this.onStatus});
  final LocalAiStore store;
  final LocalAiService service;
  final void Function(String)? onStatus;
  bool _busy = false;
  int _epoch = 0;

  void cancel() {
    _epoch++;
    service.cancel();
  }

  void _check(int epoch) {
    if (epoch != _epoch) throw AiCancelled();
  }

  Future<void> send(
    String question, {
    int? session,
    String mode = 'chat',
    String analysisInput = '',
    List<String>? documentIds,
    Map<String, dynamic> context = const {},
    FutureOr<void> Function(int session)? onAccepted,
    void Function(String)? onText,
    String? resumeReadingRun,
    String? resumeTaskId,
  }) async {
    if (_busy) throw StateError('هناك طلب محادثة قيد التنفيذ');
    final query = question.trim();
    if (query.isEmpty ||
        query.runes.length > 3000 ||
        analysisInput.runes.length > 60000) {
      throw const FormatException(
        'حد السؤال 1–3000 حرف، والمرفق حتى 60000 حرف',
      );
    }
    if (service.options.profile == 'fast' && query.runes.length > 1600) {
      throw const FormatException(
        'السؤال طويل للوضع السريع؛ اختر متوازن أو موسع',
      );
    }
    _busy = true;
    service.lastTaskId=null;
    final preparation=Stopwatch()..start();
    String? executionIdentity;
    final epoch = _epoch;
    final backend = service.backend;
    final runtime = backend is AiChatRuntimeBackend
        ? backend as AiChatRuntimeBackend
        : null;
    var acquired = false;
    AiChatSnapshot? pending;
    var partial = '';
    try {
      await store.initialize();
      if(backend is AiAssignedTaskBackend){await (backend as AiAssignedTaskBackend).prepareTask(query,mode);_check(epoch);}
      final snapshot = await store.chatSnapshot(session);
      final saved = snapshot.runtimeIdentity;
      if (saved != null && runtime == null) {
        throw StateError(
          'المحرك الحالي لا يثبت بيئة المحادثة؛ لا استكمال صامت',
        );
      }
      if (runtime != null && saved == null && snapshot.messages.isNotEmpty) {
        throw StateError(
          'محادثة قديمة بلا بصمة تشغيل؛ تبقى للقراءة والنسخ. ابدأ محادثة جديدة بدل ختم رسائلها بأثر رجعي.',
        );
      }
      String? identity;
      if (runtime != null) {
        onStatus?.call(
          'فحص بصمة المحرك وDLL المجاورة قبل إرسال رسالة المحادثة…',
        );
        _check(epoch);
        identity = await runtime.prepareChatRuntime(
          includeRetrieval: mode != 'free',
          includeReranker: mode != 'free' && service.options.reranking,
        );
        acquired = true;
        parseChatRuntimeIdentity(identity);
        _check(epoch);
        if (saved != null && saved != identity) {
          throw StateError(
            'تغيرت ملفات المحركات/DLL أو إعدادات المحادثة. أعد البيئة السابقة أو ابدأ محادثة جديدة؛ لم تُضف الرسالة ولم تُحذف الرسائل السابقة.',
          );
        }
        await runtime.validateChatRuntime();
      }
      _check(epoch);
      if(backend is ExecutionIdentityBackend) {
        final indexed=mode=='free'?0:(await store.counts(documentIds:documentIds)).chunks;
        executionIdentity=await (backend as ExecutionIdentityBackend).prepareExecutionIdentity(
          retrieval:indexed>0,reranker:service.options.reranking&&mode!='free');
        _check(epoch);
      }
      pending = await store.beginChatTurn(
        snapshot,
        title: String.fromCharCodes(query.runes.take(70)),
        content: analysisInput.isEmpty
            ? query
            : '$query\n\n[نص/محادثة للتحليل]\n$analysisInput',
        context: context,
        runtimeIdentity: identity,
        checkCancelled: () => _check(epoch),
      );
      await onAccepted?.call(pending.session!);
      _check(epoch);
      final previous = snapshot.messages.toList();
      // A cancelled turn already stored this user input. Resume uses the same
      // preceding context, so completed review checkpoints still match.
      final content = analysisInput.isEmpty ? query : '$query\n\n[نص/محادثة للتحليل]\n$analysisInput';
      while ((resumeReadingRun != null||resumeTaskId!=null) && previous.isNotEmpty &&
          previous.last['role'] == 'user' && previous.last['content'] == content) {
        previous.removeLast();
      }
      preparation.stop();
      final reply = await service.answer(
        query,
        mode: mode,
        documentIds: documentIds,
        analysisInput: analysisInput,
        history: [
          for (final row in previous)
            if (row['role'] == 'user' || row['role'] == 'assistant')
              {
                'role': row['role'] as String,
                'content': row['content'] as String,
              },
        ],
        onText: (text) {
          partial = text;
          onText?.call(text);
        },
        resumeReadingRun: resumeReadingRun,resumeTaskId:resumeTaskId,
        executionIdentity:executionIdentity,runtimePreparationMs:preparation.elapsedMilliseconds,conversationId:pending.session,
      );
      _check(epoch);
      if (runtime != null) await runtime.validateChatRuntime();
      _check(epoch);
      // IA-27 (correction): only a COMPLETE reply is stored as an approved assistant turn. A partial, unverified or
      // interrupted reply is kept WITH its sources under a state-specific marker as `assistant_partial`: never lost,
      // never reused as assistant history.
      await store.finishChatTurn(
        pending,
        reply.state.chatPrefix == null ? reply.text : '${reply.state.chatPrefix}\n${reply.text}',
        sources: reply.sources,
        partial: !reply.state.approved,
        structured: reply.structured,
        checkCancelled: () => _check(epoch),
      );
    } catch (_) {
      if (pending != null && partial.isNotEmpty) {
        // Incomplete output is retained as unverified and NEVER reused as
        // assistant history, even after a runtime mismatch or cancellation.
        await store.finishChatTurn(
          pending,
          '[إجابة جزئية غير معتمدة — أُوقفت أو انقطعت العملية أو تغيرت بيئتها]\n$partial',
          partial: true,
          checkCancelled: () {},
        );
      }
      rethrow;
    } finally {
      if (acquired) runtime!.releaseChatRuntime();
      _busy = false;
    }
  }
}
