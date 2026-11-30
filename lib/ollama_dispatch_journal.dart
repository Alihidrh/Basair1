import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';

/// What is known about one journaled dispatch attempt.
///
/// [aborted] means the sender proved that no request bytes were written (e.g.
/// connection setup, environment re-read or permit rejection). [confirmed]
/// means the response reader completed the protocol successfully. [uncertain]
/// means bytes may have reached the server without a final verdict.
enum OllamaDispatchOutcome { confirmed, aborted, uncertain }

/// Latest recorded state of a journal entry.
enum OllamaDispatchJournalState { dispatching, confirmed, aborted, uncertain }

/// One text-free dispatch record.
///
/// It deliberately carries only identity, routing, sizes and a body digest:
/// never the prompt, system text, options values or any response text.
final class OllamaDispatchJournalEntry {
  OllamaDispatchJournalEntry._({
    required this.id,
    required this.sessionId,
    required this.chatRuntimeIdentity,
    required this.serverIdentityId,
    required this.endpoint,
    required this.model,
    required this.bodySha256,
    required this.bodyBytes,
    required this.targetUri,
    required this.createdAtUtc,
    required this.state,
  });

  final String id;

  /// P6 chat session this frozen body was reviewed under.
  final int sessionId;
  final String chatRuntimeIdentity;

  /// Declared Ollama server/model identity reviewed with this body.
  final String serverIdentityId;
  final String endpoint;
  final String model;

  /// SHA-256 of the exact frozen wire body, not the body itself.
  final String bodySha256;
  final int bodyBytes;
  final String targetUri;
  final DateTime createdAtUtc;

  final OllamaDispatchJournalState state;

  /// A record that was begun and never confirmed or proven aborted.
  bool get needsRecovery =>
      state == OllamaDispatchJournalState.dispatching ||
      state == OllamaDispatchJournalState.uncertain;
}

/// Durable, text-free dispatch journal.
///
/// The frozen text sender must call [begin] and await its durable completion
/// BEFORE any connection or permit use, and record an outcome after the wire
/// attempt. Implementations are single-writer; concurrent senders need one
/// journal file per writer. Writing a text body into the journal is forbidden.
abstract interface class OllamaDispatchJournal {
  Future<OllamaDispatchJournalEntry> begin({
    required int sessionId,
    required String chatRuntimeIdentity,
    required String serverIdentityId,
    required String endpoint,
    required String model,
    required List<int> wireBytes,
    required Uri targetUri,
    DateTime Function()? clock,
  });

  /// Appends an outcome for [entry]; the last outcome read wins.
  Future<void> settle(
    OllamaDispatchJournalEntry entry,
    OllamaDispatchOutcome outcome,
  );
}

/// Append-only JSON-lines journal on disk.
///
/// Each record is one UTF-8 line written with a single flushed append, so a
/// completed `begin` line always exists before any byte can be sent. A torn
/// trailing line is ignored on read: it can only come from an interrupted
/// append, and [begin] never returns before its own line is flushed, so no
/// dispatch can follow a torn begin. A malformed *complete* line is an error,
/// never silently skipped.
class FileOllamaDispatchJournal implements OllamaDispatchJournal {
  FileOllamaDispatchJournal(this.file);

  final File file;

  static final _chatRuntimePattern = RegExp(
    r'^basair-chat-runtime-v1:[0-9a-f]{64}$',
  );
  static final _serverIdentityPattern = RegExp(
    r'^basair-ollama-declared-profile-v1:[0-9a-f]{64}$',
  );
  static final _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
  static final _idPattern = RegExp(r'^[0-9a-f]{32}$');
  static const _maxBodyBytes = 8 * 1024 * 1024;
  static const _maxLineBytes = 4096;

