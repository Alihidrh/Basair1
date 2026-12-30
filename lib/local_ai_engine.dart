import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'ai_execution_event.dart';
import 'ai_generic_activation.dart';
import 'ai_model_identity.dart';
import 'ai_runtime_identity.dart';
import 'ai_environment.dart'
    show AiEnvironment, OllamaDeclaredProfile, ollamaEndpoint;
import 'ollama_dispatch_journal.dart';
import 'ollama_dispatch_recovery_gate.dart';
import 'ollama_weights_binding.dart';
import 'package:path/path.dart' as p;
import 'local_ai_options.dart';

const jaisModelBytes = 5592226016;
const jaisModelSha256 =
    'a8caa7fecf38d064f216f66d3d59641c1fbefdca9756af0703f4a872ab852eeb';

/// The reviewed Jais template requires bounded reasoning even when dispatch
/// uses a catalog-assigned binding. Never identify it from a filename/label.
/// The engine separately verifies the actual file hashes before launching.
bool matchesPinnedJais(WeightIdentity identity) =>
    identity.parts.length == 1 &&
    identity.parts.single.bytes == jaisModelBytes &&
    identity.parts.single.sha256 == jaisModelSha256;

TimeoutException localFirstTextTimeout({
  required int elapsedSeconds,
  required int context,
  required int threads,
  required int reasoningCharacters,
  Duration? duration,
}) => TimeoutException(
  'لم يبدأ توليد نص الإجابة بعد $elapsedSeconds ثانية '
  '(السياق $context، الخيوط $threads). '
  '${reasoningCharacters > 0 ? 'ورد استدلال داخلي دون جواب صالح. ' : ''}'
  'تحقق من الذاكرة المتاحة أو اختر خادم الغماري الداخلي المتحقق صراحة. '
  'لم يتبدل النموذج ولم تُرسل الأدلة تلقائيًا إلى خادم آخر.',
  duration,
);

/// Streaming validation does not load a multi-GB model into Dart memory.
Future<void> verifyAiModel(
  File file, {
  required int bytes,
  required String hash,
  WeightHashControl? control,
}) async {
  final before = await file.stat();
  if (before.size != bytes) {
    throw const FormatException(
      'حجم النموذج غير مطابق؛ قد يكون التنزيل ناقصًا',
    );
  }
  late WeightIdentity identity;
  try {
    identity = await hashModelWeights([
      file.path,
    ], control: control ?? WeightHashControl());
  } on WeightCancelled {
    throw AiCancelled();
  }
  final after = await file.stat();
  if (identity.parts.single.sha256 != hash ||
      after.size != before.size ||
      after.modified != before.modified) {
    throw const FormatException(
      'بصمة النموذج غير مطابقة أو تغير أثناء الفحص؛ لم يعتمد الملف',
    );
  }
}

/// In-process admission only: no OS lock, model identity, or remote unload proof.
/// Future generation backends must share [AiInferenceCoordinator.shared] and
/// retain their lease until resident models/requests are confirmed stopped.
enum AiInferenceEngine { llamaCpp, ollama }

class AiInferenceCoordinator {
  static final shared = AiInferenceCoordinator();
  AiInferenceLease? _active;

  AiInferenceEngine? get activeEngine => _active?.engine;

  /// Synchronous acquisition: no queued work or automatic backend switching.
  AiInferenceLease acquire(AiInferenceEngine engine) {
    if (_active != null) {
      throw StateError(
        'هناك محرك محجوز داخل بصائر؛ أنهِ المهمة وفرّغ نماذجه قبل تشغيل محرك آخر. لا يجري إيقاف خادم خارجي تلقائيًا.',
      );
    }
    return _active = AiInferenceLease._(this, engine);
  }
}

/// Immutable routing/configuration snapshot only, NOT a server identity,
/// permission grant, DNS pin, weight binding or proof of remote execution.
/// Capture the exact raw environment value read from AiEnvironmentStore.
class OllamaRequestTarget {
  OllamaRequestTarget._(this._environmentRaw, this.endpoint);

  factory OllamaRequestTarget.capture(String? environmentRaw) {
    if (environmentRaw != null && environmentRaw.length > 64 * 1024) {
      throw const FormatException('إعداد البيئة أكبر من حد ربط الطلب');
    }
    // Never echo raw settings or parser sources: unknown fields may be private.
    try {
      final environment = environmentRaw == null
          ? AiEnvironment()
          : AiEnvironment.decode(environmentRaw);
      return OllamaRequestTarget._(
        environmentRaw,
        ollamaEndpoint(environment.endpoint),
      );
    } catch (_) {
      throw const FormatException('إعداد البيئة غير صالح لربط الطلب');
    }
  }

  final String? _environmentRaw;
  final Uri endpoint;
  Uri get generateUri => endpoint.replace(path: '/api/generate');

  bool _sameAs(OllamaRequestTarget other) =>
      endpoint == other.endpoint && _environmentRaw == other._environmentRaw;

  /// The future sender must re-read settings immediately before dispatch, use
  /// its actual request URI and disable redirects. This does not perform IO or
  /// close the DB-read/send race; do not manufacture these arguments from this
  /// snapshot instead of observing the adapter's actual state.
  void _checkDispatch(String? currentEnvironmentRaw, Uri requestUri) {
    if (currentEnvironmentRaw != _environmentRaw || requestUri != generateUri) {
      throw StateError('تغيرت بيئة الطلب أو عنوانه؛ لم يعتمد الإرسال');
    }
  }
}

/// Frozen /api/generate text body. This is not a sender, server identity,
/// content approval, or permission to use a different body/endpoint/model.
class OllamaTextSubmission {
  OllamaTextSubmission._(
    this._request,
    this.wireJson,
    this.wireBytes,
    this.streaming,
  );
  final OllamaInferenceRequest _request;
  final String wireJson;
  final List<int> wireBytes;

  /// Response framing is pinned to the same stream flag frozen in wireJson.
  final bool streaming;
  OllamaTextPermit? _permit;
  bool _denied = false, _reviewing = false;
  OllamaRequestTarget get target => _request.target;
  String get model => _request.model;
  int get byteLength => wireBytes.length;

  void _checkUnsent() {
    _request._checkActive();
    if (_request._dispatched ||
        !identical(_request._textSubmission, this) ||
        _denied) {
      throw StateError('حزمة النصوص قديمة أو ملغاة أو بدأ إرسالها');
    }
  }

  /// Trusted UI boundary: call ONLY for an explicit user confirmation after
  /// showing destination and the frozen body. This method cannot attest a
  /// human gesture against arbitrary application code in the same isolate.
  OllamaTextPermit confirmForDispatch({
    Duration validFor = const Duration(minutes: 2),
  }) {
    _checkUnsent();
    if (_reviewing ||
        _permit != null ||
        validFor <= Duration.zero ||
        validFor > const Duration(minutes: 2)) {
      throw StateError('يلزم إذن جديد محدود لطلب جديد؛ لا يجدد الإذن نفسه');
    }
    return _permit = OllamaTextPermit._(this, validFor);
  }

  /// Single concurrent review; dismiss/decline/error permanently denies this
  /// frozen submission. A delayed approval cannot revive an abandoned request.
  Future<OllamaTextPermit?> review(
    Future<bool?> Function(OllamaTextSubmission) showDecision,
  ) async {
    _checkUnsent();
    if (_reviewing || _permit != null) {
      throw StateError('مراجعة الإذن قائمة أو انتهت');
    }
    _reviewing = true;
    try {
      final yes = await showDecision(this);
      _checkUnsent();
      if (yes != true) {
        deny();
        return null;
      }
      return _permit = OllamaTextPermit._(this, const Duration(minutes: 2));
    } catch (_) {
      deny();
      rethrow;
    } finally {
      _reviewing = false;
    }
  }

  /// Sticky denial/revocation only. After dispatch it cannot cancel the server
  /// or release admission; transport cancellation remains a separate action.
  void deny() {
    _denied = true;
    _permit?.revoke();
  }
}

/// One-use, request-owned, monotonic-lived UI decision; never persisted.
class OllamaTextPermit {
  OllamaTextPermit._(this._submission, this._validFor);
  final OllamaTextSubmission _submission;
  final Duration _validFor;
  final Stopwatch _age = Stopwatch()..start();
  bool _revoked = false, _consumed = false;
  bool get usable =>
      !_revoked &&
      !_consumed &&
      !_submission._denied &&
      !_submission._request._settled &&
      !_submission._request._dispatched &&
      identical(
        _submission._request._lease._ollamaRequest,
        _submission._request,
      ) &&
      _age.elapsed < _validFor;
  void revoke() => _revoked = true;
  void _consume(OllamaInferenceRequest request, String? actualBody) {
    _submission._checkUnsent();
    if (!usable ||
        !identical(_submission._request, request) ||
        actualBody != _submission.wireJson) {
      throw StateError('إذن النصوص غير صالح لهذا الطلب أو الجسم');
    }
    _consumed = true;
  }
}

class _OllamaPayloadBudget {
  int remaining = 64 * 1024;
  void consume(int units) {
    remaining -= units;
    if (remaining < 0) {
      throw const FormatException('خيارات النصوص أكبر من الحد');
    }
  }
}

void _validateOllamaPayloadValue(
  Object? value, [
  int depth = 0,
  _OllamaPayloadBudget? shared,
]) {
  final budget = shared ?? _OllamaPayloadBudget();
  budget.consume(8);
  if (depth > 6) {
    throw const FormatException('خيارات النصوص متداخلة أكثر من الحد');
  }
  if (value == null || value is bool) return;
  if (value is num && value.isFinite && value.abs() <= 9223372036854775807) {
    return;
  }
  if (value is String && value.length <= 8192 && _wellFormedOllamaText(value)) {
    budget.consume(value.length);
    return;
  }
  if (value is List && value.length <= 128) {
    for (final item in value) {
      _validateOllamaPayloadValue(item, depth + 1, budget);
    }
    return;
  }
  if (value is Map && value.length <= 64) {
    for (final entry in value.entries) {
      if (entry.key is! String ||
          !_validOllamaLifecycleText(entry.key) ||
          !_wellFormedOllamaText(entry.key as String)) {
        throw const FormatException('مفتاح خيار نصوص غير صالح');
      }
      budget.consume((entry.key as String).length);
      _validateOllamaPayloadValue(entry.value, depth + 1, budget);
    }
    return;
  }
  throw const FormatException('قيمة خيار نصوص غير صالحة؛ لم يعتمد الجسم');
}

/// Opaque ownership token; stale/double release cannot free a newer owner.
class AiInferenceLease {
  AiInferenceLease._(this._coordinator, this.engine);
  final AiInferenceCoordinator _coordinator;
  final AiInferenceEngine engine;
  OllamaInferenceRequest? _ollamaRequest;
  String? _ollamaModel;
  OllamaRequestTarget? _ollamaTarget;
  bool _ollamaMayBeResident = false;

  bool get hasPendingOllamaRequest => _ollamaRequest != null;
  bool get ollamaMayBeResident => _ollamaMayBeResident;

  /// Adapter-side lifecycle contract only; sends no HTTP and attests no server,
  /// weight identity or shutdown. Pins routing/configuration for this lease;
  /// the future connector must observe its actual request/response and settings.
  /// Never use this for metadata reads, which do not load models.
  OllamaInferenceRequest prepareOllamaRequest(
    String model, {
    required OllamaRequestTarget target,
    bool unload = false,
  }) {
    if (!identical(_coordinator._active, this) ||
        engine != AiInferenceEngine.ollama ||
        _ollamaRequest != null) {
      throw StateError('حجز Ollama غير نشط أو له طلب معلّق');
    }
    if (!_validOllamaLifecycleText(model) ||
        (_ollamaModel != null && model != _ollamaModel)) {
      throw ArgumentError('يلزم اسم النموذج نفسه دون تخمين مرادفات');
    }
    if (_ollamaTarget != null && !_ollamaTarget!._sameAs(target)) {
      throw StateError('لا يبدل عنوان Ollama أو إعداد البيئة داخل الحجز');
    }
    if (unload && !_ollamaMayBeResident) {
      throw StateError('لا يرسل تفريغ لنموذج لم يبدأ تحميله عبر هذا الحجز');
    }
    _ollamaModel = model;
    _ollamaTarget = target;
    return _ollamaRequest = OllamaInferenceRequest._(
      this,
      model,
      unload,
      target,
    );
  }

  void release() {
    if (!identical(_coordinator._active, this)) return;
    if (hasPendingOllamaRequest || ollamaMayBeResident) {
      throw StateError(
        'يبقى الحجز: الطلب معلّق أو لم يعتمد انتهاء التفريغ. قطع الاتصال أو قائمة إقامة فارغة ليسا تأكيدًا.',
      );
    }
    _coordinator._active = null;
  }
}

bool _validOllamaLifecycleText(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.length <= 512 &&
    value.trim() == value &&
    !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);

/// Opaque request ownership, not a network client or a remote unload receipt.
/// Completion requires BOTH a validated terminal response and drained transport.
/// A malformed response poisons this token; no reset/force-release is offered.
/// Socket cancellation/timeout alone leaves an unresolved request and its lease.
class OllamaInferenceRequest {
  OllamaInferenceRequest._(this._lease, this.model, this.unload, this.target);
  final AiInferenceLease _lease;
  final String model;
  final bool unload;
  final OllamaRequestTarget target;
  bool _dispatched = false;
  bool _terminal = false;
  bool _transportClosed = false;
  bool _invalidResponse = false;
  bool _settled = false;
  Object? _responseOwner;
  OllamaTextSubmission? _textSubmission;

  /// Freeze the full text body BEFORE consent. Only /api/generate text is
  /// represented; no chat tools/images/context or unreviewed extension fields.
  /// The future HTTP adapter must use this path for ALL text-bearing sends,
  /// then send wireBytes unchanged. Bodyless lifecycle simulation is not text
  /// permission. Identity, recovery, capability and content/P6 gates remain.
  OllamaTextSubmission prepareTextSubmission({
    required String prompt,
    String? system,
    String? template,
    Map<String, dynamic> options = const {},
    bool streaming = true,
    bool? think,
  }) {
    _checkActive();
    if (unload || _dispatched || _textSubmission != null) {
      throw StateError('لا تستبدل حزمة نصوص أو تضف نصًا للتفريغ');
    }
    if (!_wellFormedOllamaText(model) ||
        prompt.isEmpty ||
        prompt.length > 512 * 1024 ||
        !_wellFormedOllamaText(prompt) ||
        [system, template].any(
          (s) =>
              s != null && (s.length > 128 * 1024 || !_wellFormedOllamaText(s)),
        )) {
      throw const FormatException('نصوص الطلب غير صالحة أو تتجاوز حد المراجعة');
    }
    _validateOllamaPayloadValue(options);
    final encoded = jsonEncode({
      'model': model,
      'prompt': prompt,
      if (system != null) 'system': system,
      if (template != null) 'template': template,
      if (options.isNotEmpty) 'options': options,
      'stream': streaming,
      if (think != null) 'think': think,
    });
    final bytes = utf8.encode(encoded);
    if (bytes.length > 1024 * 1024) {
      throw const FormatException('جسم النصوص أكبر من حد المراجعة');
    }
    return _textSubmission = OllamaTextSubmission._(
      this,
      encoded,
      List<int>.unmodifiable(bytes),
      streaming,
    );
  }

  void _checkActive([Object? responseOwner]) {
    if (_settled ||
        !identical(_lease._coordinator._active, _lease) ||
        !identical(_lease._ollamaRequest, this) ||
        (_responseOwner != null && !identical(_responseOwner, responseOwner))) {
      throw StateError('رمز طلب قديم أو منتهٍ');
    }
  }

