import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'ai_library_language.dart';
import 'ai_source.dart';
import 'ai_citation_view.dart';

class LibraryLanguagePage extends StatefulWidget {
  const LibraryLanguagePage({super.key, required this.db});
  final Database db;
  @override
  State<LibraryLanguagePage> createState() => _LibraryLanguagePageState();
}

class _LibraryLanguagePageState extends State<LibraryLanguagePage> {
  late final store = LibraryLanguageStore(widget.db);
  LibraryLanguagePolicy? policy;
  List<Map<String, Object?>> proposals = [];
  List<int> versions = [];
  String status = 'قراءة السياسة…';
  bool busy = false, cancelled = false;
  int cursor = 0;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final current = await store.load(),
          list = await store.candidates(),
          history = await store.versions();
      final saved = await widget.db.query(
        'local_meta',
        where: 'key=?',
        whereArgs: ['ai_term_candidate_cursor_v1'],
      );
      if (mounted) {
        setState(() {
          policy = current;
          proposals = list;
          versions = history;
          cursor = saved.isEmpty
              ? 0
              : int.parse(saved.single['value'] as String);
          status =
              'الإصدار ${current.version} • ${current.terms.length} مصطلحًا معتمدًا. المقترحات لم تعتمد تلقائيًا.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => status = 'تعذر فتح السياسة دون استبدالها: $e');
      }
    }
  }

  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await action();
      if (mounted) await load();
    } catch (e) {
      if (mounted) setState(() => status = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> editStyle() async {
    final base = policy!;
    var voice = base.adoptedVoice,
        style = base.styleRules,
        attribution = base.attributionRules;
    var phrases = base.externalPhrases.join('\n'),
        intents = base.attributionIntents.join('\n');
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('سياسة الصياغة ونسبة الأقوال'),
          content: SizedBox(
            width: 680,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SwitchListTile(
                    title: const Text('تبني لغة المكتبة وتقديم المضمون مباشرة'),
                    value: voice,
                    onChanged: (v) => update(() => voice = v),
                  ),
                  TextFormField(
                    key: const Key('language-style-rules'),
                    initialValue: style,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText: 'قواعد الأسلوب والصيغ والألقاب المعتمدة',
                    ),
                    onChanged: (v) => style = v,
                  ),
                  TextFormField(
                    initialValue: attribution,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText: 'نسبة الأقوال والفصل بين النقل والاستنتاج',
                    ),
                    onChanged: (v) => attribution = v,
                  ),
                  TextFormField(
                    initialValue: phrases,
                    maxLines: 4,
                    decoration: const InputDecoration(
                      labelText:
                          'عبارات لا تستعمل في الصياغة المباشرة — كل عبارة بسطر',
                    ),
                    onChanged: (v) => phrases = v,
                  ),
                  TextFormField(
                    initialValue: intents,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText:
                          'ألفاظ السؤال التي تسمح بصيغ النسبة اللازمة — كل لفظ بسطر',
                    ),
                    onChanged: (v) => intents = v,
                  ),
                  const Text(
                    'الاقتباس الحرفي لا تبدل ألفاظه. الاستنتاج لا ينسب إلى صاحبه الأصلي، حتى في المقارنات.',
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('حفظ إصدار جديد'),
            ),
          ],
        ),
      ),
    );
    if (result == true) {
      await run(() async {
        await store.save(
          LibraryLanguagePolicy(
            version: base.version,
            adoptedVoice: voice,
            styleRules: style,
            attributionRules: attribution,
            externalPhrases: _lines(phrases),
            attributionIntents: _lines(intents),
            terms: base.terms,
          ),
          expectedVersion: base.version,
        );
      });
    }
  }

  List<String> _lines(String value) => value
      .split('\n')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toSet()
      .toList();
  Future<void> editTerm({
    LibraryTerm? term,
    Map<String, Object?>? proposal,
  }) async {
    final base = policy!;
    var preferred = term?.preferred ?? proposal?['term'] as String? ?? '';
    var accepted = term?.accepted.join('\n') ?? '',
        discouraged = term?.discouraged.join('\n') ?? '',
        note = term?.note ?? '';
    final evidence =
        term?.evidence ??
        (proposal == null
            ? <AiSource>[]
            : [
                AiSource.fromJson(
                  jsonDecode(proposal['source'] as String)
                      as Map<String, dynamic>,
                ),
              ]);
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          proposal == null
              ? 'مصطلح بقرار المالك'
              : 'مراجعة مقترح من متن المكتبة',
        ),
        content: SizedBox(
          width: 650,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  key: const Key('language-term-preferred'),
                  initialValue: preferred,
                  decoration: const InputDecoration(
                    labelText: 'المصطلح أو الصيغة المعتمدة',
                  ),
                  onChanged: (v) => preferred = v,
                ),
                TextFormField(
                  initialValue: accepted,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'بدائل مقبولة — كل لفظ بسطر',
                  ),
                  onChanged: (v) => accepted = v,
                ),
                TextFormField(
                  initialValue: discouraged,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'ألفاظ تستلزم مراجعة وتصحيحًا خارج الاقتباس',
                  ),
                  onChanged: (v) => discouraged = v,
                ),
                TextFormField(
                  initialValue: note,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: 'قيد المعنى والسياق والصيغة',
                  ),
                  onChanged: (v) => note = v,
                ),
                for (final source in evidence)
                  Column(
                    children: [
                      SelectableText(source.body),
                      TextButton(
                        onPressed: () =>
                            openLibraryCitation(context, widget.db, source),
                        child: const Text('فحص فقرة المقترح الأصلية'),
                      ),
                    ],
                  ),
                const Text(
                  'المقترح لفظ مستخرج من المتن، وليس حكمًا بأنه مصطلح المكتبة النهائي. الاعتماد مسؤولية المالك ولا يغير ألفاظ النصوص.',
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('اعتماد المصطلح'),
          ),
        ],
      ),
    );
    if (result != true) return;
    await run(() async {
      if (proposal != null) {
        await store.acceptCandidate(
          proposal['id'] as String,
          preferred: preferred,
          accepted: _lines(accepted),
          discouraged: _lines(discouraged),
          note: note,
        );
      } else {
        final updated = LibraryTerm(
          id: term?.id ?? 'owner-${DateTime.now().microsecondsSinceEpoch}',
          preferred: preferred,
          accepted: _lines(accepted),
          discouraged: _lines(discouraged),
          note: note,
          evidence: evidence,
        );
        await store.save(
          LibraryLanguagePolicy.fromJson({
            ...base.toJson(),
            'terms': [
              for (final t in base.terms)
                if (t.id != term?.id) t.toJson(),
              updated.toJson(),
            ],
          }),
          expectedVersion: base.version,
        );
      }
    });
  }

  Future<void> propose() async {
    cancelled = false;
    await run(() async {
      final page = await store.propose(
        after: cursor,
        cancelled: () => cancelled || !mounted,
      );
      cursor = page.cursor;
      await widget.db.insert('local_meta', {
        'key': 'ai_term_candidate_cursor_v1',
        'value': '$cursor',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      if (mounted) {
        setState(
          () => status =
              'قرئت ${page.rows} فقرة في هذه الدفعة. المقترحات تنتظر المراجعة البشرية.',
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('هوية المكتبة ولغتها ومعجمها')),
    body: Directionality(
      textDirection: TextDirection.rtl,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Text(status, key: const Key('language-status')),
          const Text(
            'السياسة محفوظة بإصدارات قابلة للرجوع. لا معجم نهائي تلقائي، ولا تغيير لمتون المكتبة أو فهرسها. تقدير النموذج للمعنى لا يثبت الأمانة قطعًا.',
          ),
          if (policy != null) ...[
            Wrap(
              spacing: 12,
              children: [
                FilledButton(
                  key: const Key('language-edit-style'),
                  onPressed: busy ? null : editStyle,
                  child: const Text('تعديل سياسة اللغة'),
                ),
                OutlinedButton(
                  key: const Key('language-add-term'),
                  onPressed: busy ? null : () => editTerm(),
                  child: const Text('إضافة مصطلح بقرار المالك'),
                ),
                OutlinedButton(
                  key: const Key('language-propose'),
                  onPressed: busy ? null : propose,
                  child: const Text('إعداد دفعة مقترحات من المتون'),
                ),
                if (busy)
                  TextButton(
                    onPressed: () => setState(() => cancelled = true),
                    child: const Text('إلغاء إعداد المقترحات'),
                  ),
              ],
            ),
            DropdownButtonFormField<int>(
              key: ValueKey('language-version-${policy!.version}'),
              initialValue: policy!.version,
              decoration: const InputDecoration(
                labelText: 'الرجوع إلى إصدار محفوظ',
              ),
              items: [
                for (final v in versions)
                  DropdownMenuItem(value: v, child: Text('الإصدار $v')),
              ],
              onChanged: busy
                  ? null
                  : (v) {
                      if (v != null) run(() => store.activate(v));
                    },
            ),
            const SizedBox(height: 16),
            Text(
              'المعتمد (${policy!.terms.length})',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            for (final term in policy!.terms)
              ListTile(
                title: Text(term.preferred),
                subtitle: Text(
                  'البدائل: ${term.accepted.join('، ')}\n${term.note}',
                ),
                trailing: IconButton(
                  icon: const Icon(Icons.edit),
                  onPressed: busy ? null : () => editTerm(term: term),
                ),
              ),
            const SizedBox(height: 16),
            Text(
              'مقترحات غير معتمدة — عرض أول 100، وتبقى البقية محفوظة',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            for (final proposal in proposals)
              ListTile(
                title: Text(proposal['term'] as String),
                subtitle: const Text('يتطلب فحص المتن واعتماد المالك'),
                trailing: Wrap(
                  children: [
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => editTerm(proposal: proposal),
                      child: const Text('مراجعة واعتماد'),
                    ),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () => run(
                              () => store.rejectCandidate(
                                proposal['id'] as String,
                              ),
                            ),
                      child: const Text('رفض'),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    ),
  );
}
