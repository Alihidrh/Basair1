import 'dart:convert';

import 'ai_answer_segments.dart';
import 'ai_answer_text_verifier.dart' show literalQuoteRanges;
import 'ai_source.dart';
import 'ai_synthesis.dart';

/// IA-12: a call-sized part of one answer. References remain numbered against
/// the complete answer's evidence list, even when an axis uses the same paragraph
/// as another axis. This is a drafting schedule, not a semantic coverage verdict.
class AnswerDraftBatch {
  AnswerDraftBatch(
    this.axis,
    Iterable<int> numbers, {
    this.checkpointPath = '',
    this.span,
  }) : numbers = List.unmodifiable(numbers);

  final String axis;
  final List<int> numbers;
  final String checkpointPath;

  /// A drafting window into one original paragraph. The source itself and
  /// its global reference number are never replaced by this window.
  final ({int start, int end})? span;

  String textFor(int number, List<AiSource> sources) {
    final body = sources[number - 1].body;
    final window = span;
    if (window == null) return body;
    if (numbers.length != 1 || numbers.single != number) {
      throw StateError('نافذة الصياغة لا تطابق رقم الفقرة');
    }
    return body.substring(window.start, window.end);
  }

  List<AnswerDraftBatch> split({String? singletonBody}) {
    if (numbers.length > 1) {
      final middle = numbers.length ~/ 2;
      return [
        AnswerDraftBatch(
          axis,
          numbers.take(middle),
          checkpointPath: '$checkpointPath-L',
        ),
        AnswerDraftBatch(
          axis,
          numbers.skip(middle),
          checkpointPath: '$checkpointPath-R',
        ),
      ];
    }
    if (numbers.isEmpty || singletonBody == null) return const [];
    final start = span?.start ?? 0;
    final end = span?.end ?? singletonBody.length;
    final window = singletonBody.substring(start, end);
    final runes = window.runes.toList();
    if (runes.length < 2) return const [];

    final midpoint = runes.length ~/ 2;
    final naturalBoundary = RegExp(r'\s|[،؛.!؟]')
        .allMatches(window)
        .map((m) => m.end)
        .where((i) => i >= window.length / 4 && i <= 3 * window.length / 4);
    final target = String.fromCharCodes(runes.take(midpoint)).length;
    final nearest = naturalBoundary.fold<int?>(
      null,
      (best, i) =>
          best == null || (i - target).abs() < (best - target).abs() ? i : best,
    );
    final offset = nearest ?? target;
    final cut = start + offset;
    final left = singletonBody.substring(start, cut);
    final right = singletonBody.substring(cut, end);
    if (left.trim().isEmpty || right.trim().isEmpty) return const [];
    return [
      AnswerDraftBatch(
        axis,
        numbers,
        checkpointPath: '$checkpointPath-L',
        span: (start: start, end: cut),
      ),
      AnswerDraftBatch(
        axis,
        numbers,
        checkpointPath: '$checkpointPath-R',
        span: (start: cut, end: end),
      ),
    ];
  }
}

/// Split the evidence already selected by IA-24/26. Every selected paragraph
/// appears in at least one call; axes may share paragraphs. The per-call limit
/// bounds a prompt, never the length of the assembled answer.
List<AnswerDraftBatch> planAnswerBatches(
  List<AiSource> sources,
  SynthesisResult? synthesis, {
  int sourcesPerCall = 4,
}) {
  if (sourcesPerCall < 1) throw ArgumentError.value(sourcesPerCall);
  final batches = <AnswerDraftBatch>[];
  final used = <int>{};

  void add(String axis, List<int> numbers) {
    for (var i = 0; i < numbers.length; i += sourcesPerCall) {
      batches.add(
        AnswerDraftBatch(
          axis,
          numbers.skip(i).take(sourcesPerCall),
          checkpointPath: '${batches.length}',
        ),
      );
    }
    used.addAll(numbers);
  }

  if (synthesis != null && synthesis.ran) {
    for (final axis in synthesis.axes) {
      final numbers = <int>[];
      for (var i = 0; i < sources.length; i++) {
        final s = sources[i];
        if (axis.entries.any(
          (e) =>
              e.candidate.segmentId == s.segmentId &&
              e.candidate.documentId == s.documentId &&
              e.candidate.body == s.body,
        )) {
          numbers.add(i + 1);
        }
      }
      if (numbers.isNotEmpty) add(axis.title, numbers);
    }
  }
  add('سائر الأدلة', [
    for (var i = 0; i < sources.length; i++)
      if (!used.contains(i + 1)) i + 1,
  ]);
  return batches;
}