  /// Call immediately before dispatch, including a possibly-failing send.
  /// Failure after this point is uncertain, never equivalent to an unsent call.
  void markDispatched({
    required String? currentEnvironmentRaw,
    required Uri requestUri,
    OllamaTextPermit? textPermit,
    String? bodyJson,
  }) {
    _checkActive();
    if (_dispatched) throw StateError('بدأ إرسال الطلب بالفعل');
    target._checkDispatch(currentEnvironmentRaw, requestUri);
    if (_textSubmission != null) {
      if (textPermit == null) throw StateError('لم توافق على حزمة النصوص');
      textPermit._consume(this, bodyJson);
    } else if (textPermit != null || bodyJson != null) {
      throw StateError('يلزم تجهيز حزمة النصوص قبل الإذن والإرسال');
    }
    _dispatched = true;
    _lease._ollamaMayBeResident = true;
  }

  /// Safe only before dispatch; an unsent operation cannot have loaded a model.
  void abandonBeforeDispatch() {
    _checkActive();
    if (_dispatched) {
      throw StateError('قد وصل الطلب للخادم؛ لا يُهجر كطلب غير مرسل');
    }
    _settled = true;
    _lease._ollamaRequest = null;
  }

  /// The adapter must check HTTP status, framing and limits independently and
  /// call rejectResponse on ANY error, even after a previously valid done frame.
  /// Exact model matching is conservative: aliases are not runtime identity.
  /// No terminal replay is accepted after transport closure/cancellation.
  void observeTerminal(Object? response) => _observeTerminal(response);

  void _observeTerminal(Object? response, [Object? owner]) {
    _checkActive(owner);
    if (!_dispatched) throw StateError('لم يبدأ إرسال الطلب');
    if (_invalidResponse ||
        _terminal ||
        _transportClosed ||
        response is! Map ||
        response['done'] != true ||
        response['model'] != model ||
        !_validOllamaLifecycleText(response['done_reason']) ||
        (unload
            ? (response['done_reason'] != 'unload' ||
                  response['response'] != '')
            : response['done_reason'] == 'unload')) {
      _invalidResponse = true;
      throw const FormatException('نهاية طلب Ollama غير معتمدة؛ يبقى الحجز');
    }
    _terminal = true;
    _settleIfConfirmed();
  }

  void rejectResponse() => _rejectResponse();

  void _rejectResponse([Object? owner]) {
    _checkActive(owner);
    if (!_dispatched) throw StateError('لم يبدأ إرسال الطلب');
    _invalidResponse = true;
  }

  /// Call only after all response parsing/callbacks have drained. This does not
  /// assert server cancellation, nor allow release on EOF/disconnect alone.
  void finishTransport() => _finishTransport();

  void _finishTransport([Object? owner]) {
    if (_settled) return;
    _checkActive(owner);
    if (!_dispatched) throw StateError('لم يبدأ إرسال الطلب');
    _transportClosed = true;
    _settleIfConfirmed();
  }

  void _settleIfConfirmed() {
    if (!_terminal || !_transportClosed || _invalidResponse) return;
    _settled = true;
    _lease._ollamaRequest = null;
    if (unload) _lease._ollamaMayBeResident = false;
  }
}

/// Cancellation belongs to one response reader at a time, never to a server.
class OllamaResponseControl {
  bool _cancelled = false;
  void Function()? _abort;
  bool get cancelled => _cancelled;
  void cancel() {
    _cancelled = true;
    _abort?.call();
  }
}

/// Safe categories only: no external error object, message, cause or stack.
enum OllamaResponseFailureKind {
  source,
  callback,
  processing,
  dispatch,
  identity,
  recovery,
}

final class OllamaResponseFailure implements Exception {
  const OllamaResponseFailure._(this.kind);
  final OllamaResponseFailureKind kind;

  @override
  String toString() => switch (kind) {
    OllamaResponseFailureKind.source =>
      'تعذر قراءة مصدر استجابة Ollama؛ يبقى الحجز محفوظًا',
    OllamaResponseFailureKind.callback =>
      'تعذر عرض جزء من استجابة Ollama؛ يبقى الحجز محفوظًا',
    OllamaResponseFailureKind.processing =>
      'تعذرت معالجة استجابة Ollama؛ يبقى الحجز محفوظًا',
    OllamaResponseFailureKind.dispatch =>
      'تعذر إرسال الطلب إلى Ollama؛ يبقى الحجز محفوظًا',
    OllamaResponseFailureKind.identity =>
      'تغيّرت هوية الخادم/النموذج المعلنة أو تعذرت إعادة سبرها؛ لم يرسل الطلب',
    OllamaResponseFailureKind.recovery =>
      'تعذر تثبيت نتيجة الإرسال في سجل التعافي؛ راجع التعافي المستقل قبل إعادة المحاولة',
  };
}

/// Protocol completion only, not citation approval or runtime/weight identity.
class OllamaGenerationResult {
  OllamaGenerationResult._(
    this.text,
    this.thinking,
    this.doneReason,
    this.target,
    Map<String, int> timings,
  ) : declaredTimings = Map.unmodifiable(timings);
  final String text;
  final String thinking;
  final String doneReason;

  /// Routing provenance from the request, not independently attested identity.
  final OllamaRequestTarget target;
  final Map<String, int> declaredTimings;
}

/// One opaque id for the *declared* Ollama server/model configuration captured
/// by [OllamaDeclaredProfile]: endpoint, declared server version, registration
/// digest and declared configuration hash.
///
/// Pinning it refuses a frozen body when the declaration reviewed by the user
/// is no longer the one the server declares. It is NOT proof of GGUF/weights,
/// actual execution, P6 runtime identity, a DNS pin, or protection from a
/// dishonest server: the declaration is read from the server itself, the
/// sampler is trusted same-isolate code, and a caller can reuse any value.
class OllamaDeclaredProfileIdentity {
  OllamaDeclaredProfileIdentity._(
    this.id,
    this.endpoint,
    this.model,
    this.registrationDigest,
  );

  /// Trusted connector boundary: pass the id/endpoint/model of the SAME
  /// profile snapshot shown to the user, never values parsed from user input.
  factory OllamaDeclaredProfileIdentity.capture({
    required String id,
    required String endpoint,
    required String model,
    String? registrationDigest,
  }) {
    if (registrationDigest != null &&
        !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(registrationDigest)) {
      throw const FormatException('بصمة تسجيل إعلان الخادم غير صالحة');
    }
    if (!RegExp(
      r'^basair-ollama-declared-profile-v1:[0-9a-f]{64}$',
    ).hasMatch(id)) {
      throw const FormatException('معرّف إعلان الخادم غير صالح');
    }
    if (!_validOllamaLifecycleText(model)) {
      throw const FormatException('نموذج إعلان الخادم غير صالح');
    }
    final Uri normalized;
    try {
      normalized = ollamaEndpoint(endpoint);
    } catch (_) {
      throw const FormatException('عنوان إعلان الخادم غير صالح');
    }
    return OllamaDeclaredProfileIdentity._(
      id,
      normalized.toString(),
      model,
      registrationDigest,
    );
  }

  /// Copies only the reviewed declaration identity, not a capability or permit.
  factory OllamaDeclaredProfileIdentity.fromDeclaredProfile(
    OllamaDeclaredProfile profile,
  ) => OllamaDeclaredProfileIdentity.capture(
    id: profile.id,
    endpoint: profile.endpoint,
    model: profile.model,
    registrationDigest: parseDeclaredRegistration(profile.canonical).digest,
  );

  final String id, endpoint, model;

  /// `sha256:<hex>` registration digest the server declared in the snapshot
  /// this identity names, or null when the connector did not supply it.
  final String? registrationDigest;

  /// Exact normalized endpoint equality; identity.model is checked separately.
  bool matchesEndpoint(Uri other) => Uri.parse(endpoint) == other;

  bool matches(OllamaDeclaredProfileIdentity other) =>
      id == other.id &&
      endpoint == other.endpoint &&
      model == other.model &&
      registrationDigest == other.registrationDigest;
}

/// Binds one frozen dispatch to the P6 chat session/runtime identity it was
/// reviewed under.
///
/// This is a comparison against the application's own session state, NOT proof
/// that the engine ran, that weights loaded, or that a caller cannot forge the
/// value. It refuses a frozen body after the session environment changed or a
/// different session's identity was supplied.
class OllamaChatRuntimeBinding {
  OllamaChatRuntimeBinding._(this.sessionId, this.chatRuntimeIdentity);

  /// Trusted connector boundary: pass the session and its saved P6 identity,
  /// never values parsed from user input.
  factory OllamaChatRuntimeBinding.capture({
    required int sessionId,
    required String chatRuntimeIdentity,
  }) {
    if (sessionId <= 0) {
      throw const FormatException('معرّف جلسة المحادثة غير صالح');
    }
    if (!RegExp(
      r'^basair-chat-runtime-v1:[0-9a-f]{64}$',
    ).hasMatch(chatRuntimeIdentity)) {
      throw const FormatException('هوية بيئة المحادثة غير صالحة');
    }
    return OllamaChatRuntimeBinding._(sessionId, chatRuntimeIdentity);
  }

  final int sessionId;
  final String chatRuntimeIdentity;

  bool matches(String current) => current == chatRuntimeIdentity;
}

bool _wellFormedOllamaText(String value) {
  for (var i = 0; i < value.length; i++) {
    final c = value.codeUnitAt(i);
    if (c >= 0xd800 && c <= 0xdbff) {
      if (++i == value.length) return false;
      final low = value.codeUnitAt(i);
      if (low < 0xdc00 || low > 0xdfff) return false;
    } else if (c >= 0xdc00 && c <= 0xdfff) {
      return false;
    }
  }
  return true;
}

const _ollamaTimingKeys = {
  'total_duration',
  'load_duration',
  'prompt_eval_count',
  'prompt_eval_cached_count',
  'prompt_eval_duration',
  'eval_count',
  'eval_duration',
};

/// A bounded /api/generate response reader, NOT an HTTP sender or backend.
/// The future adapter must pass actual HTTP headers/status and the exact token
/// dispatched for that response, including its actual response URI. Routing
/// equality and approved text-body framing are checked; server/weight identity
/// is not inferred or attested. Bodyless lifecycle simulation has no approved
/// text body and still requires an explicit reader mode; it is not text consent.
/// Synchronous delta callbacks are provisional, never a persistence/approval
/// hook. No successful result before terminal AND clean EOF. Async callback
/// side effects are outside this reader and must not drive transport ownership.
/// Reader failures expose safe categories and an empty stack, never external
/// exception values. This cannot erase provisional text already shown to callers
/// or capture errors from asynchronous callback work outside this contract.
/// The trusted transport adapter must supply ALL Content-Encoding field values,
/// the actual response compression state, and the uncompressed byte length
/// (null ONLY if absent/unknown; normalize HttpClientResponse's -1 to null).
/// It must disable automatic decompression and pass the untransformed byte
/// stream. Only absent encoding or one identity token is supported. These
/// observations are not server identity, a wire-header parser, or an HTTP sender.
Future<OllamaGenerationResult> readOllamaGenerationResponse(
  Stream<List<int>> bytes, {
  required OllamaInferenceRequest request,
  required OllamaResponseControl control,
  required int statusCode,
  required Uri responseUri,
  required String contentType,
  required List<String> contentEncodings,
  required HttpClientResponseCompressionState compressionState,
  required int? contentLength,
  required bool streaming,
  Duration firstContentTimeout = const Duration(minutes: 3),
  Duration idleTimeout = const Duration(seconds: 45),
  Duration totalTimeout = const Duration(minutes: 30),
  int maxBytes = 8 * 1024 * 1024,
  int maxLineBytes = 1024 * 1024,
  int maxOutputChars = 2 * 1024 * 1024,
  int maxFrames = 65536,
  void Function(String delta)? onTextDelta,
  void Function(String delta)? onThinkingDelta,
}) => _readOllamaGenerationResponse(
  bytes,
  request: request,
  control: control,
  responseUri: responseUri,
  streaming: streaming,
  firstContentTimeout: firstContentTimeout,
  idleTimeout: idleTimeout,
  totalTimeout: totalTimeout,
  maxBytes: maxBytes,
  maxLineBytes: maxLineBytes,
  maxOutputChars: maxOutputChars,
  maxFrames: maxFrames,
  onTextDelta: onTextDelta,
  onThinkingDelta: onThinkingDelta,
  captureEnvelope: () => (
    statusCode: statusCode,
    contentType: contentType,
    contentEncodings: contentEncodings,
    compressionState: compressionState,
    contentLength: contentLength,
  ),
);

/// Read an already-received dart:io response without manufacturing its envelope.
/// Does NOT send, follow redirects, or attest the response URI/server/weights.
/// Without ownedClient, lifetime remains entirely the caller's responsibility.
/// Passing ownedClient transfers an EXCLUSIVE, per-request client only after
/// reader preconditions/ownership succeed. It is force-closed once in finally on
/// success, failure, cancellation or timeout; precondition rejection leaves it
/// with the caller. Never pass a shared client. The response/client association
/// is trusted input, not an attestation against arbitrary code in this isolate.
/// Closing a socket is not remote cancellation, unloading, or lease release.
/// The sender must disable redirects and automatic decompression BEFORE dispatch,
/// observe its actual response URI and enforce text permission/P6/identity/recovery.
/// It must also close its client on errors before ownership transfer. Rejecting
/// a redirect history here cannot undo any data a misconfigured sender leaked.
/// Metadata is inspected only after reader ownership and URI/mode validation;
/// an unread rejected response is not drained or treated as an unload proof.
Future<OllamaGenerationResult> readOllamaHttpGenerationResponse(
  HttpClientResponse response, {
  required OllamaInferenceRequest request,
  required OllamaResponseControl control,
  required Uri responseUri,
  required bool streaming,
  HttpClient? ownedClient,
  Duration firstContentTimeout = const Duration(minutes: 3),
  Duration idleTimeout = const Duration(seconds: 45),
  Duration totalTimeout = const Duration(minutes: 30),
  int maxBytes = 8 * 1024 * 1024,
  int maxLineBytes = 1024 * 1024,
  int maxOutputChars = 2 * 1024 * 1024,
  int maxFrames = 65536,
  void Function(String delta)? onTextDelta,
  void Function(String delta)? onThinkingDelta,
}) => _readOllamaGenerationResponse(
  response,
  request: request,
  control: control,
  responseUri: responseUri,
  streaming: streaming,
  firstContentTimeout: firstContentTimeout,
  idleTimeout: idleTimeout,
  totalTimeout: totalTimeout,
  maxBytes: maxBytes,
  maxLineBytes: maxLineBytes,
  maxOutputChars: maxOutputChars,
  maxFrames: maxFrames,
  onTextDelta: onTextDelta,
  onThinkingDelta: onThinkingDelta,
  captureEnvelope: () => _captureOllamaHttpEnvelope(response),
  closeOwnedClient: ownedClient == null
      ? null
      : () => ownedClient.close(force: true),
);

