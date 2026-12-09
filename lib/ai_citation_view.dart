import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_source.dart';
import 'ai_evidence_identity.dart';

/// Exact read-only citation surface, independent of document sequence navigation.
Future<void> openLibraryCitation(
  BuildContext context,
  Database db,
  AiSource source,
) async {
  CitationResolution resolution;
  try {
    resolution = await EvidenceIdentityStore(db).resolve(source);
  } catch (e) {
    resolution = CitationResolution(
      CitationStatus.invalid,
      'تعذر فحص المرجع: $e',
    );
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('${source.title} — فقرة ${source.sequence}'),
      content: SizedBox(
        width: 760,
        child: SingleChildScrollView(
          child: CitationParagraphView(
            resolution: resolution,
            snapshot: source,
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('إغلاق'),
        ),
      ],
    ),
  );
}

class CitationParagraphView extends StatelessWidget {
  const CitationParagraphView({
    super.key,
    required this.resolution,
    required this.snapshot,
  });
  final CitationResolution resolution;
  final AiSource snapshot;
  @override
  Widget build(BuildContext context) {
    final body = resolution.source?.body ?? snapshot.body;
    final start = snapshot.quoteStart, end = snapshot.quoteEnd;
    final highlight =
        resolution.usable &&
        start != null &&
        end != null &&
        start >= 0 &&
        end <= body.length &&
        start < end;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          resolution.detail,
          key: const Key('citation-status'),
          style: TextStyle(
            color: resolution.usable ? Colors.teal : Colors.deepOrange,
            fontWeight: FontWeight.bold,
          ),
        ),
        if (!resolution.usable)
          const Text(
            'النص المحفوظ للمراجعة فقط؛ لا فقرة بديلة ولا توثيق بأثر رجعي.',
          ),
        Text(
          'المادة: ${snapshot.documentId} • التاريخ: ${snapshot.date} • صف الفقرة: ${snapshot.segmentId ?? 'غير محفوظ'}',
        ),
        if (snapshot.libraryId != null)
          SelectableText(
            'هوية المكتبة: ${snapshot.libraryId}\nمراجعتها: ${snapshot.libraryRevision} • إصدار الدليل: ${snapshot.evidenceVersion}\nبصمة المتن: ${snapshot.bodySha256}',
          ),
        if(resolution.usable&&snapshot.quoteText!=null&&!highlight)const Text('لا نطاق اقتباس فريد محفوظ؛ يعرض المتن كاملًا دون تخمين موضع النص'),
      const SizedBox(height: 12),
        if (body.isEmpty)
          const Text('لا متن محفوظ يمكن عرضه')
        else
          SelectableText.rich(
            TextSpan(
              style: DefaultTextStyle.of(
                context,
              ).style.copyWith(fontSize: 18, height: 1.6),
              children: highlight
                  ? [
                      TextSpan(text: body.substring(0, start)),
                      TextSpan(
                        text: body.substring(start, end),
                        style: const TextStyle(
                          backgroundColor: Color(0xFFFFE59A),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      TextSpan(text: body.substring(end)),
                    ]
                  : [TextSpan(text: body)],
            ),
            key: const Key('citation-body'),
          ),
      ],
    );
  }
}