class AnswerBatchFailure implements Exception {
  AnswerBatchFailure(this.batch, this.detail);
  final int batch;
  final String detail;
  @override
  String toString() => 'دفعة الصياغة ${batch + 1}: $detail';
}

/// Only a window may explicitly report that it contributes no relevant text.
bool emptyAnswerWindow(String raw, AnswerDraftBatch batch) {
  if (batch.span == null) return false;
  try {
    final value = jsonDecode(raw);
    return value is Map &&
        value.length == 1 &&
        value['segments'] is List &&
        (value['segments'] as List).isEmpty;
  } on FormatException {
    return false;
  }
}

/// Diagnostic-only coverage ledger. Coordinates are UTF-16 offsets in the
/// immutable original paragraph. A non-zero count means the window contributed
/// structurally valid segments, not that every statement was covered.
typedef AnswerDraftWindow = ({
  String path,
  int reference,
  int start,
  int end,
  int segments,
});

class AnswerWindowAudit {
  const AnswerWindowAudit._(this.windows);
  static const empty = AnswerWindowAudit._([]);
  final List<AnswerDraftWindow> windows;
  bool get fragmented => windows.isNotEmpty;
  int get contributing => windows.where((window) => window.segments > 0).length;
  int get withoutEvidence => windows.length - contributing;

  List<Map<String, Object>> toJson() => [
    for (final w in windows)
      {
        'path': w.path,
        'reference': w.reference,
        'start': w.start,
        'end': w.end,
        'segments': w.segments,
      },
  ];

  static AnswerWindowAudit fromJson(Object? raw, List<AiSource> sources) {
    if (raw is! List) {
      throw const FormatException('سجل نوافذ الصياغة غير صالح');
    }
    final windows = <AnswerDraftWindow>[];
    for (final item in raw) {
      if (item case {
        'path': final String path,
        'reference': final int reference,
        'start': final int start,
        'end': final int end,
        'segments': final int segments,
      }) {
        windows.add((
          path: path,
          reference: reference,
          start: start,
          end: end,
          segments: segments,
        ));
      } else {
        throw const FormatException('بيانات نافذة الصياغة غير صالحة');
      }
    }
    return _validated(windows, sources);
  }

  static AnswerWindowAudit _validated(
    List<AnswerDraftWindow> windows,
    List<AiSource> sources,
  ) {
    if (windows.isEmpty) return empty;
    final paths = <String>{};
    final groups = <(String, int), List<AnswerDraftWindow>>{};
    for (final w in windows) {
      if (!RegExp(r'^\d+(?:-[LR])+$').hasMatch(w.path) ||
          !paths.add(w.path) ||
          w.reference < 1 ||
          w.reference > sources.length ||
          w.start < 0 ||
          w.end <= w.start ||
          w.end > sources[w.reference - 1].body.length ||
          w.segments < 0) {
        throw const FormatException(
          'يتعذر ربط نافذة الصياغة بحدود فقرتها الأصلية',
        );
      }
      (groups[(w.path.split('-').first, w.reference)] ??= []).add(w);
    }
    for (final g in groups.values) {
      g.sort((a, b) => a.start.compareTo(b.start));
      var end = 0;
      for (final w in g) {
        if (w.start != end) {
          throw const FormatException('فجوة أو تداخل في نوافذ الفقرة');
        }
        end = w.end;
      }
      if (g.length < 2 || end != sources[g.first.reference - 1].body.length) {
        throw const FormatException('لم تُغطِّ نوافذ الصياغة كامل متن الفقرة');
      }
    }
    return AnswerWindowAudit._(List.unmodifiable(windows));
  }
}

