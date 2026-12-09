import 'dart:convert';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_answer_segments.dart';
import 'ai_source.dart';
import 'ai_execution.dart' show executionHash;
import 'ai_candidate_pool.dart' show headingClassSql;
import 'ai_evidence_identity.dart';

String languageMatchForm(String s) => s
    .replaceAll(RegExp(r'[\u064b-\u065f\u0670\u0640]'), '')
    .replaceAll(RegExp('[أإآٱ]'), 'ا')
    .replaceAll('ى', 'ي')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();
bool containsLanguageForm(String text, String form) {
  final needle = languageMatchForm(form);
  if (needle.isEmpty) return false;
  return RegExp(
    '(?:^|[^\\p{L}\\p{M}\\p{N}])${RegExp.escape(needle)}(?=\$|[^\\p{L}\\p{M}\\p{N}])',
    unicode: true,
  ).hasMatch(languageMatchForm(text));
}

class LibraryTerm {
  LibraryTerm({
    required this.id,
    required this.preferred,
    this.accepted = const [],
    this.discouraged = const [],
    this.note = '',
    this.evidence = const [],
  }) {
    if (id.isEmpty ||
        preferred.trim().isEmpty ||
        [
          preferred,
          ...accepted,
          ...discouraged,
          note,
        ].any((s) => s.length > 10000)) {
      throw const FormatException('مصطلح غير صالح');
    }
    if (discouraged.any(
      (s) => [
        preferred,
        ...accepted,
      ].any((a) => languageMatchForm(a) == languageMatchForm(s)),
    )) {
      throw const FormatException('اللفظ نفسه معتمد وممنوع');
    }
  }
  final String id, preferred, note;
  final List<String> accepted, discouraged;
  final List<AiSource> evidence;
  bool relevant(String text) => [
    preferred,
    ...accepted,
    ...discouraged,
  ].any((s) => containsLanguageForm(text, s));
  Map<String, dynamic> toJson() => {
    'id': id,
    'preferred': preferred,
    'accepted': accepted,
    'discouraged': discouraged,
    'note': note,
    'evidence': [for (final s in evidence) s.toJson()],
  };
  Map<String, Object?> get instruction => {
    'preferred': preferred,
    'accepted': accepted,
    'discouraged': discouraged,
    'rule': note,
  };
  factory LibraryTerm.fromJson(Map<String, dynamic> j) => LibraryTerm(
    id: j['id'] as String,
    preferred: j['preferred'] as String,
    accepted: List<String>.from(j['accepted'] as List),
    discouraged: List<String>.from(j['discouraged'] as List),
    note: j['note'] as String? ?? '',
    evidence: [
      for (final r in j['evidence'] as List? ?? [])
        AiSource.fromJson(Map<String, dynamic>.from(r as Map)),
    ],
  );
}

/// Owner policy, not an automatically inferred vocabulary. No quote rewriting.
class LibraryLanguagePolicy {
  LibraryLanguagePolicy({
    this.version = 0,
    this.adoptedVoice = true,
    this.externalPhrases = const [
      'النص يقول',
      'يقول النص',
      'تقول المكتبة',
      'يزعم النص',
      'وفقا لوجهة نظر النص',
    ],
    this.attributionIntents = const [
      'من قال',
      'صاحب القول',
      'من صاحب',
      'قارن',
      'مقارنة',
      'مواقف',
      'موقف',
    ],
    this.styleRules =
        'قدم المضمون مباشرة بلغة المكتبة مع الإحالة؛ حافظ على الشروط والاستثناءات والنفي والسياق. العنوان للتعريف فقط.',
    this.attributionRules =
        'النص الأصلي قول مصدره. إعادة الصياغة مضمون مسند لا اقتباس. الربط والاستنتاج عمل بصائر ولا ينسبان إلى المتحدث الأصلي. صيغ النسبة اللازمة لسؤال القائل أو مقارنة المواقف مسموحة.',
    this.terms = const [],
  }) {
    if (version < 0 ||
        terms.map((t) => t.id).toSet().length != terms.length ||
        [
          styleRules,
          attributionRules,
          ...externalPhrases,
          ...attributionIntents,
        ].any((s) => s.length > 10000)) {
      throw const FormatException('سياسة لغة غير صالحة');
    }
  }
  final int version;
  final bool adoptedVoice;
  final List<String> externalPhrases, attributionIntents;
  final String styleRules, attributionRules;
  final List<LibraryTerm> terms;
  bool attributionAllowed(String question) =>
      attributionIntents.any(question.contains);
  Map<String, Object?> projection(String text) => {
    'adoptedVoice': adoptedVoice,
    'externalPhrases': externalPhrases,
    'attributionIntents': attributionIntents,
    'styleRules': styleRules,
    'attributionRules': attributionRules,
    'terms': [
      for (final t in terms)
        if (t.relevant(text)) t.instruction,
    ],
  };
  String fingerprint(String text) => executionHash(projection(text));
  Map<String, dynamic> toJson() => {
    'version': version,
    'adoptedVoice': adoptedVoice,
    'externalPhrases': externalPhrases,
    'attributionIntents': attributionIntents,
    'styleRules': styleRules,
    'attributionRules': attributionRules,
    'terms': [for (final t in terms) t.toJson()],
  };
  factory LibraryLanguagePolicy.fromJson(Map<String, dynamic> j) =>
      LibraryLanguagePolicy(
        version: j['version'] as int,
        adoptedVoice: j['adoptedVoice'] as bool,
        externalPhrases: List<String>.from(j['externalPhrases'] as List),
        attributionIntents: List<String>.from(j['attributionIntents'] as List),
        styleRules: j['styleRules'] as String,
        attributionRules: j['attributionRules'] as String,
        terms: [
          for (final t in j['terms'] as List)
            LibraryTerm.fromJson(Map<String, dynamic>.from(t as Map)),
        ],
      );
  List<SegmentFailure> check(StructuredAnswer answer, String question) {
    final out = <SegmentFailure>[];
    for (final s in answer.segments) {
      if (s.kind == SegmentKind.quote) {
        continue; // Literal evidence remains untouched.
      }
      void fail(String text) => out.add(
        SegmentFailure(
          SegmentFailureCode.languagePolicy,
          text,
          segment: s.index,
          reference: s.refs.firstOrNull?.number,
          responsibleStage: 'answer',
        ),
      );
      if (adoptedVoice && !attributionAllowed(question)) {
        for (final phrase in externalPhrases) {
          if (containsLanguageForm(s.text, phrase)) {
            fail(
              'تعبير خارج هوية الصياغة المعتمدة: «$phrase»؛ اعرض المضمون مباشرة',
            );
          }
        }
      }
      for (final term in terms) {
        for (final form in term.discouraged) {
          if (containsLanguageForm(s.text, form)) {
            fail(
              '«$form» يخالف المصطلح المعتمد «${term.preferred}»؛ يلزم تصحيح يحفظ المعنى ولا يغير اقتباسًا',
            );
          }
        }
      }
    }
    return out;
  }
}