/// Dispatch ONE frozen /api/generate text body after a one-use text permit.
///
/// This is the only supported text-send path: it posts [submission] bytes
/// unchanged to the reserved generate URI over a dedicated, non-shared client
/// with redirects and automatic decompression disabled, consumes the permit
/// synchronously, then hands the live response and that client to
/// [readOllamaHttpGenerationResponse], which frame-checks, bounds and
/// force-closes it. Preconditions are checked before any connection; a permit
/// for another request/body, a denied submission, an already-dispatched request
/// or a control already in use never reaches the wire.
///
/// Identity gate: [reviewedServerIdentity] must be the declaration the user
/// reviewed for this frozen body/model/endpoint, and [resampleServerIdentity]
/// must perform FRESH bounded reads now (e.g. [captureOllamaDeclaredProfile])
/// and return its identity. Any drift or sampler failure refuses dispatch as a
/// safe [OllamaResponseFailureKind.identity] before any byte or permit use: the
/// request stays unsent and the permit stays usable. This is still a declaration
/// re-read, not weight attestation, execution proof or P6 runtime identity, and
/// a dishonest server or a caller-supplied sampler cannot be attested here.
///
/// Weights gate: [reviewedWeights] (from [bindOllamaWeightsToRegistration]) must
/// name the same model and the same registration digest the reviewed
/// declaration carries, and the fresh re-read must still declare that digest.
/// A mismatch (or a declaration without a digest) is a [StateError] before any
/// connection, permit use or journal write. The local hashing is point-in-time:
/// it does not prove the server executes those bytes, and a later swap of the
/// files (TOCTOU) is not detected.
///
/// P6 gate: [reviewedChatRuntime] must be the session/runtime identity the body
/// was reviewed under, and [readCurrentChatRuntimeIdentity] must freshly read
/// the current saved identity now. A different or unreadable identity refuses
/// dispatch before any connection or journal write. It compares application
/// session state only; it does not attest engine execution or weights.
///
/// Independent recovery: [dispatchJournal] must durably record a text-free
/// entry (session, declared identity, routing, body digest/size, never text)
/// BEFORE any connection or permit use, then record an outcome. A crash after
/// the entry and before its outcome stays visible to
/// [FileOllamaDispatchJournal.pendingDispatches] in a new process. A journal
/// failure refuses dispatch unsent; a failed outcome write after a completed
/// read reports [OllamaResponseFailureKind.recovery] and leaves the entry
/// unconfirmed, never a claimed clean result.
///
/// Recovery gate: [recoveryGate] is the startup scan of pending dispatches. It
/// must be clear before any new dispatch: an unresolved pending record refuses
/// the send with a safe [StateError] before any connection, permit use or
/// journal write, and stays refused until the user resolves it explicitly.
/// The gate records a decision; it never retries the earlier dispatch.
///
/// This is NOT server/weight identity, a P6 execution attestation, a DNS pin,
/// an unload receipt or a retry facility. A failed send after dispatch is
/// uncertain: the request is poisoned and the lease is kept.
/// Bodyless lifecycle/unload sending is deliberately unsupported here.
/// `readCurrentEnvironmentRaw` must be a synchronous re-read performed at this
/// call, not a snapshot taken earlier.
Future<OllamaGenerationResult> sendOllamaTextGeneration({
  required OllamaInferenceRequest request,
  required OllamaTextSubmission submission,
  required OllamaTextPermit textPermit,
  required OllamaResponseControl control,
  required OllamaDeclaredProfileIdentity reviewedServerIdentity,
  required Future<OllamaDeclaredProfileIdentity> Function()
  resampleServerIdentity,
  required OllamaWeightsBinding reviewedWeights,
  required OllamaChatRuntimeBinding reviewedChatRuntime,
  required String Function() readCurrentChatRuntimeIdentity,
  required OllamaDispatchJournal dispatchJournal,
  required OllamaDispatchRecoveryGate recoveryGate,
  required String? Function() readCurrentEnvironmentRaw,
  HttpClient Function()? openClient,
  Duration connectionTimeout = const Duration(seconds: 30),
  Duration firstContentTimeout = const Duration(minutes: 3),
  Duration idleTimeout = const Duration(seconds: 45),
  Duration totalTimeout = const Duration(minutes: 30),
  int maxBytes = 8 * 1024 * 1024,
  int maxLineBytes = 1024 * 1024,
  int maxOutputChars = 2 * 1024 * 1024,
  int maxFrames = 65536,
  void Function(String delta)? onTextDelta,
  void Function(String delta)? onThinkingDelta,
}) async {
  request._checkActive();
  if (control._abort != null) {
    throw StateError('التحكم مستخدم في قراءة أو إرسال آخر');
  }
  if (!identical(request._textSubmission, submission) || request._dispatched) {
    throw StateError('حزمة النصوص غير مرتبطة بهذا الطلب أو بدأ إرساله');
  }
  if (!identical(textPermit._submission, submission) || !textPermit.usable) {
    throw StateError('إذن النصوص غير صالح لهذا الطلب أو الجسم');
  }
  if (control.cancelled) throw AiCancelled();
  if (reviewedServerIdentity.model != submission.model ||
      !reviewedServerIdentity.matchesEndpoint(submission.target.endpoint)) {
    throw StateError('هوية الخادم المراجعة لا تطابق طلب النصوص أو عنوانه');
  }
  // Weights gate: the locally hashed weights must be the very registration the
  // reviewed server declaration names. Pure comparison, before any connection.
  if (reviewedWeights.model != submission.model ||
      reviewedServerIdentity.registrationDigest == null ||
      reviewedServerIdentity.registrationDigest !=
          reviewedWeights.registrationDigest) {
    throw StateError(
      'أوزان Ollama المثبتة لا تطابق تسجيل الخادم المراجع؛ لم يرسل الطلب',
    );
  }
  // P6 gate: the reviewed chat-runtime identity must still be the session's
  // current one. This is a fresh application-state read, not engine attestation.
  final String currentChatRuntime;
  try {
    currentChatRuntime = readCurrentChatRuntimeIdentity();
  } catch (_) {
    throw StateError('تعذر التحقق من هوية بيئة المحادثة؛ لم يرسل الطلب');
  }
  if (!reviewedChatRuntime.matches(currentChatRuntime)) {
    throw StateError('تغيّرت هوية بيئة المحادثة؛ لم يرسل الطلب');
  }
  // Recovery gate: an unresolved dispatch from an earlier run must be decided
  // before any new send. This is a local, synchronous check.
  recoveryGate.ensureClear();
  if (control.cancelled) throw AiCancelled();
  // Re-sample the declared identity BEFORE any generation bytes or permit use:
  // drift/failure is a clean, unsent refusal rather than an uncertain dispatch.
  OllamaDeclaredProfileIdentity observedIdentity;
  try {
    observedIdentity = await resampleServerIdentity();
  } catch (_) {
    if (control.cancelled) throw AiCancelled();
    Error.throwWithStackTrace(
      const OllamaResponseFailure._(OllamaResponseFailureKind.identity),
      StackTrace.empty,
    );
  }
  if (control.cancelled) throw AiCancelled();
  if (!reviewedServerIdentity.matches(observedIdentity) ||
      observedIdentity.registrationDigest !=
          reviewedWeights.registrationDigest) {
    Error.throwWithStackTrace(
      const OllamaResponseFailure._(OllamaResponseFailureKind.identity),
      StackTrace.empty,
    );
  }
  // Independent recovery: a text-free entry must be durable BEFORE any
  // connection or permit use, so a crash can never hide a dispatch attempt.
  OllamaDispatchJournalEntry journalEntry;
  try {
    journalEntry = await dispatchJournal.begin(
      sessionId: reviewedChatRuntime.sessionId,
      chatRuntimeIdentity: reviewedChatRuntime.chatRuntimeIdentity,
      serverIdentityId: reviewedServerIdentity.id,
      weightsBindingId: reviewedWeights.id,
      endpoint: reviewedServerIdentity.endpoint,
      model: reviewedServerIdentity.model,
      wireBytes: submission.wireBytes,
      targetUri: submission.target.generateUri,
    );
  } catch (_) {
    throw StateError('تعذر تسجيل بدء الإرسال في سجل التعافي؛ لم يرسل الطلب');
  }
  var journalSettled = false;
  Future<void> settleJournal(OllamaDispatchOutcome outcome) async {
    if (journalSettled) return;
    journalSettled = true;
    await dispatchJournal.settle(journalEntry, outcome);
  }

  Future<void> settleBestEffort(OllamaDispatchOutcome outcome) async {
    try {
      await settleJournal(outcome);
    } catch (_) {
      // An unwritten outcome leaves the entry unconfirmed; recovery stays
      // conservative instead of claiming a clean result.
    }
  }

  HttpClient? client;
  void Function()? abort;
  var handedToReader = false, finished = false;
  try {
    if (control.cancelled) throw AiCancelled();
    final opened = (openClient ?? HttpClient.new)();
    client = opened;
    opened
      ..connectionTimeout = connectionTimeout
      ..autoUncompress = false;
    final http = await opened.postUrl(submission.target.generateUri);
    http
      ..followRedirects = false
      ..maxRedirects = 0;
    http.headers.contentType = ContentType(
      'application',
      'json',
      charset: 'utf-8',
    );
    http.contentLength = submission.wireBytes.length;
    final requestUri = http.uri;
    abort = http.abort;
    control._abort = abort;
    // Environment re-read, permit consumption and the dispatch mark are one
    // synchronous step; no bytes are written if any of them rejects.
    request.markDispatched(
      currentEnvironmentRaw: readCurrentEnvironmentRaw(),
      requestUri: requestUri,
      textPermit: textPermit,
      bodyJson: submission.wireJson,
    );
    http.add(submission.wireBytes);
    final response = await http.close();
    if (identical(control._abort, abort)) control._abort = null;
    handedToReader = true;
    final result = await readOllamaHttpGenerationResponse(
      response,
      request: request,
      control: control,
      responseUri: requestUri,
      streaming: submission.streaming,
      ownedClient: opened,
      firstContentTimeout: firstContentTimeout,
      idleTimeout: idleTimeout,
      totalTimeout: totalTimeout,
      maxBytes: maxBytes,
      maxLineBytes: maxLineBytes,
      maxOutputChars: maxOutputChars,
      maxFrames: maxFrames,
      onTextDelta: onTextDelta,
      onThinkingDelta: onThinkingDelta,
    );
    finished = true;
    try {
      await settleJournal(OllamaDispatchOutcome.confirmed);
    } catch (_) {
      Error.throwWithStackTrace(
        const OllamaResponseFailure._(OllamaResponseFailureKind.recovery),
        StackTrace.empty,
      );
    }
    return result;
  } catch (error) {
    if (!finished) {
      await settleBestEffort(
        request._dispatched
            ? OllamaDispatchOutcome.uncertain
            : OllamaDispatchOutcome.aborted,
      );
    }
    // The reader already sanitised its own failure and closed the client.
    if (handedToReader) rethrow;
    if (control.cancelled) throw AiCancelled();
    if (error is StateError || error is ArgumentError) rethrow;
    // A dispatched request that never produced a response stays uncertain:
    // poison it so it cannot be reused, keep the lease, and expose no detail.
    if (request._dispatched && !request._settled) request._rejectResponse();
    throw const OllamaResponseFailure._(OllamaResponseFailureKind.dispatch);
  } finally {
    if (abort != null && identical(control._abort, abort)) {
      control._abort = null;
    }
    if (!finished) {
      // Closing twice is harmless; this covers failures before the reader ran.
      try {
        client?.close(force: true);
      } catch (_) {
        // Never render external close errors or release an uncertain lease.
      }
    }
  }
}

typedef _OllamaResponseEnvelope = ({
  int statusCode,
  String contentType,
  List<String> contentEncodings,
  HttpClientResponseCompressionState compressionState,
  int? contentLength,
});

bool _singleHttpToken(String value, String token) {
  if (value.length > 64) return false;
  final match = RegExp(
    '[ \t]*$token[ \t]*',
    caseSensitive: false,
  ).matchAsPrefix(value);
  return match != null && match.end == value.length;
}

_OllamaResponseEnvelope _captureOllamaHttpEnvelope(
  HttpClientResponse response,
) {
  if (response.redirects.isNotEmpty) {
    throw const FormatException('إعادة توجيه استجابة Ollama غير معتمدة');
  }
  final headers = response.headers;
  final types = headers[HttpHeaders.contentTypeHeader];
  if (types == null || types.length != 1 || types.single.length > 256) {
    throw const FormatException('يلزم نوع محتوى واحد محدود لاستجابة Ollama');
  }
  final lengths = headers[HttpHeaders.contentLengthHeader];
  final transfers = headers[HttpHeaders.transferEncodingHeader];
  if (transfers != null &&
      (transfers.length != 1 ||
          !_singleHttpToken(transfers.single, 'chunked') ||
          lengths != null)) {
    throw const FormatException('تأطير نقل استجابة Ollama غير معتمد');
  }
  // dart:io uses -1 for unknown length. Do not hide contradictory fields or
  // normalize other negative values into an apparently valid unknown length.
  final observedLength = response.contentLength;
  int? length;
  if (lengths != null) {
    if (lengths.length != 1 ||
        lengths.single.isEmpty ||
        lengths.single.length > 19) {
      throw const FormatException('طول استجابة Ollama غير معتمد');
    }
    final raw = lengths.single;
    final digits = RegExp(r'[0-9]+').matchAsPrefix(raw);
    length = int.tryParse(raw);
    if (digits == null ||
        digits.end != raw.length ||
        length == null ||
        length < 0 ||
        length != observedLength) {
      throw const FormatException('طول استجابة Ollama غير متسق');
    }
  } else if (observedLength != -1) {
    throw const FormatException('طول استجابة Ollama لا يطابق ترويساتها');
  }
  final encodings = headers[HttpHeaders.contentEncodingHeader];
  if (encodings != null && encodings.length != 1) {
    throw const FormatException('ترميز استجابة Ollama متعدد أو فارغ');
  }
  return (
    statusCode: response.statusCode,
    contentType: types.single,
    contentEncodings: encodings == null ? const [] : [encodings.single],
    compressionState: response.compressionState,
    contentLength: length,
  );
}