/// Capture only counts and source coordinates after the combined draft passed
/// assembly. No answer text, paths on disk, or new source identities are saved.
AnswerWindowAudit measureAnswerWindows(
  List<AnswerDraftBatch> batches,
  List<String> raws,
  List<AiSource> sources,
) {
  if (batches.length != raws.length) {
    throw const FormatException('نوافذ الإجابة غير مكتملة');
  }
  final windows = <AnswerDraftWindow>[];
  for (var i = 0; i < batches.length; i++) {
    final batch = batches[i];
    final span = batch.span;
    if (span == null) continue;
    final int count;
    if (emptyAnswerWindow(raws[i], batch)) {
      count = 0;
    } else {
      final parsed = parseAnswerSegments(
        raws[i],
        sources,
        requireCitation: true,
      );
      if (!parsed.ok) {
        throw AnswerBatchFailure(i, parsed.failure!.message);
      }
      count = parsed.answer!.segments.length;
    }
    windows.add((
      path: batch.checkpointPath,
      reference: batch.numbers.single,
      start: span.start,
      end: span.end,
      segments: count,
    ));
  }
  return AnswerWindowAudit._validated(windows, sources);
}

/// Every batch must be valid IA-28 JSON with references to paragraphs it saw.
/// IA-30, IA-29, library identity and IA-27 still check the combined draft.
/// No failed or truncated batch is turned into a partially approved answer.
String assembleAnswerBatches(
  List<String> raws,
  List<AnswerDraftBatch> batches,
  List<AiSource> sources, {
  bool allowEmptyWindow = false,
}) {
  if (raws.length != batches.length || raws.isEmpty) {
    throw StateError('دفعات الإجابة غير مكتملة');
  }
  final segments = <Map<String, Object?>>[];
  for (var i = 0; i < raws.length; i++) {
    final batch = batches[i];
    if (emptyAnswerWindow(raws[i], batch)) continue;
    final parsed = parseAnswerSegments(raws[i], sources, requireCitation: true);
    if (!parsed.ok) throw AnswerBatchFailure(i, parsed.failure!.message);
    final allowed = batches[i].numbers.toSet();
    final cited = <int>{};
    for (final segment in parsed.answer!.segments) {
      if (segment.refs.any((ref) => !allowed.contains(ref.number))) {
        throw AnswerBatchFailure(
          i,
          'استشهدت المسودة بفقرة لم تُعرض لهذه الدفعة',
        );
      }
      final span = batch.span;
      if (span != null &&
          segment.kind.isQuotation &&
          !segment.refs.any(
            (ref) =>
                literalQuoteRanges(
                  segment.text,
                  sources[ref.number - 1].body,
                ).any(
                  (range) => range.start >= span.start && range.end <= span.end,
                ),
          )) {
        throw AnswerBatchFailure(
          i,
          'الاقتباس ليس داخل نافذة الفقرة المعروضة لهذه الدفعة',
        );
      }
      cited.addAll(segment.refs.map((ref) => ref.number));
      segments.add({
        'kind': segment.kind.wire,
        'text': segment.text,
        'refs': [for (final ref in segment.refs) ref.number],
      });
    }
    final missing = allowed.difference(cited);
    if (missing.isNotEmpty) {
      throw AnswerBatchFailure(
        i,
        'لم تُستعمل الفقرات المعروضة لهذه الدفعة: ${missing.toList()..sort()}؛ هذا فحص إحالات لا يثبت اكتمال المضامين',
      );
    }
  }
  if (segments.isEmpty &&
      !(allowEmptyWindow &&
          batches.length == 1 &&
          batches.single.span != null)) {
    throw AnswerBatchFailure(0, 'لم تُنتج نوافذ الفقرة أي مضمون مسند');
  }
  return jsonEncode({'segments': segments});
}
