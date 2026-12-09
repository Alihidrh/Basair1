import 'dart:convert';
import 'dart:math';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_source.dart';
import 'ai_answer_segments.dart';
import 'ai_candidate_pool.dart' show headingClassSql;

class EvidenceIdentityFailure extends FormatException {
  EvidenceIdentityFailure(this.failure) : super(failure.message);
  final SegmentFailure failure;
}

const libraryIdentityKey = 'ai_library_identity_v1';

enum CitationStatus {
  current,
  legacy,
  ambiguous,
  missing,
  changed,
  otherLibrary,
  heading,
  invalid,
}

class CitationResolution {
  const CitationResolution(this.status, this.detail, {this.source});
  final CitationStatus status;
  final String detail;
  final AiSource? source;
  bool get usable => status == CitationStatus.current;
}

/// IA-09/31: identities live in result metadata only. No library/index rewrite.
class EvidenceIdentityStore {
  EvidenceIdentityStore(this.db);
  final Database db;
  Future<String> libraryId() async {
    final existing = await db.query(
      'local_meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [libraryIdentityKey],
    );
    if (existing.isNotEmpty) return existing.single['value'] as String;
    final random = Random.secure();
    final bytes = List.generate(24, (_) => random.nextInt(256));
    await db.rawInsert(
      'INSERT OR IGNORE INTO local_meta(key,value) VALUES(?,?)',
      [libraryIdentityKey, 'basair-library-v1:${base64Url.encode(bytes)}'],
    );
    return (await db.query(
          'local_meta',
          columns: ['value'],
          where: 'key=?',
          whereArgs: [libraryIdentityKey],
        )).single['value']
        as String;
  }

  Future<int> revision(DatabaseExecutor tx) async =>
      (await tx.rawQuery(
            'SELECT value FROM ai_corpus_revision WHERE id=1',
          )).single['value']
          as int;
  Future<List<Map<String, Object?>>> _rows(
    DatabaseExecutor tx,
    AiSource source,
  ) => tx.rawQuery(
    'SELECT s.id,s.document_id,s.sequence,s.body,d.title,d.date_text,CASE WHEN ${headingClassSql('s', 't')} THEN 1 ELSE 0 END is_heading FROM segments s JOIN documents d ON d.id=s.document_id WHERE ${source.segmentId != null ? 's.id=?' : 's.document_id=? AND s.sequence=?'} ORDER BY s.id',
    source.segmentId != null
        ? [source.segmentId]
        : [source.documentId, source.sequence],
  );
  AiSource _source(
    Map<String, Object?> row,
    AiSource previous, {
    String? identity,
    int? revision,
  }) => AiSource(
    segmentId: row['id'] as int,
    documentId: row['document_id'] as String,
    sequence: row['sequence'] as String,
    title: row['title'] as String,
    date: row['date_text'] as String? ?? '',
    body: row['body'] as String,
    score: previous.score,
    bodySha256: paragraphDigest(row['body'] as String),
    libraryId: identity,
    libraryRevision: revision,
    evidenceVersion: 1,
    quoteStart: previous.quoteStart,
    quoteEnd: previous.quoteEnd,
  );

  /// Only fresh retrieval calls capture. Saved chat decoding never calls this.
  Future<List<AiSource>> capture(List<AiSource> sources) async {
    final identity = await libraryId();
    return db.transaction((tx) async {
      final rev = await revision(tx);
      final out = <AiSource>[];
      for (final source in sources) {
        Never reject(
          SegmentFailureCode code,
          String detail, {
          String phase = 'search',
        }) => throw EvidenceIdentityFailure(
          SegmentFailure(
            code,
            detail,
            reference: sources.indexOf(source) + 1,
            responsibleStage: phase,
          ),
        );
        final rows = await _rows(tx, source);
        if (rows.isEmpty) {
          reject(
            SegmentFailureCode.missingEvidence,
            'صف الفقرة الأصلية غير موجود',
          );
        }
        if (rows.length != 1) {
          reject(
            SegmentFailureCode.ambiguousEvidence,
            'المادة والتسلسل لا يحددان فقرة فريدة؛ يلزم صف الدليل الفعلي',
          );
        }
        final row = rows.single;
        if (row['is_heading'] == 1) {
          reject(
            SegmentFailureCode.evidenceIdentity,
            'العنوان ليس متن دليل',
            phase: 'read',
          );
        }
        if (row['document_id'] != source.documentId ||
            row['sequence'] != source.sequence) {
          reject(
            SegmentFailureCode.evidenceIdentity,
            'هوية صف الفقرة لا تطابق الدليل المستخدم',
            phase: 'read',
          );
        }
        if (row['body'] != source.body ||
            source.bodySha256 != null &&
                source.bodySha256 != paragraphDigest(source.body)) {
          reject(
            SegmentFailureCode.evidenceChanged,
            'تغير متن الدليل أو بصمته؛ لا استبدال ولا إعادة توثيق صامتة',
            phase: 'read',
          );
        }
        if (source.libraryId != null && source.libraryId != identity) {
          reject(
            SegmentFailureCode.libraryMismatch,
            'هوية المكتبة لا تطابق مرجع الدليل',
          );
        }
        out.add(_source(row, source, identity: identity, revision: rev));
      }
      return out;
    });
  }