Future<OllamaGenerationResult> _readOllamaGenerationResponse(
  Stream<List<int>> bytes, {
  required OllamaInferenceRequest request,
  required OllamaResponseControl control,
  required Uri responseUri,
  required _OllamaResponseEnvelope Function() captureEnvelope,
  required bool streaming,
  void Function()? closeOwnedClient,
  Duration firstContentTimeout = const Duration(minutes: 3),
  Duration idleTimeout = const Duration(seconds: 45),
  Duration totalTimeout = const Duration(minutes: 30),
  int maxBytes = 8 * 1024 * 1024,
  int maxLineBytes = 1024 * 1024,
  int maxOutputChars = 2 * 1024 * 1024,
  int maxFrames = 65536,
  void Function(String delta)? onTextDelta,
  void Function(String delta)? onThinkingDelta,
}) async {
  if (maxBytes <= 0 ||
      maxBytes > 8 * 1024 * 1024 ||
      maxLineBytes <= 0 ||
      maxLineBytes > 1024 * 1024 ||
      maxOutputChars <= 0 ||
      maxOutputChars > 2 * 1024 * 1024 ||
      maxFrames <= 0 ||
      maxFrames > 65536 ||
      firstContentTimeout <= Duration.zero ||
      idleTimeout <= Duration.zero ||
      totalTimeout <= Duration.zero ||
      totalTimeout > const Duration(minutes: 30)) {
    throw ArgumentError('حدود قراءة Ollama غير صالحة');
  }
  request._checkActive();
  if (!request._dispatched ||
      request._transportClosed ||
      request._terminal ||
      request._invalidResponse ||
      control._abort != null) {
    throw StateError('يلزم طلب مرسل غير مقروء وتحكم غير مستخدم');
  }
  final owner = Object();
  request._responseOwner = owner;
  final done = Completer<OllamaGenerationResult>();
  final text = StringBuffer(), thinking = StringBuffer();
  final line = <int>[];
  Map<String, dynamic>? terminal;
  Map<String, int> timings = {};
  StreamSubscription<List<int>>? subscription;
  Timer? idle, wall;
  var finished = false, received = 0, frames = 0, outputChars = 0;

  void fail(Object error, {bool localControl = false}) {
    if (finished) return;
    finished = true;
    idle?.cancel();
    wall?.cancel();
    request._rejectResponse(owner);
    request._finishTransport(owner);
    // Boundaries below never retain/render external errors or their stacks.
    // Only cancellation/deadlines created here preserve their control type.
    final Object safeError;
    if (localControl || error is OllamaResponseFailure) {
      safeError = error;
    } else if (error is FormatException) {
      safeError = const FormatException(
        'استجابة Ollama غير معتمدة؛ يبقى النص جزئيًا والحجز محفوظًا',
      );
    } else {
      safeError = const OllamaResponseFailure._(
        OllamaResponseFailureKind.processing,
      );
    }
    done.completeError(safeError, StackTrace.empty);
  }

  void abort() => fail(AiCancelled(), localControl: true);
  void arm(Duration duration) {
    idle?.cancel();
    idle = Timer(
      duration,
      () => fail(
        TimeoutException(
          'توقفت استجابة Ollama؛ النص الظاهر جزئي والحجز باقٍ',
          duration,
        ),
        localControl: true,
      ),
    );
  }

  void publish(void Function(String)? callback, String value) {
    if (callback == null) return;
    try {
      callback(value);
    } catch (_) {
      throw const OllamaResponseFailure._(OllamaResponseFailureKind.callback);
    }
  }

  void parseLine() {
    if (finished) return;
    // utf8.decode silently strips a leading BOM on every call. NDJSON frames
    // must not turn a post-terminal BOM into an apparently empty line.
    if (line.length >= 3 &&
        line[0] == 0xef &&
        line[1] == 0xbb &&
        line[2] == 0xbf) {
      throw const FormatException('علامة BOM غير مسموحة في استجابة Ollama');
    }
    final value = utf8.decode(line); // Reject partial/malformed UTF-8.
    line.clear();
    if (value.codeUnits.every((c) => c == 32 || c == 9 || c == 13 || c == 10)) {
      return;
    }
    if (terminal != null || ++frames > maxFrames) {
      throw const FormatException('بيانات بعد نهاية Ollama أو إطارات زائدة');
    }
    // Bound nesting BEFORE jsonDecode, including unknown fields. Brackets in
    // quoted/escaped strings are not structure; duplicate keys are rejected.
    final stack = <int>[];
    final keys = <Set<String>?>[];
    var quoted = false, escaped = false, stringStart = 0;
    for (var i = 0; i < value.length; i++) {
      final c = value.codeUnitAt(i);
      if (quoted) {
        if (escaped) {
          escaped = false;
          continue;
        }
        if (c == 92) {
          escaped = true;
          continue;
        }
        if (c == 34) {
          quoted = false;
          var after = i + 1;
          while (after < value.length && ' \t\r\n'.contains(value[after])) {
            after++;
          }
          if (after < value.length &&
              value.codeUnitAt(after) == 58 &&
              keys.isNotEmpty &&
              keys.last != null) {
            final key =
                jsonDecode(value.substring(stringStart, i + 1)) as String;
            if (!keys.last!.add(key) || keys.last!.length > 128) {
              throw const FormatException('مفتاح JSON مكرر أو حقول زائدة');
            }
          }
        }
      } else if (c == 34) {
        quoted = true;
        stringStart = i;
      } else if (c == 123 || c == 91) {
        stack.add(c);
        keys.add(c == 123 ? <String>{} : null);
        if (stack.length > 16) throw const FormatException('تداخل JSON زائد');
      } else if (c == 125 || c == 93) {
        if (stack.isEmpty || stack.removeLast() != (c == 125 ? 123 : 91)) {
          throw const FormatException('بنية JSON غير صالحة');
        }
        keys.removeLast();
      }
    }
    final decoded = jsonDecode(value);
    if (decoded is! Map<String, dynamic> ||
        decoded.containsKey('error') ||
        decoded['model'] != request.model ||
        decoded['done'] is! bool ||
        decoded['response'] is! String ||
        (decoded.containsKey('thinking') && decoded['thinking'] is! String)) {
      throw const FormatException('إطار Ollama غير صالح أو خطأ من الخادم');
    }
    final chunk = decoded['response'] as String;
    final thought = decoded['thinking'] as String? ?? '';
    if (!_wellFormedOllamaText(chunk) || !_wellFormedOllamaText(thought)) {
      throw const FormatException('نص Ollama يحتوي محارف Unicode غير مكتملة');
    }
    final isDone = decoded['done'] as bool;
    final declared = <String, int>{};
    for (final key in _ollamaTimingKeys) {
      if (!decoded.containsKey(key)) continue;
      final n = decoded[key];
      if (n is! int || n < 0 || n > 0x7fffffffffffffff) {
        throw const FormatException('قياسات Ollama المعلنة غير صالحة');
      }
      declared[key] = n;
    }
    if ((!isDone && decoded.containsKey('done_reason')) ||
        (request.unload &&
            (!isDone || chunk.isNotEmpty || thought.isNotEmpty))) {
      throw const FormatException('نهاية أو محتوى تفريغ Ollama غير صالح');
    }
    if (isDone) {
      request._observeTerminal(decoded, owner);
      terminal = decoded;
      timings = declared;
    }
    outputChars += chunk.length + thought.length;
    if (outputChars > maxOutputChars) {
      throw const FormatException('نص Ollama تجاوز الحد الآمن');
    }
    text.write(chunk);
    thinking.write(thought);
    if (chunk.isNotEmpty || thought.isNotEmpty || isDone) arm(idleTimeout);
    if (chunk.isNotEmpty) publish(onTextDelta, chunk);
    if (!finished && thought.isNotEmpty) publish(onThinkingDelta, thought);
  }

  control._abort = abort;
  try {
    if (control.cancelled) {
      abort();
      return await done.future;
    }
    if (responseUri != request.target.generateUri) {
      throw const FormatException('عنوان الاستجابة لا يطابق الطلب المحجوز');
    }
    final submission = request._textSubmission;
    if (submission != null && submission.streaming != streaming) {
      throw const FormatException(
        'نمط الاستجابة لا يطابق حزمة النصوص المعتمدة',
      );
    }
    final (
      :statusCode,
      :contentType,
      :contentEncodings,
      :compressionState,
      :contentLength,
    ) = captureEnvelope();
    // Check the envelope after claiming this reader, before listen or deltas.
    // Do not silently accept a client-decoded body: Content-Length must describe
    // the same bytes that this reader counts. Never echo untrusted headers.
    if (compressionState != HttpClientResponseCompressionState.notCompressed ||
        contentEncodings.length > 1) {
      throw const FormatException('ضغط استجابة Ollama غير مدعوم');
    }
    if (contentEncodings.isNotEmpty) {
      final encoding = contentEncodings.single;
      final identity = encoding.length <= 64
          ? RegExp(
              r'[ \t]*identity[ \t]*',
              caseSensitive: false,
            ).matchAsPrefix(encoding)
          : null;
      if (identity == null || identity.end != encoding.length) {
        throw const FormatException('ترميز محتوى استجابة Ollama غير مدعوم');
      }
    }
    if (contentLength != null &&
        (contentLength < 0 || contentLength > maxBytes)) {
      throw const FormatException('طول استجابة Ollama المعلن غير مقبول');
    }
    final type = ContentType.parse(contentType);
    if (statusCode != 200 ||
        type.mimeType !=
            (streaming ? 'application/x-ndjson' : 'application/json') ||
        (type.charset != null && type.charset!.toLowerCase() != 'utf-8')) {
      throw const FormatException('حالة HTTP أو نوع استجابة Ollama غير مقبول');
    }
    arm(firstContentTimeout);
    wall = Timer(
      totalTimeout,
      () => fail(
        TimeoutException('تجاوزت استجابة Ollama المهلة الكلية', totalTimeout),
        localControl: true,
      ),
    );
    try {
      subscription = bytes.listen(
        (chunk) {
          if (finished) return;
          try {
            request._checkActive(owner);
            received += chunk.length;
            if (received > maxBytes ||
                (contentLength != null && received > contentLength)) {
              throw const FormatException(
                'استجابة Ollama تتجاوز طولها المعتمد',
              );
            }
            for (final byte in chunk) {
              if (finished) break;
              if (byte < 0 || byte > 255) {
                throw const FormatException('بايت غير صالح');
              }
              if (streaming && byte == 10) {
                parseLine();
                continue;
              }
              line.add(byte);
              if (line.length > maxLineBytes) {
                throw const FormatException('سطر Ollama كبير');
              }
            }
          } catch (e) {
            fail(e);
          }
        },
        onError: (Object _, StackTrace _) => fail(
          const OllamaResponseFailure._(OllamaResponseFailureKind.source),
        ),
        onDone: () {
          if (finished) return;
          try {
            if (contentLength != null && received != contentLength) {
              throw const FormatException(
                'انتهت استجابة Ollama بطول غير مطابق',
              );
            }
            parseLine();
            if (finished) return;
            if (terminal == null) {
              throw const FormatException('انتهت الاستجابة دون نهاية معتمدة');
            }
            request._finishTransport(owner);
            finished = true;
            idle?.cancel();
            wall?.cancel();
            done.complete(
              OllamaGenerationResult._(
                text.toString(),
                thinking.toString(),
                terminal!['done_reason'] as String,
                request.target,
                timings,
              ),
            );
          } catch (e) {
            fail(e);
          }
        },
      );
    } catch (_) {
      fail(const OllamaResponseFailure._(OllamaResponseFailureKind.source));
    }
    return await done.future;
  } catch (e) {
    if (!finished) fail(e);
    return await done.future;
  } finally {
    idle?.cancel();
    wall?.cancel();
    if (identical(control._abort, abort)) control._abort = null;
    // A hostile/custom stream may never complete its cancel Future. Detach the
    // listener without letting that future keep this operation or its control.
    try {
      unawaited(
        subscription?.cancel().catchError((Object _) {}) ??
            Future<void>.value(),
      );
    } catch (_) {
      // A custom subscription may throw synchronously from cancel as well.
      // Cleanup must not leak its exception or replace the settled result.
    }
    try {
      // Do not await a hostile subscription's cancel Future before closing.
      // This is local resource cleanup only, never proof of remote unload.
      closeOwnedClient?.call();
    } catch (_) {
      // Never render external close errors, leak their stacks, replace the
      // settled result, or release an uncertain inference lease on this basis.
    }
  }
}

abstract class AiBackend {
  Future<List<double>> embed(String text);
  Future<String> complete(
    List<Map<String, String>> messages, {
    int maxTokens = 700,
  });
  void cancel();
  Future<void> stop();
}

abstract interface class AiStreamingBackend {
  Future<String> completeStreaming(
    List<Map<String, String>> messages, {
    int maxTokens = 160,
    void Function(String text)? onText,
  });
}

/// Research uses bounded per-section calls, independent of the quick-chat cap.
abstract interface class AiResearchBackend {
  Future<String> completeResearch(
    List<Map<String, String>> messages, {
    int maxTokens = 768,
    void Function(String text)? onText,
  });
}

/// A scoped, local-files guard. A fingerprint is not a capability certificate.
abstract interface class AiResearchRuntimeBackend {
  Future<String> prepareResearchRuntime({
    bool includeRetrieval = true,
    bool includeReranker = false,
  });
  Future<void> validateResearchRuntime();
  void releaseResearchRuntime();
}

/// Chat holds the same exclusive local-files lease as research, with its own ID.
abstract interface class AiChatRuntimeBackend {
  Future<String> prepareChatRuntime({
    bool includeRetrieval = true,
    bool includeReranker = false,
  });
  Future<void> validateChatRuntime();
  void releaseChatRuntime();
}

/// Scores must refer to the original input indices, never generated source IDs.
class AiRank {
  const AiRank(this.index, this.score);
  final int index;
  final double score;
}

abstract interface class AiRerankBackend {
  Future<List<AiRank>> rerank(String query, List<String> documents);
}

/// Exact token accounting for the CHAT model (IA-24 batch budgets). Backends
/// without a tokenizer simply do not implement it; callers then say so and use
/// a conservative character estimate.
abstract interface class AiTokenBudgetBackend {
  /// The real context size of the loaded chat session.
  Future<int> contextTokens();

  /// Tokens of the full templated prompt (`/apply-template` then `/tokenize`).
  Future<int> countPromptTokens(List<Map<String, String>> messages);

  /// Tokens of raw text (`/tokenize`, no special tokens).
  Future<int> countText(String text);
}

abstract interface class AiAnalysisBackend {
  Future<String> completeAnalysis(
    List<Map<String, String>> messages, {
    int maxTokens = 1024,
    void Function(String)? onText,
  });
}

List<AiRank> parseAiRanks(Map<String, dynamic> result, int count) {
  final rows = result['results'];
  if (rows is! List || rows.length != count) {
    throw const FormatException(
      'عدد نتائج إعادة الترتيب غير مطابق؛ لم تعتمد النتائج',
    );
  }
  final seen = <int>{};
  final ranks = <AiRank>[];
  for (final row in rows) {
    if (row is! Map || row['index'] is! int || row['relevance_score'] is! num) {
      throw const FormatException('استجابة إعادة ترتيب غير صالحة');
    }
    final index = row['index'] as int;
    final score = (row['relevance_score'] as num).toDouble();
    if (index < 0 || index >= count || !seen.add(index) || !score.isFinite) {
      throw const FormatException('معرف أو درجة إعادة ترتيب غير صالحة');
    }
    ranks.add(AiRank(index, score));
  }
  ranks.sort((a, b) {
    final c = b.score.compareTo(a.score);
    return c == 0 ? a.index.compareTo(b.index) : c;
  });
  return ranks;
}

abstract interface class AiBatchBackend {
  Future<List<List<double>>> embedMany(List<String> texts);
}

/// SSE parsing is independent of the HTTP client, including split UTF-8 bytes.
/// Content progress resets the idle deadline; heartbeats cannot hide a stall.
Future<String> readAiSse(
  Stream<List<int>> bytes, {
  required Duration firstTokenTimeout,
  required Duration idleTimeout,
  Duration totalTimeout = const Duration(minutes: 30),
  void Function(String)? onText,
  void Function(Map<String, dynamic>)? onTimings,
  void Function(int)? onReasoningProgress,
  void Function(String)? onFinish,
  void Function()? abort,
}) {
  final done = Completer<String>();
  final text = StringBuffer();
  final event = <String>[];
  Timer? idle, wall;
  StreamSubscription<String>? subscription;
  var finished = false, received = 0;
  void cleanup() {
    idle?.cancel();
    wall?.cancel();
    unawaited(subscription?.cancel() ?? Future<void>.value());
  }

  void fail(Object error, StackTrace stack) {
    if (done.isCompleted) return;
    cleanup();
    abort?.call();
    done.completeError(error, stack);
  }

  void arm(Duration duration, String phase) {
    idle?.cancel();
    idle = Timer(
      duration,
      () => fail(
        TimeoutException(
          '$phase. جرّب الوضع السريع/CPU أو قلّل السياق، ثم انسخ التشخيص. النص الظاهر جزئي وليس إجابة مكتملة.',
          duration,
        ),
        StackTrace.current,
      ),
    );
  }

  void flush() {
    if (event.isEmpty || done.isCompleted) return;
    final data = event.join('\n');
    event.clear();
    if (data == '[DONE]') {
      finished = true;
      cleanup();
      done.complete(text.toString());
      return;
    }
    try {
      final value = jsonDecode(data) as Map<String, dynamic>;
      if (value['error'] != null) {
        throw StateError('خطأ المحرك المحلي: ${value['error']}');
      }
      if (value['timings'] is Map) {
        onTimings?.call(Map<String, dynamic>.from(value['timings'] as Map));
      }
      final choices = value['choices'] as List? ?? [];
      if (choices.isNotEmpty) {
        final choice = choices.first as Map;
        final delta = choice['delta'] as Map? ?? {};
        final reasoning = delta['reasoning_content'] ?? delta['reasoning'];
        if (reasoning is String && reasoning.isNotEmpty) {
          // Report only a size, never reasoning text. Hidden analysis does
          // not count as answer text or extend the first-text deadline.
          onReasoningProgress?.call(reasoning.length);
        }
        final content = delta['content'];
        if (content is String && content.isNotEmpty) {
          text.write(content);
          arm(idleTimeout, 'توقف توليد الإجابة');
          onText?.call(text.toString());
        }
        if (choice['finish_reason'] != null) {finished = true;onFinish?.call(choice['finish_reason'].toString());}
      }
    } catch (e, stack) {
      fail(e, stack);
    }
  }

  arm(firstTokenTimeout, 'لم يبدأ المحرك توليد النص ضمن مهلة تجهيز السؤال');
  wall = Timer(
    totalTimeout,
    () => fail(
      TimeoutException('تجاوزت العملية حد الأمان الكلي', totalTimeout),
      StackTrace.current,
    ),
  );
  subscription = bytes
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(
        (line) {
          received += line.length;
          if (received > 8 * 1024 * 1024) {
            fail(
              const FormatException('البث تجاوز الحد الآمن'),
              StackTrace.current,
            );
            return;
          }
          if (line.isEmpty) {
            flush();
          } else if (line.startsWith('data:')) {
            event.add(line.substring(5).trimLeft());
          }
        },
        onError: (Object e, StackTrace stack) => fail(e, stack),
        onDone: () {
          flush();
          if (done.isCompleted) return;
          if (finished) {
            cleanup();
            done.complete(text.toString());
          } else {
            fail(
              StateError(
                'انقطع الاتصال قبل اكتمال الإجابة؛ النص الظاهر جزئي. أعد المحاولة أو انسخ التشخيص.',
              ),
              StackTrace.current,
            );
          }
        },
      );
  return done.future;
}