  @override
  Future<OllamaDispatchJournalEntry> begin({
    required int sessionId,
    required String chatRuntimeIdentity,
    required String serverIdentityId,
    required String endpoint,
    required String model,
    required List<int> wireBytes,
    required Uri targetUri,
    DateTime Function()? clock,
  }) async {
    if (sessionId <= 0) {
      throw const FormatException('معرّف جلسة سجل التعافي غير صالح');
    }
    if (!_chatRuntimePattern.hasMatch(chatRuntimeIdentity)) {
      throw const FormatException('هوية بيئة المحادثة في سجل التعافي غير صالحة');
    }
    if (!_serverIdentityPattern.hasMatch(serverIdentityId)) {
      throw const FormatException('هوية إعلان الخادم في سجل التعافي غير صالحة');
    }
    final endpointUri = Uri.tryParse(endpoint);
    if (endpointUri == null || !_plainHttpUri(endpointUri)) {
      throw const FormatException('عنوان سجل التعافي غير صالح');
    }
    if (model.isEmpty || model.length > 256 || !_plainText(model)) {
      throw const FormatException('اسم النموذج في سجل التعافي غير صالح');
    }
    if (wireBytes.isEmpty || wireBytes.length > _maxBodyBytes) {
      throw const FormatException('جسم سجل التعافي غير صالح');
    }
    if (!_plainHttpUri(targetUri)) {
      throw const FormatException('مسار إرسال سجل التعافي غير صالح');
    }
    final entry = OllamaDispatchJournalEntry._(
      id: _randomId(),
      sessionId: sessionId,
      chatRuntimeIdentity: chatRuntimeIdentity,
      serverIdentityId: serverIdentityId,
      endpoint: endpointUri.toString(),
      model: model,
      bodySha256: sha256.convert(wireBytes).toString(),
      bodyBytes: wireBytes.length,
      targetUri: targetUri.toString(),
      createdAtUtc: (clock ?? DateTime.now)().toUtc(),
      state: OllamaDispatchJournalState.dispatching,
    );
    await file.parent.create(recursive: true);
    await _append({
      'v': 1,
      'event': 'begin',
      'id': entry.id,
      'session': entry.sessionId,
      'chat': entry.chatRuntimeIdentity,
      'server': entry.serverIdentityId,
      'endpoint': entry.endpoint,
      'model': entry.model,
      'sha256': entry.bodySha256,
      'bytes': entry.bodyBytes,
      'uri': entry.targetUri,
      'at': entry.createdAtUtc.toIso8601String(),
    });
    return entry;
  }