const languagePolicyKey = 'ai_library_language_active_v1';

class LibraryLanguageStore {
  LibraryLanguageStore(this.db);
  final Database db;
  Future<void> ensure() async {
    await db.execute(
      'CREATE TABLE IF NOT EXISTS ai_language_policies(version INTEGER PRIMARY KEY,payload TEXT NOT NULL,sha256 TEXT NOT NULL,created TEXT NOT NULL,action TEXT NOT NULL)',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS ai_term_candidates(id TEXT PRIMARY KEY,term TEXT NOT NULL,source TEXT NOT NULL,state TEXT NOT NULL)',
    );
  }

  Future<LibraryLanguagePolicy> load() async {
    await ensure();
    final active = await db.query(
      'local_meta',
      where: 'key=?',
      whereArgs: [languagePolicyKey],
    );
    if (active.isEmpty) return LibraryLanguagePolicy();
    final version = int.parse(active.single['value'] as String);
    return readVersion(version);
  }

  Future<LibraryLanguagePolicy> readVersion(int version) async {
    if (version == 0) return LibraryLanguagePolicy();
    final rows = await db.query(
      'ai_language_policies',
      where: 'version=?',
      whereArgs: [version],
    );
    if (rows.length != 1) {
      throw const FormatException(
        'إصدار سياسة اللغة غير موجود؛ لا استبدال صامت',
      );
    }
    final payload =
        jsonDecode(rows.single['payload'] as String) as Map<String, dynamic>;
    if (executionHash(payload) != rows.single['sha256']) {
      throw const FormatException('تغيرت بصمة سياسة اللغة');
    }
    return LibraryLanguagePolicy.fromJson(payload);
  }