class AiCancelled implements Exception {
  @override
  String toString() => 'أُوقفت العملية؛ يمكنك المتابعة لاحقًا.';
}

bool aiMemoryFailure(String log) => RegExp(
  r'out of (?:host |device )?memory|bad_alloc|not enough memory|insufficient memory|failed to allocate|failed to alloc|cannot allocate|allocation.*failed|vk_error_out_of_(?:device|host)_memory',
  caseSensitive: false,
).hasMatch(log);

class AiLoadAttempt {
  const AiLoadAttempt(this.context, this.safe);
  final int context;
  final bool safe;
}

List<AiLoadAttempt> aiLoadAttempts(String role, AiOptions options) {
  final desired = role == 'embedding' ? 1024 : options.context;
  final first = options.memorySafety ? min(desired, 4096) : desired;
  final plans = [AiLoadAttempt(first, options.memorySafety)];
  for (final context in [min(desired, 8192), min(desired, 4096)]) {
    if (context <= first && !plans.any((p) => p.context == context && p.safe)) {
      plans.add(AiLoadAttempt(context, true));
    }
  }
  return plans;
}

class AiEngineLoadFailure implements Exception {
  const AiEngineLoadFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Keep the established engine failure boundary while exposing an exact IA-32
/// budget reason. Existing callers still catch AiEngineLoadFailure.
class AiContextBudgetFailure extends AiEngineLoadFailure implements ExecutionBudgetFailure {
  const AiContextBudgetFailure(super.message);
  @override
  String get detail=>message;
  @override
  bool get measured=>true;
}


typedef AiProcessLauncher =
    Future<Process> Function(
      String executable,
      List<String> arguments,
      String workingDirectory,
      Map<String, String> environment,
    );
Future<Process> _launchAi(
  String executable,
  List<String> arguments,
  String workingDirectory,
  Map<String, String> environment,
) => Process.start(
  executable,
  arguments,
  workingDirectory: workingDirectory,
  environment: environment,
  runInShell: false,
);

class _EngineSession {
  _EngineSession(this.process, this.port, this.token, this.context);
  final Process process;
  final int port, context;
  final String token;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  String log = '', lineTail = '';
  String hardware = '';
  final safeLog = <String>[];
  int? exit;
  String? version;
  int? reportedContext;
  Map<String,Object?> execution={};
  void capture(String text) {
    log = '$log$text';
    if (log.length > 4000) log = log.substring(log.length - 4000);
    final merged = '$lineTail$text';
    final lines = merged.split('\n');
    lineTail = lines.removeLast();
    if (lineTail.length > 8192) {
      lineTail = lineTail.substring(lineTail.length - 8192);
    }
    for (final line in lines) {
      final build=RegExp(r'(?:build:|version:)\s*(.{1,180})',caseSensitive:false).firstMatch(line);
      if(build!=null)version=build[1]?.replaceAll(token,'[secret]');
      final ctx=RegExp(r'\bn_ctx(?:_per_seq)?\s*=\s*(\d+)').firstMatch(line);
      if(ctx!=null)reportedContext=int.tryParse(ctx[1]!);
      if (RegExp(
        r'ggml_vulkan:|offloaded \d+/\d+|loaded CPU backend|model buffer size|KV buffer size|build:|version:|n_ctx|error:|failed|unsupported|unknown|invalid|GGUF|out of.*memory',
      ).hasMatch(line)) {
        safeLog.add(line.replaceAll(token, '[secret]'));
        if (safeLog.length > 16) safeLog.removeAt(0);
        final match = RegExp(r'offloaded (\d+)/(\d+) layers').firstMatch(line);
        if (match != null) {
          hardware = '${match[1]}/${match[2]} طبقة على GPU حسب سجل المحرك';
        }
      }
    }
  }

  Future<void>? _closing;
  Future<void> close() async {
    final existing = _closing;
    if (existing != null) return existing;
    final closing = _close();
    _closing = closing;
    try {
      await closing;
    } finally {
      if (identical(_closing, closing)) _closing = null;
    }
  }