  @override
  Future<void> settle(
    OllamaDispatchJournalEntry entry,
    OllamaDispatchOutcome outcome,
  ) async {
    if (!_idPattern.hasMatch(entry.id)) {
      throw const FormatException('معرّف سجل التعافي غير صالح');
    }
    await file.parent.create(recursive: true);
    await _append({
      'v': 1,
      'event': 'outcome',
      'id': entry.id,
      'outcome': outcome.name,
      'at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  /// Independent recovery read: entries that were begun without a proven
  /// clean outcome, as observed by a fresh process reading the same file.
  ///
  /// This only reports; it never retries a dispatch and never resolves a
  /// record. Call [settle] after an explicit decision.
  Future<List<OllamaDispatchJournalEntry>> pendingDispatches() async {
    final entries = await _readAll();
    return List.unmodifiable(entries.values.where((e) => e.needsRecovery));
  }

  Future<Map<String, OllamaDispatchJournalEntry>> _readAll() async {
    if (!await file.exists()) return const {};
    final String text;
    try {
      text = utf8.decode(await file.readAsBytes());
    } catch (_) {
      throw const FormatException('سجل التعافي غير صالح');
    }
    final lastNewline = text.lastIndexOf('\n');
    if (lastNewline < 0) return const {};
    final entries = <String, OllamaDispatchJournalEntry>{};
    final states = <String, OllamaDispatchJournalState>{};
    for (final line in text.substring(0, lastNewline).split('\n')) {
      if (line.isEmpty) continue;
      if (line.length > _maxLineBytes) {
        throw const FormatException('سطر سجل التعافي أطول من الحد');
      }
      final Map<String, dynamic> row;
      try {
        final decoded = jsonDecode(line);
        if (decoded is! Map<String, dynamic>) throw const FormatException('');
        row = decoded;
      } catch (_) {
        throw const FormatException('سجل التعافي غير صالح');
      }
      if (row['v'] != 1) throw const FormatException('نسخة سجل التعافي غير معتمدة');
      final id = row['id'];
      if (id is! String || !_idPattern.hasMatch(id)) {
        throw const FormatException('معرّف سجل التعافي غير صالح');
      }
      switch (row['event']) {
        case 'begin':
          if (entries.containsKey(id)) {
            throw const FormatException('سجل التعافي مكرر');
          }
          entries[id] = _entryFromBegin(row);
        case 'outcome':
          if (!entries.containsKey(id)) {
            throw const FormatException('نتيجة سجل التعافي بلا بداية');
          }
          final outcome = row['outcome'];
          if (outcome is! String) {
            throw const FormatException('نتيجة سجل التعافي غير صالحة');
          }
          states[id] = switch (outcome) {
            'confirmed' => OllamaDispatchJournalState.confirmed,
            'aborted' => OllamaDispatchJournalState.aborted,
            'uncertain' => OllamaDispatchJournalState.uncertain,
            _ => throw const FormatException('نتيجة سجل التعافي غير معتمدة'),
          };
        default:
          throw const FormatException('حدث سجل التعافي غير معتمد');
      }
    }
    return {
      for (final entry in entries.values)
        entry.id: OllamaDispatchJournalEntry._(
          id: entry.id,
          sessionId: entry.sessionId,
          chatRuntimeIdentity: entry.chatRuntimeIdentity,
          serverIdentityId: entry.serverIdentityId,
          endpoint: entry.endpoint,
          model: entry.model,
          bodySha256: entry.bodySha256,
          bodyBytes: entry.bodyBytes,
          targetUri: entry.targetUri,
          createdAtUtc: entry.createdAtUtc,
          state: states[entry.id] ?? OllamaDispatchJournalState.dispatching,
        ),
    };
  }

  OllamaDispatchJournalEntry _entryFromBegin(Map<String, dynamic> row) {
    final session = row['session'];
    final chat = row['chat'];
    final server = row['server'];
    final endpoint = row['endpoint'];
    final model = row['model'];
    final bodySha = row['sha256'];
    final bytes = row['bytes'];
    final uri = row['uri'];
    final at = row['at'];
    if (session is! int || session <= 0) {
      throw const FormatException('جلسة سجل التعافي غير صالحة');
    }
    if (chat is! String || !_chatRuntimePattern.hasMatch(chat)) {
      throw const FormatException('هوية سجل التعافي غير صالحة');
    }
    if (server is! String || !_serverIdentityPattern.hasMatch(server)) {
      throw const FormatException('إعلان سجل التعافي غير صالح');
    }
    if (endpoint is! String ||
        model is! String ||
        uri is! String ||
        at is! String) {
      throw const FormatException('حقول سجل التعافي غير صالحة');
    }
    final endpointUri = Uri.tryParse(endpoint);
    if (endpointUri == null || !_plainHttpUri(endpointUri)) {
      throw const FormatException('عنوان سجل التعافي غير صالح');
    }
    final targetUri = Uri.tryParse(uri);
    if (targetUri == null || !_plainHttpUri(targetUri)) {
      throw const FormatException('مسار سجل التعافي غير صالح');
    }
    if (model.isEmpty || model.length > 256 || !_plainText(model)) {
      throw const FormatException('نموذج سجل التعافي غير صالح');
    }
    if (bodySha is! String || !_sha256Pattern.hasMatch(bodySha)) {
      throw const FormatException('بصمة سجل التعافي غير صالحة');
    }
    if (bytes is! int || bytes <= 0 || bytes > _maxBodyBytes) {
      throw const FormatException('حجم سجل التعافي غير صالح');
    }
    final created = DateTime.tryParse(at);
    if (created == null) {
      throw const FormatException('توقيت سجل التعافي غير صالح');
    }
    return OllamaDispatchJournalEntry._(
      id: row['id'] as String,
      sessionId: session,
      chatRuntimeIdentity: chat,
      serverIdentityId: server,
      endpoint: endpointUri.toString(),
      model: model,
      bodySha256: bodySha,
      bodyBytes: bytes,
      targetUri: targetUri.toString(),
      createdAtUtc: created.toUtc(),
      state: OllamaDispatchJournalState.dispatching,
    );
  }

  Future<void> _append(Map<String, Object> row) async {
    await file.writeAsString(
      '${jsonEncode(row)}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  static bool _plainHttpUri(Uri uri) =>
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.hasAuthority &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      uri.query.isEmpty &&
      uri.fragment.isEmpty;

  static bool _plainText(String value) {
    for (var i = 0; i < value.length; i++) {
      final c = value.codeUnitAt(i);
      if (c >= 0xd800 && c <= 0xdbff) {
        if (++i == value.length) return false;
        final low = value.codeUnitAt(i);
        if (low < 0xdc00 || low > 0xdfff) return false;
      } else if (c < 0x20 || c == 0x7f || (c >= 0xdc00 && c <= 0xdfff)) {
        return false;
      }
    }
    return true;
  }

  static String _randomId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
