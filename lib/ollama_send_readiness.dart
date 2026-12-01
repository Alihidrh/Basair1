import 'ai_environment.dart';

/// One thing the SAVED state does not yet provide before any Ollama text send.
enum OllamaSendGap {
  /// No Ollama store folder in the saved environment (weights cannot be bound).
  storageUnset,

  /// No saved discovery at all.
  noInventory,

  /// The saved discovery belongs to another endpoint than the saved setting.
  inventoryOtherEndpoint,

  /// The model is not registered exactly once in the saved discovery.
  modelNotRegistered,

  /// Unresolved dispatches in the recovery journal block any new send.
  recoveryPending,

  /// The recovery journal could not be read; this is never treated as clear.
  recoveryUnreadable,

  /// The recovery journal was not consulted (no journal wired to this page).
  recoveryUnknown,
}

/// Result of [assessOllamaSendReadiness]: gaps only, never a permission.
///
/// An empty [gaps] list means "no known gap in the saved state". It is NOT a
/// readiness claim: the sender is frozen and not wired to the app, the weights
/// are not hashed here, the server is not contacted and nothing is attested.
final class OllamaSendReadiness {
  OllamaSendReadiness._(this.gaps);

  final List<OllamaSendGap> gaps;

  bool get hasKnownGaps => gaps.isNotEmpty;

  /// Arabic, text-free lines (no prompts, paths or digests) for display.
  List<String> get messages => [for (final gap in gaps) _message(gap)];

  static String _message(OllamaSendGap gap) => switch (gap) {
    OllamaSendGap.storageUnset =>
      'مخزن Ollama المحلي غير محدد في الإعدادات؛ لا يمكن ربط الأوزان',
    OllamaSendGap.noInventory => 'لا اكتشاف محفوظ',
    OllamaSendGap.inventoryOtherEndpoint =>
      'الاكتشاف المحفوظ لعنوان غير العنوان المحفوظ حاليًا',
    OllamaSendGap.modelNotRegistered =>
      'النموذج غير مسجل بدقة مرة واحدة في الاكتشاف المحفوظ',
    OllamaSendGap.recoveryPending =>
      'توجد إرسالات معلقة في سجل التعافي تنتظر قرارًا صريحًا',
    OllamaSendGap.recoveryUnreadable =>
      'تعذرت قراءة سجل التعافي؛ لا يُعدّ ذلك «لا معلّق»',
    OllamaSendGap.recoveryUnknown => 'سجل التعافي لم يُفحص في هذه الصفحة',
  };
}

bool _sameEndpoint(String a, String b) {
  try {
    final x = Uri.parse(a), y = Uri.parse(b);
    int port(Uri u) => u.hasPort ? u.port : (u.scheme == 'https' ? 443 : 80);
    return x.scheme == y.scheme &&
        x.host.toLowerCase() == y.host.toLowerCase() &&
        port(x) == port(y);
  } on FormatException {
    return false;
  }
}

/// Pure summary of what the saved state still lacks before an Ollama send.
///
/// No I/O, no sockets, no permit, no journal write and no weights hashing. It
/// only reads values the caller already holds:
/// * [environment] / [inventory]: the saved environment and discovery.
/// * [pendingRecovery]: unresolved journal records, or null when the journal
///   was not consulted (then [recoveryError] must be null too).
/// * [recoveryError]: set when the journal could not be read.
///
/// It does not decide, enable or authorise anything; the sender gates remain
/// the only authority and are unchanged.
OllamaSendReadiness assessOllamaSendReadiness({
  required AiEnvironment environment,
  required OllamaInventory? inventory,
  required String model,
  required int? pendingRecovery,
  String? recoveryError,
}) {
  final gaps = <OllamaSendGap>[];
  if (environment.ollamaStorage.trim().isEmpty) {
    gaps.add(OllamaSendGap.storageUnset);
  }
  if (inventory == null) {
    gaps.add(OllamaSendGap.noInventory);
  } else {
    if (!_sameEndpoint(inventory.endpoint, environment.endpoint)) {
      gaps.add(OllamaSendGap.inventoryOtherEndpoint);
    }
    if (inventory.models.where((m) => m.name == model).length != 1) {
      gaps.add(OllamaSendGap.modelNotRegistered);
    }
  }
  if (recoveryError != null) {
    gaps.add(OllamaSendGap.recoveryUnreadable);
  } else if (pendingRecovery == null) {
    gaps.add(OllamaSendGap.recoveryUnknown);
  } else if (pendingRecovery > 0) {
    gaps.add(OllamaSendGap.recoveryPending);
  }
  return OllamaSendReadiness._(List.unmodifiable(gaps));
}