  Future<void> _close() async {
    client.close(force: true);
    if (exit != null) return;
    process.kill();
    try {
      exit = await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      // Sending kill is not proof that RAM/VRAM has been released.
      exit = await process.exitCode.timeout(const Duration(seconds: 3));
    }
  }
}

/// Operational paths only; internal database and index locations stay unchanged.
class AiLocalPaths {
  const AiLocalPaths({
    this.models = '',
    this.cpu = '',
    this.vulkan = '',
    this.modernCpu = '',
    this.modernVulkan = '',
    this.embedding = '',
    this.reranker = '',
    this.legacyChat = '',
  });
  final String models,
      cpu,
      vulkan,
      modernCpu,
      modernVulkan,
      embedding,
      reranker,
      legacyChat;
  factory AiLocalPaths.fromJson(Map<String, dynamic> json) {
    String value(String key) =>
        json[key] is String ? (json[key] as String).trim() : '';
    return AiLocalPaths(
      models: value('models'),
      cpu: value('cpu'),
      vulkan: value('vulkan'),
      modernCpu: value('modernCpu'),
      modernVulkan: value('modernVulkan'),
      embedding: value('embedding'),
      reranker: value('reranker'),
      legacyChat: value('legacyChat'),
    );
  }
  Map<String, String> toJson() => {
    'models': models,
    'cpu': cpu,
    'vulkan': vulkan,
    'modernCpu': modernCpu,
    'modernVulkan': modernVulkan,
    'embedding': embedding,
    'reranker': reranker,
    'legacyChat': legacyChat,
  };
  String executable(bool modern, String mode) => modern
      ? (mode == 'cpu' ? modernCpu : modernVulkan)
      : (mode == 'cpu' ? cpu : vulkan);
}

/// Resolve relative paths against the executable, never the changing process cwd.
String resolveAiPath(String path, String applicationRoot) =>
    p.normalize(p.isAbsolute(path) ? path : p.join(applicationRoot, path));

/// Local llama.cpp only. No remote URL, cloud API, model downloader or shell.
/// Every child binds loopback, uses a fresh secret, and is stopped by the owner.
class LocalAiEngine
    implements
        AiBackend,
        AiStreamingBackend,
        AiBatchBackend,
        AiResearchBackend,
        AiRerankBackend,
        AiTokenBudgetBackend,
        AiAnalysisBackend,
        AiResearchRuntimeBackend,
        AiChatRuntimeBackend,
        ExecutionTelemetryBackend,
        ExecutionIdentityBackend {
  LocalAiEngine({
    Directory? directory,
    this.acceleration = 'auto',
    this.jaisModelFile,
    this.genericChatBinding,
    this.paths = const AiLocalPaths(),
    String? applicationRoot,
    this.onStatus,
    this.options = const AiOptions(),
    this.launchProcess = _launchAi,
    this.onMemoryPressure,
    AiInferenceCoordinator? inferenceCoordinator,
  }) : inferenceCoordinator =
           inferenceCoordinator ?? AiInferenceCoordinator.shared,
       applicationRoot =
           applicationRoot ?? p.dirname(Platform.resolvedExecutable),
       directory = Directory(
         resolveAiPath(
           directory?.path ?? 'ai',
           applicationRoot ?? p.dirname(Platform.resolvedExecutable),
         ),
       );
  final Directory directory;
  final String applicationRoot;
  final AiLocalPaths paths;
  final AiInferenceCoordinator inferenceCoordinator;
  AiInferenceLease? _inferenceLease;
  bool _inferenceActive = false;
  final _retiring = <_EngineSession>{};

  void _reserveInference() {
    _inferenceLease ??= inferenceCoordinator.acquire(
      AiInferenceEngine.llamaCpp,
    );
  }

  Future<void> _checkRetirement() async {
    // Allow already-completed exit notifications from synchronous cancel() to
    // drain. A still-running process is rejected, not silently awaited/queued.
    await Future<void>.value();
    if (_retiring.isNotEmpty) {
      throw StateError(
        'انتظر تأكيد خروج عمليات المحرك السابقة قبل إعادة التحميل',
      );
    }
  }

  void _releaseInferenceIfIdle() {
    if (_inferenceActive ||
        _preparingRuntime ||
        _runtimeEpoch != null ||
        _retiring.isNotEmpty ||
        _boundRuntimes.values.any((e)=>e._sessions.isNotEmpty||e._retiring.isNotEmpty) ||
        _sessions.values.any((s) => s.exit == null)) {
      return;
    }
    _inferenceLease?.release();
    _inferenceLease = null;
  }

  /// All inference entry points, including indexing and benchmarks, use this
  /// non-reentrant admission. Idle resident sessions retain the engine lease.
  Future<T> _inference<T>(Future<T> Function() action) async {
    if (_closed) throw AiCancelled();
    if (_inferenceActive || _preparingRuntime) {
      throw StateError(
        'هناك طلب أو فحص بيئة قيد التنفيذ على المحرك؛ انتظر انتهاءه',
      );
    }
    _reserveInference();
    _inferenceActive = true;
    final epoch = _epoch;
    try {
      if (_retiring.isNotEmpty) await _checkRetirement();
      if(!_retainBoundResidents)await _closeBoundRuntimes();
      if (_closed || epoch != _epoch) throw AiCancelled();
      return await action();
    } finally {
      _inferenceActive = false;
      _releaseInferenceIfIdle();
    }
  }

  Future<void> _closeSession(_EngineSession session) async {
    _retiring.add(session);
    final watch=Stopwatch()..start();_observed('unload_started',_actual(session));
    try {
      await session.close();
      _observed(session.exit==null?'unload_unconfirmed':'unloaded',{..._actual(session),'elapsedMs':watch.elapsedMilliseconds,'exitCode':session.exit});
    } finally {
      if (session.exit != null) _retiring.remove(session);
      _releaseInferenceIfIdle();
    }
  }

  void _retireInBackground(_EngineSession session) {
    // cancel() is synchronous. Keep the lease until exit, even if close fails.
    unawaited(
      _closeSession(session).catchError((Object _) {
        _saveFailure(
          'لم يُؤكد خروج عملية المحرك؛ بقي الحجز لمنع تحميل متعارض.',
        );
      }),
    );
  }

  Map<String,AiGenericChatBinding> _runRoleBindings={};
  Map<String,AiGenericChatBinding> _runModelBindings={};
  final _verifiedAssignedWeights=<String,String>{};
  final _boundRuntimes=<String,LocalAiEngine>{};
  final _boundTelemetry=<String,StreamSubscription<Map<String,Object?>>>{};
  bool _retainBoundResidents=false;
  List<String>? _runPreparationRoles;
  void configureExecutionBindings({Map<String,AiGenericChatBinding> roles=const {},Map<String,AiGenericChatBinding> models=const {},List<String>? preparationRoles}) {
    if(_inferenceActive||_preparingRuntime||_executionIdentity!=null)throw StateError('لا تغيير للأوزان داخل عهدة تنفيذ متحققة');
    _runRoleBindings=Map.of(roles);_runModelBindings=Map.of(models);_runPreparationRoles=preparationRoles;
  }
  Map<String,String> get verifiedRuntimeFiles=>{for(final b in _runtimeBundles)b.executable:b.id};
  Future<void> _closeBoundRuntimes({String? except})async {
    for(final key in _boundRuntimes.keys.where((k)=>k!=except).toList()) {
      final engine=_boundRuntimes[key]!;
      await engine.stop();
      if(engine._retiring.isNotEmpty)throw StateError('لم يؤكد خروج نموذج مسند؛ لا تحميل متعارض');
      _boundRuntimes.remove(key);await _boundTelemetry.remove(key)?.cancel();
    }
  }
  Future<void> _verifyAssignedBinding(AiGenericChatBinding binding)async {
    if(_verifiedAssignedWeights[binding.registryId]==binding.identity.id) {await validateExecutionIdentity();return;}
    final control=WeightHashControl();_weightCheck=control;
    final timer=Stopwatch()..start();
    try {
      await verifyGenericChatBinding(binding,control:control);
      for(final path in binding.paths){_executionWeightStats[path]=await File(path).stat();}
      _verifiedAssignedWeights[binding.registryId]=binding.identity.id;
      _observed('weights_verified',{'requestedRegistryId':binding.registryId,'verifiedWeightsIdentity':binding.identity.id,
        'verificationMs':timer.elapsedMilliseconds,'freshHash':true});
    } on WeightCancelled {throw AiCancelled();}
    finally {if(identical(_weightCheck,control))_weightCheck=null;}
  }

  /// Existing engine/lease, shared by every assigned role. Child runtimes run
  /// the same load/token/template/generation code. The global lease is transferred
  /// synchronously, never released to permit an uncontrolled second inference.
  Future<T> withAssignedModel<T>(AiGenericChatBinding binding,Future<T> Function(LocalAiEngine) action,
    {required AiOptions executionOptions,String backendRole='chat',bool retainOtherModels=false,bool keepResident=true})async {
    if(_closed||_inferenceActive||_preparingRuntime||_runtimeEpoch==null||_executionIdentity==null)throw StateError('يلزم منسق بعهدة تشغيل متحققة قبل تبديل الدور');
    await validateResearchRuntime();
    if(_verifiedAssignedWeights[binding.registryId]!=binding.identity.id)throw StateError('الأوزان المسندة خارج سلطة المهمة الحالية');
    final epoch=_epoch;_inferenceActive=true;
    final key=_assignedKey(binding,executionOptions,backendRole);
    LocalAiEngine? selected;
    var succeeded=false;
    try {
      _retainBoundResidents=retainOtherModels;
      // Unregistered primary support sessions have no scoped residency budget.
      final sessions=_sessions.values.toList();_sessions.clear();await Future.wait(sessions.map(_closeSession));
      if(!retainOtherModels)await _closeBoundRuntimes(except:key);
      if(_closed||epoch!=_epoch)throw AiCancelled();
      selected=_boundRuntimes[key];
      if(selected==null||selected._closed) {
        selected=LocalAiEngine(directory:directory,applicationRoot:applicationRoot,paths:paths,acceleration:acceleration,
          genericChatBinding:binding,options:executionOptions,onStatus:onStatus,onMemoryPressure:onMemoryPressure,
          launchProcess:launchProcess,inferenceCoordinator:inferenceCoordinator);
        selected._runRoleBindings={backendRole:binding};
        selected._runtimeBundles.addAll(_runtimeBundles);selected._runtimeMissing.addAll(_runtimeMissing);
        selected._runtimeEpoch=selected._epoch;
        selected._executionIdentity=_executionIdentity;
        selected._actualWeightIds[backendRole]=binding.identity.id;
        for(final path in binding.paths){selected._executionWeightStats[path]=_executionWeightStats[path]!;}
        selected._verifiedAssignedWeights[binding.registryId]=binding.identity.id;
        _boundRuntimes[key]=selected;
        _boundTelemetry[key]=selected.executionTelemetry.listen((event)=>_observed(event['type'] as String,{...event,'requestedRegistryId':binding.registryId,'boundRole':backendRole}));
      }
      await selected.validateResearchRuntime();
      _inferenceLease?.release();_inferenceLease=null;
      selected._reserveInference();
      final result=await action(selected);
      if(_closed||epoch!=_epoch)throw AiCancelled();
      await selected.validateResearchRuntime();await validateExecutionIdentity();succeeded=true;return result;
    } finally {
      try {
        if(selected!=null&&(!succeeded||!keepResident)) {
          await selected.stop();_boundRuntimes.remove(key);await _boundTelemetry.remove(key)?.cancel();
        }
        if(selected!=null&&selected._retiring.isEmpty&&!selected._inferenceActive) {
          selected._inferenceLease?.release();selected._inferenceLease=null;
          if(!_closed)_reserveInference();
        }
      }finally {_inferenceActive=false;_releaseInferenceIfIdle();}
    }
  }
  String _assignedKey(AiGenericChatBinding binding,AiOptions options,String role)=>researchRuntimeId({}, {'weights':binding.identity.id,'paths':binding.paths,'options':options.toJson(),'backendRole':role});
  bool hasAssignedModel(AiGenericChatBinding binding,{required AiOptions executionOptions,String backendRole='chat'}) {
    final child=_boundRuntimes[_assignedKey(binding,executionOptions,backendRole)];
    return child!=null&&!child._closed&&child._sessions.values.any((s)=>s.exit==null);
  }
  Future<void> retireResidentModels()async {
    if(_inferenceActive||_preparingRuntime)throw StateError('لا تفريغ أثناء الاستدلال أو فحص المحرك');
    _retainBoundResidents=false;
    await _closeBoundRuntimes();
    final sessions=_sessions.values.toList();_sessions.clear();
    await Future.wait(sessions.map(_closeSession));
    if(_retiring.isNotEmpty)throw StateError('لم يؤكد خروج المحرك؛ لا تحميل بديل');
    _releaseInferenceIfIdle();
  }
  Future<T> withPrimaryBinding<T>(Future<T> Function() action)async {
    if(_inferenceActive||_preparingRuntime)throw StateError('هناك تبديل نموذج جارٍ');
    _retainBoundResidents=false;await _closeBoundRuntimes();return action();
  }
  Future<Map<String,Object?>> readyForAssignedRole(String role) =>_inference(()async=>_actual(await _session(role)));

  final _verifiedRelocatedRoles = <String>{};
  WeightHashControl? _weightCheck;
  WeightHashControl? _runtimeHash;
  bool _preparingRuntime = false;
  int? _runtimeEpoch;
  final _runtimeBundles = <AiRuntimeBundle>[];
  final _runtimeMissing = <String>[];

  @override
  Future<String> prepareResearchRuntime({
    bool includeRetrieval = true,
    bool includeReranker = false,
  }) async {
    if (_closed) throw AiCancelled();
    if (_preparingRuntime || _runtimeEpoch != null || _inferenceActive) {
      throw StateError('هناك فحص/بحث آخر يستخدم بيئة المحرك؛ أنهه أولًا');
    }
    _reserveInference();
    _preparingRuntime = true;
    final epoch = ++_epoch, control = WeightHashControl();
    _runtimeHash = control;
    try {
      if (_retiring.isNotEmpty) await _checkRetirement();
      if (_closed || epoch != _epoch || control.cancelled) throw AiCancelled();
      await _closeBoundRuntimes();
      _verifiedAssignedWeights.clear();
      // Never label a previously loaded process with a newly read executable.
      final sessions = _sessions.values.toList();
      _sessions.clear();
      _workingPlans.clear();
      _verifiedRelocatedRoles.clear();
      _executionIdentity=null;_executionWeightStats.clear();_actualWeightIds.clear();
      _weightCheck?.cancel();
      await Future.wait(sessions.map(_closeSession));
      final modes = acceleration == 'cpu' || options.gpuLayers == 0
          ? ['cpu']
          : acceleration == 'gpu'
          ? ['vulkan']
          : ['vulkan', 'cpu'];
      final roles = _runPreparationRoles??[
        'chat',
        if (includeRetrieval) 'embedding',
        if (includeReranker) 'reranker',
      ];
      final bundles = <String, AiRuntimeBundle?>{},
          byPath = <String, AiRuntimeBundle>{};
      final missing = <String>[];
      for (final role in roles) {
        var available = false;
        for (final mode in modes) {
          if (_closed || epoch != _epoch || control.cancelled) {
            throw AiCancelled();
          }
          final executable = enginePath(role, mode);
          if (!await File(executable).exists()) {
            if (paths.executable(modernRole(role), mode).isNotEmpty) {
              throw AiEngineLoadFailure(
                'ملف المحرك المحدد غير متاح: $executable. صحح المسار دون fallback صامت.',
              );
            }
            bundles['$role:$mode'] = null;
            missing.add(executable);
            continue;
          }
          stage('فحص بصمة ملف $role/$mode وDLL المجاورة؛ لا تحميل أوزان…');
          final bundle =
              byPath[executable] ??
              await fingerprintAiRuntime(executable, control: control);
          byPath[executable] = bundle;
          bundles['$role:$mode'] = bundle;
          available = true;
        }
        if (!available) {
          throw AiEngineLoadFailure(
            'لا محرك متاح لدور $role؛ صحح المسارات قبل بدء البحث',
          );
        }
      }
      if (_closed || epoch != _epoch || control.cancelled) throw AiCancelled();
      for (final b in byPath.values) {
        await b.assertUnchanged();
      }
      if (_closed || epoch != _epoch || control.cancelled) throw AiCancelled();
      _runtimeEpoch = epoch;
      _runtimeBundles.addAll(byPath.values);
      _runtimeMissing.addAll(missing);
      return researchRuntimeId(bundles, {
        'policy': 'llama.cpp-bundled-role-config-v1',
        'acceleration': acceleration,
        'generation': options.toJson(),
        'effectiveThreads': options.effectiveThreads,
      });
    } on WeightCancelled {
      throw AiCancelled();
    } finally {
      _runtimeHash = null;
      _preparingRuntime = false;
      _releaseInferenceIfIdle();
    }
  }

  @override
  Future<String> prepareChatRuntime({
    bool includeRetrieval = true,
    bool includeReranker = false,
  }) async => chatRuntimeId(
    await prepareResearchRuntime(
      includeRetrieval: includeRetrieval,
      includeReranker: includeReranker,
    ),
  );

  @override
  Future<void> validateChatRuntime() => validateResearchRuntime();

  @override
  void releaseChatRuntime() => releaseResearchRuntime();

  @override
  Future<void> validateResearchRuntime() async {
    if (_preparingRuntime) throw StateError('انتظر انتهاء فحص بيئة البحث');
    if (_runtimeEpoch != null && (_closed || _runtimeEpoch != _epoch)) {
      throw AiCancelled();
    }
    await validateExecutionIdentity();
    for(final child in _boundRuntimes.values){await child.validateExecutionIdentity();}
    for (final bundle in _runtimeBundles) {
      await bundle.assertUnchanged();
    }
    for (final path in _runtimeMissing) {
      if (await File(path).exists()) {
        throw StateError(
          'تغيرت المحركات المتاحة أثناء البحث؛ أعد التحقق قبل الاستكمال',
        );
      }
    }
  }

  @override
  void releaseResearchRuntime() {
    _runtimeEpoch = null;
    _executionIdentity=null;_verifiedAssignedWeights.clear(); // No cross-run authority; retain resident-file guards until re-preparation.
    _runtimeBundles.clear();
    _runtimeMissing.clear();
    _releaseInferenceIfIdle();
  }

  Future<void> _verifyRoleFile(
    File file, {
    required int bytes,
    required String hash,
  }) async {
    final token = WeightHashControl();
    _weightCheck = token;
    try {
      await verifyAiModel(file, bytes: bytes, hash: hash, control: token);
    } finally {
      if (identical(_weightCheck, token)) _weightCheck = null;
    }
  }

  final String acceleration;
  final String? jaisModelFile;
  /// Verified binding for [AiOptions.usesGeneric]; null means no generic model
  /// was activated, so a generic chat request is refused instead of loaded.
  final AiGenericChatBinding? genericChatBinding;
  final AiOptions options;
  final AiProcessLauncher launchProcess;
  final void Function()? onMemoryPressure;
  final failedLoads = <String>[];
  final _workingPlans = <String, AiLoadAttempt>{};
  final _executionEvents=StreamController<Map<String,Object?>>.broadcast(sync:true);
  @override Stream<Map<String,Object?>> get executionTelemetry=>_executionEvents.stream;
  void _observed(String type,Map<String,Object?> data) {
    if(!_executionEvents.isClosed)_executionEvents.add({'type':type,...data});
  }
  String? _executionIdentity;
  final _executionWeightStats=<String,FileStat>{};
  final _actualWeightIds=<String,String>{};
  Map<String,Object?> _actual(_EngineSession session)=>{
    ...session.execution,'engineVersion':session.version,
    'contextActual':session.reportedContext,'contextConfigured':session.context,
    'resourceSnapshot':{'frontendRssBytes':ProcessInfo.currentRss,'scope':'Dart application process only; engine child not included','cpuPercent':null,'vramBytes':null},
    'verifiedWeightsIdentity':_actualWeightIds[session.execution['backendRole']]??session.execution['verifiedWeightsIdentity'],
  };
  @override Future<String> prepareExecutionIdentity({required bool retrieval,required bool reranker})async {
    if(_runtimeEpoch==null)throw StateError('يلزم حجز بيئة المحرك قبل توثيق هوية التنفيذ');
    _executionIdentity=null;_executionWeightStats.clear();_actualWeightIds.clear();_verifiedAssignedWeights.clear();
    for(final role in _runPreparationRoles??['chat',if(retrieval)'embedding',if(reranker)'reranker']) {
      final model=role=='chat'?chatPath:role=='embedding'?embeddingPath:rerankerPath;
      await _verifyExecutionRole(role,model,force:true);
    }
    for(final binding in _runModelBindings.values){await _verifyAssignedBinding(binding);}
    await validateExecutionIdentity();
    _executionIdentity='basair-execution-weights-v1:${researchRuntimeId(
      {for(final b in _runtimeBundles)b.executable:b},
      {'weights':_actualWeightIds,'assignedWeights':_verifiedAssignedWeights,'paths':_executionWeightStats.keys.toList()..sort(),'options':options.toJson()})}';
    return _executionIdentity!;
  }
  @override Future<void> validateExecutionIdentity()async {
    for(final e in _executionWeightStats.entries) {
      final now=await File(e.key).stat(),old=e.value;
      if(now.type!=FileSystemEntityType.file||now.size!=old.size||now.modified!=old.modified||now.changed!=old.changed) {
        throw StateError('تغيرت أوزان أثناء المهمة؛ أوقف التنفيذ وأعد التحقق الكامل قبل الاستئناف');
      }
    }
  }
  String lastTiming = '';
  final stages = <String>[];
  String diagnosticReport() => [
    'Basair AI 12 — محلي فقط؛ دون Ollama أو Python',
    'نموذج التحليل: ${options.chatModel}؛ إعادة الترتيب: ${options.reranking}',
    jsonEncode(options.toJson()),
    'المسرّع المطلوب: $acceleration',
    lastTiming,
    ...stages,
    ...failedLoads,
    for (final e in _sessions.entries)
      'السياق المهيأ ${e.key}: ${e.value.context}؛ السياق الذي أبلغه المحرك: ${e.value.reportedContext??'غير متاح'}',
    for (final entry in _sessions.entries) ...[
      '${entry.key}: ${entry.value.exit == null ? 'عملية تعمل' : 'توقفت'}؛ ${entry.value.hardware.isEmpty ? 'لم يؤكد السجل عدد طبقات GPU' : entry.value.hardware}',
      ...entry.value.safeLog,
    ],
  ].join('\n');
  void stage(String text) {
    stages.add(text);
    if (stages.length > 12) stages.removeAt(0);
    onStatus?.call(text);
  }

  final void Function(String)? onStatus;
  final _sessions = <String, _EngineSession>{};
  int _epoch = 0;
  bool _closed = false;
  String get modelsDirectory => paths.models.isEmpty
      ? p.join(directory.path, 'models')
      : resolveAiPath(paths.models, applicationRoot);
  String get embeddingPath => _runRoleBindings['embedding']?.firstPath??(paths.embedding.isEmpty
      ? p.join(modelsDirectory, 'embedding.gguf')
      : resolveAiPath(paths.embedding, applicationRoot));
  String get chatPath {
    final assigned=_runRoleBindings['chat'];if(assigned!=null)return assigned.firstPath;
    final generic = genericChatBinding;
    if (options.usesGeneric && generic != null) return generic.firstPath;
    if (options.usesGeneric) return p.join(modelsDirectory, 'generic-chat.gguf');
    return options.usesJais
        ? (jaisModelFile == null || jaisModelFile!.isEmpty
              ? p.join(modelsDirectory, 'Jais-3-7B-Q4_K_M.gguf')
              : resolveAiPath(jaisModelFile!, applicationRoot))
        : (paths.legacyChat.isEmpty
              ? p.join(modelsDirectory, 'chat-00001-of-00002.gguf')
              : resolveAiPath(paths.legacyChat, applicationRoot));
  }

  String get legacySecondPath =>
      p.join(p.dirname(chatPath), 'chat-00002-of-00002.gguf');
  String get rerankerPath => _runRoleBindings['reranker']?.firstPath??(paths.reranker.isEmpty
      ? p.join(modelsDirectory, 'reranker.gguf')
      : resolveAiPath(paths.reranker, applicationRoot));
  bool modernRole(String role) =>
      _runRoleBindings.containsKey(role)||
      role == 'reranker' ||
      (role == 'chat' && (options.usesJais || options.usesGeneric));
  String enginePath(String role, String mode) {
    final selected = paths.executable(modernRole(role), mode);
    return selected.isNotEmpty
        ? resolveAiPath(selected, applicationRoot)
        : p.join(
            directory.path,
            modernRole(role) ? 'engine-modern' : 'engine',
            mode,
            Platform.isWindows ? 'llama-server.exe' : 'llama-server',
          );
  }

  Future<void> checkFiles() async {
    for (final name in [
      embeddingPath,
      if (options.usesGeneric) ...(genericChatBinding?.paths ?? [chatPath]) else chatPath,
      if (!options.usesJais && !options.usesGeneric) legacySecondPath,
      if (options.reranking) rerankerPath,
    ]) {
      final file = File(name);
      if (!await file.exists()) {
        throw StateError(
          'ملحق محلي مفقود: $name\nراجع الحزمة المختارة وملف Jais المحدد من إعدادات التطبيق. لا يجري تنزيل تلقائي.',
        );
      }
      final handle = await file.open();
      try {
        if (ascii.decode(await handle.read(4), allowInvalid: true) != 'GGUF') {
          throw FormatException('ملف نموذج غير صالح: $name');
        }
      } finally {
        await handle.close();
      }
    }
  }

  bool get _usesPinnedJaisReasoning {
    final assigned = _runRoleBindings['chat'] ??
        (options.usesGeneric ? genericChatBinding : null);
    return assigned == null
        ? options.usesJais
        : matchesPinnedJais(assigned.identity);
  }

  List<String> arguments(
    String role,
    int port,
    String model,
    bool gpu, {
    AiLoadAttempt? plan,
  }) => _arguments(
    role,
    port,
    model,
    gpu,
    plan ?? aiLoadAttempts(role, options).first,
  );
  List<String> _arguments(
    String role,
    int port,
    String model,
    bool gpu,
    AiLoadAttempt plan,
  ) => [
    '--model',
    model,
    '--alias',
    role == 'embedding'
        ? 'local-embedding'
        : role == 'reranker'
        ? 'local-reranker'
        : 'local-chat',
    '--host',
    '127.0.0.1',
    '--port',
    '$port',
    '--no-webui',
    '--parallel',
    '1',
    '--threads',
    '${options.effectiveThreads}',
    '--ctx-size',
    '${plan.context}',
    '--batch-size',
    role == 'reranker'
        ? '${plan.context}'
        : role == 'embedding'
        ? '${1024 * options.embeddingBatch}'
        : plan.safe
        ? '128'
        : '256',
    '--ubatch-size',
    role == 'reranker'
        ? '${plan.context}'
        : role == 'embedding'
        ? '${1024 * options.embeddingBatch}'
        : plan.safe
        ? '64'
        : '128',
    '--n-gpu-layers',
    gpu ? '${options.gpuLayers}' : '0',
    '--no-warmup',
    if (!gpu) ...['--device', 'none'],
    if (plan.safe) '--no-repack',
    if (role == 'embedding') ...['--embeddings', '--pooling', 'last'],
    if (role == 'reranker') ...['--reranking', '--pooling', 'rank'],
    if (role == 'chat' && (options.usesJais || options.usesGeneric||_runRoleBindings.containsKey('chat'))) '--jinja',
    // The exact pinned Jais model must retain its reviewed reasoning budget
    // through the role registry; arbitrary GGUF models keep their own template.
    if (role == 'chat' && _usesPinnedJaisReasoning) ...[
      '--reasoning-budget',
      '256',
      '--reasoning-format',
      'deepseek',
    ],
  ];

  Future<Map<String, dynamic>> _request(
    _EngineSession session,
    String route, {
    Map<String, dynamic>? body,
    Duration? timeout,
    bool terminateOnTimeout = true,
  }) async {
    // Neither a model nor a UI setting can choose the network destination.
    final uri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: session.port,
      path: route,
    );
    try {
      return await (() async {
        final request = await session.client.openUrl(
          body == null ? 'GET' : 'POST',
          uri,
        );
        request.followRedirects = false;
        request.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer ${session.token}',
        );
        if (body != null) {
          request.headers.contentType = ContentType.json;
          request.write(jsonEncode(body));
        }
        final response = await request.close();
        final buffer = BytesBuilder(copy: false);
        await for (final chunk in response.timeout(
          Duration(seconds: options.idleSeconds),
        )) {
          if (buffer.length + chunk.length > 8 * 1024 * 1024) {
            throw const FormatException('استجابة المحرك تجاوزت الحد الآمن');
          }
          buffer.add(chunk);
        }
        final text = utf8.decode(buffer.takeBytes());
        if (response.statusCode != 200) {
          throw StateError(
            'المحرك المحلي HTTP ${response.statusCode}: ${text.substring(0, min(500, text.length))}',
          );
        }
        return jsonDecode(text) as Map<String, dynamic>;
      })().timeout(timeout ?? Duration(seconds: options.prefillSeconds));
    } on TimeoutException {
      if (terminateOnTimeout) {
        await _closeSession(session);
        _sessions.removeWhere((_, v) => identical(v, session));
      }
      rethrow;
    }
  }

  Future<void> _verifyExecutionRole(String role,String model,{bool force=false})async {
    final epoch=_epoch;
    if(!force&&_executionIdentity!=null&&_actualWeightIds.containsKey(role)) {
      await validateExecutionIdentity();return;
    }
    final timer=Stopwatch()..start();final parts=<WeightPart>[];
    Future<void> verifyPinned(File file,{required int bytes,required String hash})async {
      await _verifyRoleFile(file,bytes:bytes,hash:hash);
      parts.add(WeightPart(bytes,hash));_executionWeightStats[file.path]=await file.stat();
    }
    final assigned=_runRoleBindings[role];
    if(assigned!=null) {
      if(!assigned.matchesFirstPath(model))throw StateError('مسار الدور لا يطابق ربطه');
      await _verifyAssignedBinding(assigned);_actualWeightIds[role]=assigned.identity.id;return;
    }
    final explicitModel = role == 'embedding'
        ? paths.embedding
        : role == 'reranker'
        ? paths.reranker
        : options.usesJais
        ? (jaisModelFile ?? '')
        : paths.legacyChat;
    if (role == 'chat' && options.usesGeneric) {
      // A generic GGUF has no pinned hash, so the ONLY authority is the
      // user's verified binding. Refuse a missing binding or a different file
      // set, then re-hash every shard before llama.cpp is started.
      final binding = genericChatBinding;
      if (binding == null) {
        throw const AiEngineLoadFailure(
          'لم يُربط أي نموذج محادثة عام موثّق. افتح سجل النماذج وفعّل نموذجًا بأوزان مفحوصة؛ لا تخمين من اسم الملف.',
        );
      }
      if (!binding.matchesFirstPath(model)) {
        throw const AiEngineLoadFailure(
          'مسار النموذج النشط لا يطابق ربط الأوزان العام المحفوظ؛ أعد التفعيل من سجل النماذج.',
        );
      }
      if (force || !_verifiedRelocatedRoles.contains(role)) {
        stage(
          'فحص SHA256 لأوزان النموذج العام (${binding.paths.length} ملف، ${binding.totalBytes ~/ 1048576} MiB)؛ لا تُنسخ الأوزان…',
        );
        final token = WeightHashControl();
        _weightCheck = token;
        try {
          await verifyGenericChatBinding(binding, control: token);
          _actualWeightIds[role]=binding.identity.id;
          for(final path in binding.paths){_executionWeightStats[path]=await File(path).stat();}
        } on WeightCancelled {
          throw AiCancelled();
        } finally {
          if (identical(_weightCheck, token)) _weightCheck = null;
        }
        if (_closed || epoch != _epoch) throw AiCancelled();
        _verifiedRelocatedRoles.add(role);
      }
    } else if ((force || paths.models.isNotEmpty || explicitModel.isNotEmpty) &&
        (force || !_verifiedRelocatedRoles.contains(role))) {
      stage('فحص SHA256 لهوية $role المعاد ربطه؛ لا تُنسخ الأوزان…');
      if (role == 'embedding') {
        await verifyPinned(
          File(model),
          bytes: 639150592,
          hash:
              '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439',
        );
      } else if (role == 'reranker') {
        await verifyPinned(
          File(model),
          bytes: 639153184,
          hash:
              '22c9979ce4fbcdc5acdc310c6641c32797eff1aa980b8f7a2db8a8ea23429a48',
        );
      } else if (options.usesJais) {
        await verifyPinned(
          File(model),
          bytes: jaisModelBytes,
          hash: jaisModelSha256,
        );
      } else {
        await verifyPinned(
          File(model),
          bytes: 1703690816,
          hash:
              '0a149e64caa2dc036e43ad36867c8a31e303b58540c3fc45e65f759cc514bb52',
        );
        await verifyPinned(
          File(legacySecondPath),
          bytes: 793590496,
          hash:
              '280768059eff3bbdb7ae1a42a035d0fe77fcb6c84da97aafa7d7ddf3000e539a',
        );
      }
      if (_closed || epoch != _epoch) throw AiCancelled();
      _verifiedRelocatedRoles.add(role);
    }
    if(parts.isNotEmpty)_actualWeightIds[role]=WeightIdentity(parts,DateTime.now().toUtc()).id;
    _observed('weights_verified',{'backendRole':role,'verifiedWeightsIdentity':_actualWeightIds[role],
      'verificationMs':timer.elapsedMilliseconds,'freshHash':force||parts.isNotEmpty});
  }

  Future<_EngineSession> _session(String role) async {
    if (_closed) throw AiCancelled();
    final epoch = _epoch;
    await validateResearchRuntime();
    if (_closed || epoch != _epoch) throw AiCancelled();
    final existing = _sessions[role];
    if (existing != null && existing.exit == null) {
      _observed('session_reused',_actual(existing));return existing;
    }
    if (existing != null) {
      _sessions.remove(role);
      await _closeSession(existing);
    }
    if (options.singleModel) {
      for (final key in _sessions.keys.where((k) => k != role).toList()) {
        await _closeSession(_sessions.remove(key)!);
        _verifiedRelocatedRoles.remove(key);
      }
    }
    if (_closed || epoch != _epoch) throw AiCancelled();
    final model = role == 'embedding'
        ? embeddingPath
        : role == 'reranker'
        ? rerankerPath
        : chatPath;
    if (!await File(model).exists()) {
      throw const AiEngineLoadFailure(
        'ملف النموذج المختار غير موجود. افتح «المحركات والنماذج ومسارات التخزين» لتصحيح المسار. لا يجري التحول إلى نموذج آخر أو تنزيله سرًا.',
      );
    }
    await _verifyExecutionRole(role,model);
    final modes = acceleration == 'cpu' || options.gpuLayers == 0
        ? ['cpu']
        : acceleration == 'gpu'
        ? ['vulkan']
        : ['vulkan', 'cpu'];
    var memoryFailed = false;
    for (final mode in modes) {
      final executable = enginePath(role, mode);
      if (!await File(executable).exists()) {
        if (paths.executable(modernRole(role), mode).isNotEmpty) {
          throw AiEngineLoadFailure(
            'ملف المحرك المحدد غير متاح: $executable. افتح «المحركات والنماذج ومسارات التخزين» لإعادة الربط.',
          );
        }
        _saveFailure('$mode: ملف المحرك مفقود');
        continue;
      }
      final remembered = _workingPlans['$role:$mode'];
      final candidates = aiLoadAttempts(role, options);
      final plans = remembered == null
          ? candidates
          : [
              remembered,
              ...candidates.where(
                (p) => p.safe && p.context < remembered.context,
              ),
            ];
      var reliefRetried = false;
      for (var attempt = 0; attempt < plans.length; attempt++) {
        if (epoch != _epoch || _closed) throw AiCancelled();
        final plan = plans[attempt];
        final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = socket.port;
        await socket.close();
        final token = base64Url.encode(
          List.generate(32, (_) => Random.secure().nextInt(256)),
        );
        _EngineSession? session;
        try {
          stage(
            'تحميل $role عبر $mode؛ سياق مهيأ ${plan.context}${plan.safe ? '؛ ذاكرة آمنة دون CPU_REPACK' : ''}. طول البحث مستقل عن حجم السياق.',
          );
          final loadWatch=Stopwatch()..start();
          final process = await launchProcess(
            executable,
            arguments(role, port, model, mode == 'vulkan', plan: plan),
            p.dirname(executable),
            {'LLAMA_API_KEY': token, 'LLAMA_LOG_COLORS': '0'},
          );
          session = _EngineSession(process, port, token, plan.context);
          session.execution={'backendRole':role,'modelPath':model,'enginePath':executable,'verifiedWeightsIdentity':_actualWeightIds[role],
            'engineFilesIdentity':_runtimeBundles.where((b)=>b.executable==executable).firstOrNull?.id,
            'contextRequested':options.context,'contextConfigured':plan.context,
            'settingsActual':{'threads':options.effectiveThreads,'context':plan.context,
              'safeLoad':plan.safe,'accelerationAttempt':mode,'gpuAllocation':null}};
          _observed('load_started',_actual(session));
          _sessions[role] = session;
          process.stdout
              .transform(utf8.decoder)
              .listen(session.capture, onError: (_) {});
          process.stderr
              .transform(utf8.decoder)
              .listen(session.capture, onError: (_) {});
          unawaited(
            process.exitCode.then((code) {
              session!.exit = code;
              _retiring.remove(session);
              _releaseInferenceIfIdle();
            }),
          );
          final startup = Stopwatch()..start();
          while (startup.elapsed < Duration(seconds: options.prefillSeconds)) {
            if (epoch != _epoch || _closed) throw AiCancelled();
            if (session.exit != null) {
              throw AiEngineLoadFailure(
                'توقفت عملية المحرك قبل الجاهزية (رمز ${session.exit})',
              );
            }
            try {
              // HTTP 503 means the model is still loading, not a terminal error.
              await _request(
                session,
                '/health',
                timeout: const Duration(seconds: 2),
                terminateOnTimeout: false,
              );
              if (epoch != _epoch || _closed) throw AiCancelled();
              _workingPlans['$role:$mode'] = plan;
              stage(
                'جاهز: $role عبر $mode؛ سياق ${plan.context}؛ ${session.hardware.isEmpty ? 'تخصيص GPU غير مؤكد — راجع التشخيص' : session.hardware}',
              );
              _observed('loaded',{..._actual(session),'loadMs':loadWatch.elapsedMilliseconds,'gpuEvidence':session.hardware.isEmpty?null:session.hardware});
              return session;
            } on AiCancelled {
              rethrow;
            } catch (_) {}
            await Future<void>.delayed(const Duration(milliseconds: 350));
          }
          throw TimeoutException(
            'تجاوز تحميل النموذج مهلة البدء (${options.prefillSeconds} ثانية).',
          );
        } catch (e) {
          if (session != null) await _closeSession(session);
          _sessions.removeWhere((_, s) => identical(s, session));
          if (e is AiCancelled || epoch != _epoch || _closed) {
            throw AiCancelled();
          }
          _observed('load_failed',{'backendRole':role,'modelPath':model,'enginePath':executable,
            'exitCode':session?.exit,'code':e is TimeoutException?'load_timeout':'load_failed','detail':e.toString(),
            'diagnosticLines':session?.safeLog.toList(),'rootCauseConfirmed':false});
          final memory = aiMemoryFailure(session?.log ?? '');
          memoryFailed |= memory;
          final lines = (session?.log ?? '')
              .split('\n')
              .where(
                (line) => RegExp(
                  r'ggml_vulkan:|Vulkan|offloaded|CPU_REPACK|buffer size|n_ctx|failed to alloc|failed to load|DLL|error:|no devices|unsupported|kv cache|out of.*memory',
                  caseSensitive: false,
                ).hasMatch(line),
              )
              .map(
                (s) => s
                    .replaceAll(token, '[secret]')
                    .replaceAll(model, '[model]'),
              )
              .take(16)
              .join('\n');
          _saveFailure(
            '$role/$mode؛ سياق ${plan.context}؛ خروج ${session?.exit ?? '-'}؛ ${memory
                ? 'نفاد ذاكرة'
                : e is TimeoutException
                ? 'مهلة تحميل'
                : e.runtimeType}\n$lines',
          );
          if (!memory) break;
          // Free the other model even if the user requested keeping both.
          for (final key in _sessions.keys.toList()) {
            await _closeSession(_sessions.remove(key)!);
            _verifiedRelocatedRoles.remove(key);
          }
          onMemoryPressure?.call();
          // One final retry after shedding the other role/cache, even if the
          // first attempt was already at the safe context. Never loop forever.
          if (attempt + 1 == plans.length && !reliefRetried) {
            reliefRetried = true;
            plans.add(AiLoadAttempt(min(plan.context, 4096), true));
          }
          if (attempt + 1 < plans.length) {
            stage(
              'تعذر تخصيص الذاكرة؛ أُغلقت النماذج الأخرى. إعادة محاولة آمنة بسياق ${plans[attempt + 1].context} دون إعادة فهرسة أو فقد البحث.',
            );
          }
        }
      }
      if (mode == 'vulkan' && acceleration == 'auto') {
        stage('لم يجهز Vulkan؛ الانتقال إلى CPU دون ادعاء استخدام كرت الشاشة.');
      }
    }
    throw AiEngineLoadFailure(
      memoryFailed
          ? 'لم تكفِ RAM/VRAM لتحميل النموذج حتى بعد محاولة الذاكرة الآمنة. أغلق البرامج الثقيلة، فعّل «أمان الذاكرة» و«نموذج واحد»، واختر سريعًا. راجع ذاكرة Windows الافتراضية إذا كانت معطلة. البحث المكتمل محفوظ؛ انسخ تشخيص الأداء لمعرفة المحاولات.'
          : 'لم يجهز المحرك المحلي. راجع ملفات ai وتعريف Vulkan/اختر CPU، أو ارفع مهلة البدء إذا كان القرص بطيئًا. سبب كل محاولة محفوظ في «نسخ تشخيص الأداء».',
    );
  }

  void _saveFailure(String text) {
    failedLoads.add(text);
    if (failedLoads.length > 8) failedLoads.removeAt(0);
  }

  @override
  Future<List<AiRank>> rerank(String query, List<String> documents) =>
      _inference(() => _rerank(query, documents));

  Future<List<AiRank>> _rerank(String query, List<String> documents) async {
    if (documents.isEmpty) return [];
    if (documents.length > 64 ||
        query.runes.length > 3000 ||
        documents.any((d) => d.runes.length > 1800)) {
      throw const FormatException('تجاوزت دفعة إعادة الترتيب الميزانية الآمنة');
    }
    final epoch = _epoch;
    final session = await _session('reranker');
    final timer = Stopwatch()..start();
    final result = await _request(
      session,
      '/v1/rerank',
      body: {
        'model': 'local-reranker',
        'query': query,
        'documents': documents,
        'top_n': documents.length,
      },
    );
    if (epoch != _epoch || _closed) throw AiCancelled();
    final ranks = parseAiRanks(result, documents.length);
    _observed('rerank_complete',{..._actual(session),'documents':documents.length,'requestMs':timer.elapsedMilliseconds});
    stage(
      'أعيد ترتيب ${documents.length} مقطعًا محليًا في ${timer.elapsedMilliseconds} ms؛ الدرجة ليست احتمال صحة',
    );
    return ranks;
  }

  @override
  Future<String> completeAnalysis(
    List<Map<String, String>> messages, {
    int maxTokens = 1024,
    void Function(String)? onText,
  }) =>
      _stream(messages, maxTokens: maxTokens.clamp(256, 2048), onText: onText);

  @override
  Future<List<double>> embed(String text) async =>
      (await embedMany([text])).single;
  @override
  Future<List<List<double>>> embedMany(List<String> texts) =>
      _inference(() => _embedMany(texts));

  Future<List<List<double>>> _embedMany(List<String> texts) async {
    if (texts.isEmpty) return [];
    if (texts.length > options.embeddingBatch) {
      throw ArgumentError('دفعة الفهرسة أكبر من الإعداد الحالي');
    }
    final epoch = _epoch;
    final session = await _session('embedding');
    final timer = Stopwatch()..start();
    final result = await _request(
      session,
      '/v1/embeddings',
      body: {
        'input': texts,
        'model': 'local-embedding',
        'encoding_format': 'float',
      },
    );
    if (epoch != _epoch || _closed) throw AiCancelled();
    final rows = (result['data'] as List).cast<Map<String, dynamic>>().toList()
      ..sort((a, b) => (a['index'] as int).compareTo(b['index'] as int));
    if (rows.length != texts.length) {
      throw const FormatException('عدد متجهات الدفعة غير صحيح');
    }
    final vectors = <List<double>>[];
    for (var i = 0; i < rows.length; i++) {
      if (rows[i]['index'] != i) {
        throw const FormatException('ترتيب متجهات الدفعة غير صحيح');
      }
      final v = (rows[i]['embedding'] as List)
          .map((n) => (n as num).toDouble())
          .toList();
      if (v.length != 1024 || v.any((n) => !n.isFinite)) {
        throw const FormatException('أبعاد نموذج البحث لا تطابق متجهات V9');
      }
      vectors.add(v);
    }
    lastTiming =
        'آخر دفعة: ${texts.length} جزء في ${timer.elapsedMilliseconds} ms';
    _observed('embedding_complete',{..._actual(session),'inputs':texts.length,'requestMs':timer.elapsedMilliseconds,'dimensions':vectors.firstOrNull?.length});
    return vectors;
  }

  @override
  Future<String> complete(
    List<Map<String, String>> messages, {
    int maxTokens = 700,
  }) => completeStreaming(messages, maxTokens: maxTokens);
  @override
  Future<String> completeStreaming(
    List<Map<String, String>> messages, {
    int maxTokens = 160,
    void Function(String)? onText,
  }) => _stream(
    messages,
    maxTokens: min(maxTokens, options.outputTokens),
    onText: onText,
  );
  @override
  Future<String> completeResearch(
    List<Map<String, String>> messages, {
    int maxTokens = 768,
    void Function(String)? onText,
  }) => _stream(messages, maxTokens: maxTokens.clamp(64, 1024), onText: onText);
  /// Exact prompt size as the engine will see it: chat template, then tokenizer.
  Future<int> _promptTokenCount(
    _EngineSession session,
    List<Map<String, String>> messages,
  ) async {
    final template = await _request(
      session,
      '/apply-template',
      body: {'messages': messages, 'add_generation_prompt': true},
    );
    final prompt = template['prompt'];
    if (prompt is! String) {
      throw const AiEngineLoadFailure(
        'لم يعد المحرك قالب محادثة صالحًا. انسخ التشخيص وتحقق من ملحقات V9.',
      );
    }
    return _tokenCount(session, prompt, addSpecial: true, parseSpecial: true);
  }

  Future<int> _tokenCount(
    _EngineSession session,
    String content, {
    required bool addSpecial,
    required bool parseSpecial,
  }) async {
    final tokenized = await _request(
      session,
      '/tokenize',
      body: {
        'content': content,
        'add_special': addSpecial,
        'parse_special': parseSpecial,
      },
    );
    final tokens = tokenized['tokens'];
    if (tokens is! List) {
      throw const AiEngineLoadFailure(
        'تعذر قياس رموز السياق من المحرك المحلي.',
      );
    }
    return tokens.length;
  }

  @override
  Future<int> contextTokens() =>
      _inference(() async => (await _session('chat')).context);

  @override
  Future<int> countPromptTokens(List<Map<String, String>> messages) =>
      _inference(() async => _promptTokenCount(await _session('chat'), messages));

  @override
  Future<int> countText(String text) => _inference(
    () async => _tokenCount(
      await _session('chat'),
      text,
      addSpecial: false,
      parseSpecial: false,
    ),
  );

  Future<int> _outputBudget(
    _EngineSession session,
    List<Map<String, String>> messages,
    int requested,
  ) async {
    final promptTokens = await _promptTokenCount(session, messages);
    final available = session.context - promptTokens - 32;
    if (available < 64) {
      throw AiContextBudgetFailure(
        'الطلب أكبر من السياق الفعلي (${session.context} رمزًا، والمطالبة $promptTokens). لم يُحذف نصك. اختصر الطلب/المرفقات أو استخدم سياقًا أكبر فقط إن كانت الذاكرة تكفي. البحث الطويل يُكتب على دفعات.',
      );
    }
    final budget = min(requested, available);
    if (budget < requested) {
      stage(
        'حُجز سياق آمن: $promptTokens رمز إدخال و$budget رمز لهذه الدفعة بدل $requested؛ لم تُحذف الأدلة أو الفصول.',
      );
    }
    return budget;
  }

  Future<String> _stream(
    List<Map<String, String>> messages, {
    required int maxTokens,
    void Function(String)? onText,
  }) => _inference(
    () => _streamAdmitted(messages, maxTokens: maxTokens, onText: onText),
  );

  Future<String> _streamAdmitted(
    List<Map<String, String>> messages, {
    required int maxTokens,
    void Function(String)? onText,
  }) async {
    final epoch = _epoch;
    final session = await _session('chat');
    final timer = Stopwatch()..start();
    int? firstTextMs;String? finishReason;Map<String,dynamic> measuredTimings={};
    HttpClientRequest? request;
    Timer? prefillProgress;
    var reasoningCharacters = 0;
    try {
      final budget = await _outputBudget(session, messages, maxTokens);
      _observed('generation_started',{..._actual(session),'maxTokensRequested':maxTokens,
        'maxTokensActual':budget,'settingsActual':{'temperature':options.temperature,'topP':0.8,'cachePrompt':true,
          'threads':options.effectiveThreads,'context':session.context,'jaisReasoningBounded':_usesPinnedJaisReasoning}});
      stage('تجهيز السؤال على المحرك؛ سياق ${session.context}، خيوط ${options.effectiveThreads}؛ لا نص معتمد بعد.');
      prefillProgress = Timer.periodic(const Duration(seconds: 30), (_) {
        if (firstTextMs != null || epoch != _epoch || _closed) return;
        final elapsed = timer.elapsed.inSeconds;
        stage('بانتظار أول نص ($elapsed ثانية)؛ سياق ${session.context}، خيوط ${options.effectiveThreads}'
            '${reasoningCharacters > 0 ? '؛ المحرك يعالج الاستدلال الداخلي' : ''}. يمكن الإلغاء؛ لا تُعتمد إجابة جزئية.');
      });
      if (epoch != _epoch || _closed) throw AiCancelled();
      request = await session.client.postUrl(
        Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: session.port,
          path: '/v1/chat/completions',
        ),
      );
      request.followRedirects = false;
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${session.token}',
      );
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({
          'model': 'local-chat',
          'messages': messages,
          'temperature': options.temperature,
          'top_p': 0.8,
          'max_tokens': budget,
          'stream': true,
          'cache_prompt': true,
        }),
      );
      final response = await request.close().timeout(
        Duration(seconds: options.prefillSeconds),
        onTimeout: () => throw TimeoutException(
          'لم يبدأ المحرك الرد خلال ${options.prefillSeconds} ثانية. جرّب سريع وCPU أو قلّل طبقات GPU، ثم انسخ تشخيص الأداء؛ لم تُرسل البيانات إلى الإنترنت.',
          Duration(seconds: options.prefillSeconds),
        ),
      );
      if (response.statusCode != 200) {
        request.abort();
        throw StateError(
          'المحرك المحلي HTTP ${response.statusCode} — قلّل السياق أو راجع التشخيص',
        );
      }
      var first = true;
      final content = await readAiSse(
        response,
        firstTokenTimeout: Duration(seconds: options.prefillSeconds),
        idleTimeout: Duration(seconds: options.idleSeconds),
        abort: () => request?.abort(),
        onFinish:(reason){finishReason=reason;},
        onReasoningProgress: (characters) {
          reasoningCharacters += characters;
        },
        onTimings: (timings) {
          measuredTimings=timings;
          final speed = timings['predicted_per_second'];
          if (speed is num) {
            lastTiming =
                '$lastTiming؛ توليد ${speed.toStringAsFixed(2)} رمز/ثانية';
          }
        },
        onText: (text) {
          if (epoch != _epoch || _closed) throw AiCancelled();
          if (first) {
            first = false;firstTextMs=timer.elapsedMilliseconds;
            prefillProgress?.cancel();
            _observed('first_text',{..._actual(session),'firstTextMs':firstTextMs});
            lastTiming =
                'أول نص بعد ${(timer.elapsedMilliseconds / 1000).toStringAsFixed(1)} ثانية';
            stage(lastTiming);
          }
          onText?.call(text);
        },
      );
      if (epoch != _epoch || _closed) throw AiCancelled();
      if (content.trim().isEmpty) {
        throw const FormatException('أعاد المحرك إجابة فارغة');
      }
      _observed('generation_complete',{..._actual(session),'firstTextMs':firstTextMs,
        'requestMs':timer.elapsedMilliseconds,'finishReason':finishReason,
        'promptMs':measuredTimings['prompt_ms'],'generationMs':measuredTimings['predicted_ms'],
        'promptTokens':measuredTimings['prompt_n'],'generatedTokens':measuredTimings['predicted_n'],
        'promptTokensPerSecond':measuredTimings['prompt_per_second'],
        'generationTokensPerSecond':measuredTimings['predicted_per_second']});
      return content.trim();
    } catch (e) {
      _observed('generation_failed',{..._actual(session),'requestMs':timer.elapsedMilliseconds,'firstTextMs':firstTextMs,
        'reasoningCharacters':reasoningCharacters,'threadsActual':options.effectiveThreads,'contextActual':session.context,
        'code':e is ExecutionBudgetFailure?'context_budget_exhausted':e is TimeoutException?'generation_timeout':'generation_failed','detail':e.toString()});
      request?.abort();
      // A cancelled/failed stream must not keep generating in the background.
      await _closeSession(session);
      _sessions.removeWhere((_, s) => identical(s, session));
      if (epoch != _epoch || _closed) throw AiCancelled();
      if (e is TimeoutException && firstTextMs == null) {
        throw localFirstTextTimeout(
          elapsedSeconds: timer.elapsed.inSeconds,
          context: session.context,
          threads: options.effectiveThreads,
          reasoningCharacters: reasoningCharacters,
          duration: e.duration,
        );
      }
      rethrow;
    } finally {
      prefillProgress?.cancel();
    }
  }

  @override
  void cancel() {
    _runtimeHash?.cancel();
    _weightCheck?.cancel();
    for(final child in _boundRuntimes.values){child.cancel();}
    _verifiedRelocatedRoles.clear();
    _epoch++;
    final sessions = {..._sessions.values, ..._retiring};
    _sessions.clear();
    for (final session in sessions) {
      _retireInBackground(session);
    }
    _releaseInferenceIfIdle();
  }

  /// Temporarily hand the shared lease to verified review weights. Runtime
  /// fingerprints stay pinned and the original engine can generate corrections.
  Future<T> withReviewModel<T>(
    AiGenericChatBinding binding,
    Future<T> Function(LocalAiEngine) action,
  ) async {
    if (_closed || _inferenceActive || _preparingRuntime) {
      throw StateError('المحرك غير متاح لتبديل نموذج المراجعة');
    }
    final epoch = _epoch;
    _inferenceActive = true;
    LocalAiEngine? reviewer;
    StreamSubscription<Map<String,Object?>>? reviewTelemetry;
    try {
      final sessions = {..._sessions.values, ..._retiring};
      _sessions.clear();
      await Future.wait(sessions.map(_closeSession));
      if (_closed || epoch != _epoch) throw AiCancelled();
      _inferenceLease?.release();
      _inferenceLease = null;
      reviewer = LocalAiEngine(
        directory: directory,
        applicationRoot: applicationRoot,
        paths: paths,
        acceleration: acceleration,
        genericChatBinding: binding,
        options: AiOptions.fromJson({
          ...options.toJson(),
          'chatModel': 'generic',
        }),
        onStatus: onStatus,
        onMemoryPressure: onMemoryPressure,
        launchProcess: launchProcess,
        inferenceCoordinator: inferenceCoordinator,
      );
      reviewTelemetry=reviewer.executionTelemetry.listen((e)=>_observed(e['type'] as String,{...e,'reviewSpecialist':true}));
      final result = await action(reviewer);
      if (_closed || epoch != _epoch) throw AiCancelled();
      return result;
    } finally {
      try {
        await reviewer?.stop();
        await reviewTelemetry?.cancel();
      } finally {
        _inferenceActive = false;
        if (!_closed && _runtimeEpoch != null) _reserveInference();
        _releaseInferenceIfIdle();
      }
    }
  }
  @override
  Future<void> stop() async {
    _closed=true;_epoch++;
    await _closeBoundRuntimes();
    _runtimeHash?.cancel();
    releaseResearchRuntime();
    _weightCheck?.cancel();
    _verifiedRelocatedRoles.clear();
    _closed = true;
    _epoch++;
    final sessions = {..._sessions.values, ..._retiring};
    _sessions.clear();
    try {
      await Future.wait(sessions.map(_closeSession));
    } finally {
      _releaseInferenceIfIdle();
    }
  }
}
