import 'dart:io';
import 'package:path/path.dart' as p;
import 'ollama_dispatch_journal.dart';

/// Startup gate for frozen Ollama text dispatch.
///
/// A dispatch that was begun and never proven complete in a previous run needs
/// an explicit user decision. Until every such record is resolved, this gate
/// fails closed: the frozen sender refuses to start any new dispatch, before
/// any connection, permit use or journal write.
///
/// The gate is a snapshot taken from [OllamaDispatchJournal.pendingDispatches]
/// at startup; it never retries a send, never resolves a record by itself and
/// never hides a journal read error. [decide] only records what the user chose.
class OllamaDispatchRecoveryGate {
  OllamaDispatchRecoveryGate._(this.journal, this._pending);

  final OllamaDispatchJournal journal;
  final List<OllamaDispatchJournalEntry> _pending;

  /// Read the journal now and build the gate for this run.
  static Future<OllamaDispatchRecoveryGate> load(
    OllamaDispatchJournal journal,
  ) async {
    final pending = await journal.pendingDispatches();
    return OllamaDispatchRecoveryGate._(journal, List.of(pending));
  }

  /// Pending records still awaiting an explicit decision, oldest file order.
  List<OllamaDispatchJournalEntry> get pending => List.unmodifiable(_pending);

  bool get requiresDecision => _pending.isNotEmpty;

  /// Throws a safe [StateError] while any pending record is unresolved.
  void ensureClear() {
    if (_pending.isEmpty) return;
    throw StateError(
      'توجد إرسالات معلقة في سجل التعافي؛ يلزم قرار صريح قبل أي إرسال جديد',
    );
  }

  /// Record the user's explicit decision for one pending dispatch.
  ///
  /// The record leaves [pending] only after the decision is durable, so a
  /// failed write keeps the gate closed. This never retries the dispatch.
  Future<OllamaDispatchJournalEntry> decide(
    OllamaDispatchJournalEntry entry,
    OllamaDispatchRecoveryDecision decision,
  ) async {
    final index = _pending.indexWhere((pending) => pending.id == entry.id);
    if (index < 0) {
      throw StateError('الإرسال المعلق المطلوب غير موجود؛ أعد فحص السجل');
    }
    final resolved = await journal.resolve(_pending[index], decision);
    _pending.removeAt(index);
    return resolved;
  }
}

/// Startup scan of [journalFile] before any dispatch is attempted.
Future<OllamaDispatchRecoveryGate> loadOllamaDispatchRecoveryGate(
  File journalFile,
) => OllamaDispatchRecoveryGate.load(FileOllamaDispatchJournal(journalFile));

/// File name of the dispatch recovery journal inside the library data folder.
const ollamaDispatchJournalFileName = 'ollama_dispatch_journal.jsonl';

/// The one place that names the journal file for a library data [folder].
///
/// Path only: this neither creates the file nor its folder. A missing file
/// means no pending dispatch (the journal reader treats it as empty).
File ollamaDispatchJournalFile(Directory folder) =>
    File(p.join(folder.path, ollamaDispatchJournalFileName));