  Future<LibraryLanguagePolicy> save(
    LibraryLanguagePolicy policy, {
    required int expectedVersion,
    String action = 'owner_edit',
    String? candidateId,
    AiSource? candidateSource,
  }) async {
    await ensure();
    return db.transaction((tx) async {
      final current = await tx.query(
        'local_meta',
        where: 'key=?',
        whereArgs: [languagePolicyKey],
      );
      if ((current.isEmpty
              ? 0
              : int.parse(current.single['value'] as String)) !=
          expectedVersion) {
        throw StateError('تغير إصدار السياسة أثناء التحرير؛ أعد فتحها');
      }
      if (candidateId != null) {
        final pending = await tx.query(
          'ai_term_candidates',
          where: 'id=? AND state=?',
          whereArgs: [candidateId, 'pending'],
        );
        final row = await tx.query(
          'segments',
          where: 'id=?',
          whereArgs: [candidateSource!.segmentId],
        );
        final library = await tx.query(
          'local_meta',
          where: 'key=?',
          whereArgs: [libraryIdentityKey],
        );
        if (pending.length != 1 ||
            row.length != 1 ||
            library.single['value'] != candidateSource.libraryId ||
            row.single['document_id'] != candidateSource.documentId ||
            row.single['sequence'] != candidateSource.sequence ||
            paragraphDigest(row.single['body'] as String) !=
                candidateSource.bodySha256) {
          throw StateError('تغير المقترح أو دليله قبل الاعتماد؛ لم يحفظ إصدار');
        }
        await tx.update(
          'ai_term_candidates',
          {'state': 'accepted'},
          where: 'id=?',
          whereArgs: [candidateId],
        );
      }
      final version =
          ((await tx.rawQuery(
                'SELECT COALESCE(MAX(version),0) n FROM ai_language_policies',
              )).single['n']
              as int) +
          1;
      final next = LibraryLanguagePolicy.fromJson({
        ...policy.toJson(),
        'version': version,
      });
      await tx.insert('ai_language_policies', {
        'version': version,
        'payload': jsonEncode(next.toJson()),
        'sha256': executionHash(next.toJson()),
        'created': DateTime.now().toUtc().toIso8601String(),
        'action': action,
      });
      await tx.insert('local_meta', {
        'key': languagePolicyKey,
        'value': '$version',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return next;
    });
  }

  Future<void> activate(int version) async {
    await ensure();
    await readVersion(version);
    await db.insert('local_meta', {
      'key': languagePolicyKey,
      'value': '$version',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<int>> versions() async {
    await ensure();
    return [
      0,
      ...(await db.query(
        'ai_language_policies',
        columns: ['version'],
        orderBy: 'version DESC',
      )).map((r) => r['version'] as int),
    ];
  }

  /// A bounded page of BODY-derived proposals with source anchors, never gold.
  Future<({int cursor, int rows})> propose({
    int after = 0,
    bool Function()? cancelled,
  }) async {
    await ensure();
    final rows = await db.rawQuery(
      'SELECT s.id,s.document_id,s.sequence,s.body,d.title,d.date_text FROM segments s JOIN documents d ON d.id=s.document_id WHERE s.id>? AND NOT ${headingClassSql('s', 't')} ORDER BY s.id LIMIT 128',
      [after],
    );
    final identities = EvidenceIdentityStore(db);
    for (final row in rows) {
      if (cancelled?.call() == true) {
        throw StateError('أوقف إعداد المصطلحات؛ المقترحات المكتملة محفوظة');
      }
      final source = (await identities.capture([
        AiSource(
          segmentId: row['id'] as int,
          documentId: row['document_id'] as String,
          sequence: row['sequence'] as String,
          title: row['title'] as String,
          date: row['date_text'] as String? ?? '',
          body: row['body'] as String,
          score: 0,
        ),
      ])).single;
      final words = RegExp(
        r'[\u0621-\u064a\u064b-\u065f]{4,}',
        unicode: true,
      ).allMatches(source.body).map((m) => m[0]!).toSet();
      for (final term in words) {
        final id = executionHash({
          'term': term,
          'row': source.segmentId,
          'body': source.bodySha256,
          'library': source.libraryId,
        });
        await db.insert('ai_term_candidates', {
          'id': id,
          'term': term,
          'source': jsonEncode(source.toJson()),
          'state': 'pending',
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    }
    return (cursor: rows.lastOrNull?['id'] as int? ?? after, rows: rows.length);
  }

  Future<List<Map<String, Object?>>> candidates() async {
    await ensure();
    return db.query(
      'ai_term_candidates',
      where: "state='pending'",
      orderBy: 'term,id',
      limit: 100,
    );
  }

  Future<LibraryLanguagePolicy> acceptCandidate(
    String id, {
    required String preferred,
    List<String> accepted = const [],
    List<String> discouraged = const [],
    String note = '',
  }) async {
    final rows = await db.query(
      'ai_term_candidates',
      where: 'id=? AND state=?',
      whereArgs: [id, 'pending'],
    );
    if (rows.length != 1) throw StateError('المقترح غير متاح');
    final source = AiSource.fromJson(
      jsonDecode(rows.single['source'] as String) as Map<String, dynamic>,
    );
    if (!(await EvidenceIdentityStore(db).resolve(source)).usable) {
      throw StateError('تغير دليل المقترح؛ أعد إعداده ولا تعتمد نسبة قديمة');
    }
    final base = await load();
    final term = LibraryTerm(
      id: id,
      preferred: preferred,
      accepted: accepted,
      discouraged: discouraged,
      evidence: [source],
      note: note,
    );
    final next = await save(
      LibraryLanguagePolicy.fromJson({
        ...base.toJson(),
        'terms': [...base.terms.map((t) => t.toJson()), term.toJson()],
      }),
      expectedVersion: base.version,
      action: 'owner_accept_candidate',
      candidateId: id,
      candidateSource: source,
    );
    return next;
  }

  Future<void> rejectCandidate(String id) => db.update(
    'ai_term_candidates',
    {'state': 'rejected'},
    where: 'id=?',
    whereArgs: [id],
  );
}