  Future<CitationResolution> resolve(AiSource source) async {
    final modern = source.hasEvidenceIdentity;
    if (source.libraryId != null && source.libraryId != await libraryId()) {
      return const CitationResolution(
        CitationStatus.otherLibrary,
        'المرجع من مكتبة أخرى؛ لم يُستبدل',
      );
    }
    final rows = await _rows(db, source);
    if (rows.isEmpty) {
      return const CitationResolution(
        CitationStatus.missing,
        'حُذفت الفقرة أو تعذر العثور عليها؛ لم تُستبدل بفقرة مشابهة',
      );
    }
    if (rows.length != 1) {
      return const CitationResolution(
        CitationStatus.ambiguous,
        'مرجع قديم ملتبس: توجد فقرات تشترك في المادة والتسلسل؛ لا اختيار صامت',
      );
    }
    final row = rows.single;
    if (row['is_heading'] == 1) {
      return const CitationResolution(
        CitationStatus.heading,
        'العنوان بيانات تعريفية وليس دليلًا من متن المكتبة',
      );
    }
    if (row['document_id'] != source.documentId ||
        row['sequence'] != source.sequence) {
      return const CitationResolution(
        CitationStatus.changed,
        'تغير ارتباط صف الفقرة بالمادة أو تسلسله',
      );
    }
    final body = row['body'] as String;
    if (source.bodySha256 != null &&
            paragraphDigest(body) != source.bodySha256 ||
        source.body.isNotEmpty && (source.bodyIsExcerpt?!body.contains(source.body):body != source.body)) {
      return const CitationResolution(
        CitationStatus.changed,
        'تغير متن الفقرة منذ استعماله؛ النص المحفوظ ليس النص الحالي',
      );
    }
    if (!modern) {
      return CitationResolution(
        CitationStatus.legacy,
        'مرجع قديم بلا هوية مكتبة وبصمة محفوظتين؛ العرض للمراجعة ولا يضيف توثيقًا بأثر رجعي',
        source: source.copyBody(body),
      );
    }
    if (source.evidenceVersion != 1) {
      return const CitationResolution(
        CitationStatus.invalid,
        'إصدار هوية الدليل غير مدعوم',
      );
    }
    if(source.quoteText!=null&&!body.contains(source.quoteText!))return const CitationResolution(CitationStatus.invalid,'النص المقتبس المحفوظ لا يوجد في متن المرجع');
    final start = source.quoteStart, end = source.quoteEnd;
    if ((start == null) != (end == null) ||
        start != null && (start < 0 || end! <= start || end > body.length)) {
      return const CitationResolution(
        CitationStatus.invalid,
        'نطاق الاقتباس المحفوظ غير صالح',
      );
    }
    bool bisectsSurrogate(int offset) =>
        offset > 0 &&
        offset < body.length &&
        body.codeUnitAt(offset) >= 0xdc00 &&
        body.codeUnitAt(offset) <= 0xdfff &&
        body.codeUnitAt(offset - 1) >= 0xd800 &&
        body.codeUnitAt(offset - 1) <= 0xdbff;
    if (start != null &&
        (bisectsSurrogate(start) ||
            bisectsSurrogate(end!) ||
            source.quoteText != null &&
                body.substring(start, end) != source.quoteText)) {
      return const CitationResolution(
        CitationStatus.invalid,
        'نطاق الاقتباس لا يطابق النص المستعمل أو يقطع حرفًا',
      );
    }
    final rev = await revision(db);
    return CitationResolution(
      CitationStatus.current,
      rev == source.libraryRevision
          ? 'طابقت هوية صف الفقرة وبصمة متنها'
          : 'تغيرت مراجعة المكتبة؛ هذه الفقرة نفسها ما زالت مطابقة لبصمتها المحفوظة',
      source: source.copyBody(body),
    );
  }
}
