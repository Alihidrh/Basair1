#!/usr/bin/env python3
"""Deterministic generator of the DRAFT reference-question file (IA-01).

Input : assets/initial_data/bootstrap.sqlite.gz (read only, unpacked to a temp file)
Output: docs/eval/basair_eval_questions_draft.json

Rules
  * Expected evidence is structural: all body paragraphs under one heading
    (heading rows start with '#'; each heading has a plain twin under the same
    number, both are treated as organisational text and never as evidence).
  * No model is used. Questions are either the heading itself
    ("auto_from_heading") or a human-readable paraphrase written by the agent
    ("hand_paraphrase_draft"). EVERY question is "needs_owner_review"; none is
    approved. The owner approves, edits or rejects each one.
  * Selection is an explicit list (no randomness) so the file is reproducible.
"""
import gzip, json, os, re, shutil, sqlite3, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, 'assets/initial_data/bootstrap.sqlite.gz')
OUT = os.path.join(ROOT, 'docs/eval/basair_eval_questions_draft.json')

# (document, heading sequence) -> hand paraphrase or None (= use the heading)
SECTIONS = {
    ('arabic:026', '011'): 'ما الذي ورد في القرآن من تهديد لمن يظلم غيره؟',
    ('arabic:033', '047'): None,
    ('arabic:033', '004'): 'كيف يكون اللجوء إلى الله وطلب العون منه حالة إيمانية؟',
    ('arabic:034', '026'): 'كيف أثّر فقد الإمام علي بالاستشهاد على مسار الأمة؟',
    ('arabic:041', '030'): 'ما سبب تشويه مفاهيم الدين الصحيحة في أذهان الناس؟',
    ('arabic:042', '014'): 'ما طبيعة المواجهة مع أهل الشر وإلى أين يتجه مسارها؟',
    ('arabic:043', '065'): 'ما الذي يوجبه القرآن في وحدة المسلمين وتجنب الفرقة؟',
    ('arabic:048', '037'): None,
    ('arabic:050', '023'): 'ما مخاطر إهمال التصور القرآني للحياة والآخرة؟',
    ('arabic:062', '018'): 'كيف نتصرف بحكمة إذا خالفت أفكار الناس هدي القرآن؟',
    ('arabic:066', '005'): 'ما موقف المتحدث من اجتماع وارسو والتطبيع مع إسرائيل؟',
    ('arabic:068', '028'): 'هل لدى التحالف الذي هاجم اليمن أي مبرر مشروع لعدوانه؟',
    ('arabic:082', '015'): 'ما أصل مشكلة الفقر وكيف يمكن تنشيط الاقتصاد؟',
    ('arabic:101', '005'): 'ما واجب المجتمع نحو تعليم الأبناء ونشر المعرفة؟',
    ('arabic:107', '051'): 'كيف يفقد الإنسان كرامته حين يطمع في المال أو المنصب؟',
    ('arabic:116', '015'): 'كيف تعاون المعتدون مع الميليشيات المسلحة عسكريا وإعلاميا؟',
    ('arabic:121', '054'): 'ما مسار تصعيد العدوان وما المطلوب من الجبهات؟',
    ('arabic:147', '004'): 'كيف ينعكس الإيمان على اتزان الإنسان النفسي وسلوكه؟',
    ('arabic:173', '008'): 'كيف يساعد الشعور بأن الله يراقبنا على الاستقامة؟',
    ('arabic:177', '013'): 'ما الذي ميّز نشأة الإمام علي قبل البعثة وسبقه إلى التصديق؟',
    ('arabic:178', '028'): 'لماذا يجب أن ندرك أن الأمة مستهدفة من أعدائها وما أثر ذلك على الولاء؟',
    ('arabic:187', '031'): 'ما المطلوب منا إدراكه عن حقيقة المواجهة وعاقبة التهاون فيها؟',
    ('arabic:227', '017'): 'كيف نحمي أنفسنا من التضليل عن طريق العلم النافع؟',
    ('arabic:265', '011'): 'ما دور الجماعات التكفيرية في خدمة مشروع الهيمنة الأجنبية؟',
    ('arabic:278', '004'): 'ما الأضرار الكبرى المترتبة على عبادة غير الله؟',
    ('arabic:336', '040'): 'ما العاقبة على من يتجاهل القرآن الكريم؟',
    ('arabic:361', '017'): 'ما قيمة الاستنفار الشعبي ولماذا يعد موقفا سهلا؟',
    ('arabic:380', '020'): 'كيف تفيد خبرات الحياة المتراكمة في تكوين عقل الإنسان؟',
    ('arabic:381', '003'): 'هل الاستمرار في العمل وحده كاف لتحقيق النجاح؟',
    ('arabic:384', '019'): 'ماذا يقصد بقول الإمام إن الهوى شريك العمى؟',
    ('arabic:391', '008'): 'كيف تهزم التضحية والإيثار جبروت الظالمين؟',
    ('arabic:438', '044'): 'كيف يصف المتحدث موقف الحكومات والشعوب العربية من مأساة غزة؟',
    ('arabic:461', '031'): 'كيف قاد الحسد قابيل إلى قتل أخيه؟',
    ('arabic:465', '053'): 'لماذا يتقاعس معظم المسلمين عن نصرة القضية الفلسطينية؟',
    ('arabic:472', '041'): 'ما الجيل الذي يؤمل أن تنتجه الأنشطة التعليمية؟',
    ('arabic:476', '040'): 'كيف تعمل وسائل الإعلام على إضعاف معنويات المسلمين؟',
    ('arabic:479', '011'): 'لماذا لم تعد بيانات الشجب كافية أمام الجرائم؟',
    ('arabic:483', '032'): 'لماذا لا يصلح البخيل لتولي المسؤولية عن أموال الناس؟',
    ('arabic:492', '034'): 'كيف عدل الإمام علي مع أخيه عقيل في قصة الصاع من البر؟',
    ('arabic:495', '079'): 'ماذا قال المتحدث للنظام السعودي حول الوقوع في التورط؟',
    ('arabic:499', '011'): 'ما أهمية عملية الطائرة المسيّرة يافا؟',
    ('arabic:500', '048'): 'هل أعاد قصف ميناء الحديدة هيبة العدو؟',
    ('arabic:533', '070'): 'ما المواقف الثابتة التي تؤكدها الكلمة في ختامها؟',
    ('arabic:539', '014'): 'كيف كان حال المجتمعات البشرية وقت ولادة النبي إبراهيم؟',
}

# Composite questions spanning several sections / lectures (categories 02/03).
COMPOSITES = [
    ('c1', 'ما تقييم المكتبة لمواقف الدول العربية والإسلامية الرسمية تجاه العدوان على غزة؟',
     [('arabic:438', '044'), ('arabic:465', '053'), ('arabic:479', '011')], ['cat02', 'cat03']),
    ('c2', 'ما الحِكَم التي يشرحها المتحدث من وصية الإمام علي في العقل والتجارب والهوى والعمل؟',
     [('arabic:380', '020'), ('arabic:381', '003'), ('arabic:384', '019')], ['cat02', 'cat03']),
    ('c3', 'ما مخاطر الشرك وكيف نشأت ظاهرة عبادة غير الله في المجتمعات البشرية؟',
     [('arabic:278', '004'), ('arabic:539', '014')], ['cat02', 'cat03']),
    ('c4', 'ما أبرز صفات الإمام علي وسيرته كما يعرضها المتحدث في أكثر من محاضرة؟',
     [('arabic:177', '013'), ('arabic:492', '034'), ('arabic:034', '026')], ['cat02', 'cat03']),
]

_DIAC = re.compile('[\u064B-\u065F\u0670\u0640]')


def norm(t):
    t = _DIAC.sub('', t.lower())
    t = re.sub('[أإآٱ]', 'ا', t).replace('ى', 'ي')
    return t


STOP = {'في', 'من', 'عن', 'على', 'الى', 'ما', 'ماذا', 'كيف', 'هل', 'هو', 'هي', 'هذا', 'هذه', 'مع', 'بين', 'لماذا', 'التي', 'الذي', 'ان', 'او', 'لا', 'قبل', 'بعد', 'كان'}


def words(t):
    out = set()
    for w in re.split(r'[^\u0621-\u064Aa-z0-9]+', norm(t)):
        if len(w) > 1 and w not in STOP:
            out.add(w[2:] if w.startswith('ال') and len(w) > 4 else w)
    return out


def overlap(question, bodies):
    q = words(question)
    if not q:
        return 0.0
    b = set()
    for x in bodies:
        b |= words(x)
    return len(q & b) / len(q)


def is_heading(b):
    return b.lstrip().startswith('#')


def main():
    tmp = tempfile.mkdtemp()
    try:
        path = os.path.join(tmp, 'b.sqlite')
        with gzip.open(SRC, 'rb') as f, open(path, 'wb') as o:
            shutil.copyfileobj(f, o)
        db = sqlite3.connect(path)
        titles = dict(db.execute("select id,title from documents where kind='arabic'"))
        secs = {}
        for did in titles:
            rows = db.execute('select sequence,body from segments where document_id=? order by cast(sequence as integer),id', (did,)).fetchall()
            byseq = {}
            for s, b in rows:
                byseq.setdefault(s, []).append(b)
            cur = None
            for s in sorted(byseq, key=int):
                hs = [x for x in byseq[s] if is_heading(x)]
                ps = [x for x in byseq[s] if not is_heading(x)]
                if hs and (not ps or all(x.strip().lstrip('#').strip() == hs[0].strip().lstrip('#').strip() or len(x) < len(hs[0]) + 5 for x in ps)):
                    cur = {'doc': did, 'seq0': s, 'head': hs[0].lstrip(' #').strip().split('\n')[0], 'paras': []}
                    secs[(did, s)] = cur
                elif cur and cur['doc'] == did and ps:
                    cur['paras'].append((s, ps[0]))
        questions = []
        sec_paras = {}
        for (did, s0), para in SECTIONS.items():
            sec = secs.get((did, s0))
            if sec is None or not (3 <= len(sec['paras']) <= 8):
                sys.exit('section unusable: %s %s' % (did, s0))
            sec_paras[(did, s0)] = sec
            bodies = [b for _, b in sec['paras']]
            expected = [{'documentId': did, 'sequence': s} for s, _ in sec['paras']]
            dtitle = titles[did].split('\n')[0].strip()
            note = 'القسم: «%s» في «%s»؛ الفقرات %s–%s. الأدلة المتوقعة = كل فقرات القسم (بنيوي، غير مقيَّم دلالياً).' % (
                sec['head'][:80], dtitle[:60], sec['paras'][0][0], sec['paras'][-1][0])
            if para is None:
                q = sec['head'] if '؟' in sec['head'] or '?' in sec['head'] else 'ما الذي تقوله المكتبة عن: «%s»؟' % sec['head'].rstrip('.')
                origin, tags = 'auto_from_heading', []
            else:
                q = para
                origin = 'hand_paraphrase_draft'
                ov = overlap(q, bodies)
                tags = ['cat01'] if ov <= 0.5 else []
                note += ' تداخل ألفاظ السؤال مع نص الأدلة: %.2f (آلي).' % ov
            questions.append({
                'id': 'q%02d' % (len(questions) + 1), 'question': q, 'tags': tags, 'origin': origin,
                'review': 'needs_owner_review', 'ownerNotes': note, 'expectedKind': 'paragraphs', 'expected': expected,
            })
        for cid, q, parts, tags in COMPOSITES:
            expected = []
            for key in parts:
                expected += [{'documentId': key[0], 'sequence': s} for s, _ in sec_paras[key]['paras']]
            questions.append({
                'id': 'q%02d' % (len(questions) + 1), 'question': q, 'tags': tags, 'origin': 'hand_paraphrase_draft',
                'review': 'needs_owner_review',
                'ownerNotes': 'سؤال مركّب من %d أقسام في %d محاضرات؛ الأدلة = كل فقرات الأقسام.' % (len(parts), len({k[0] for k in parts})),
                'expectedKind': 'paragraphs', 'expected': expected,
            })
        doc = {
            'schema': 'basair-eval-questions/1',
            'about': 'مسودة أولية لملف الأسئلة المرجعية (IA-01). بنيت آلياً من بنية المكتبة المضمّنة (عناوين الأقسام وفقراتها) دون أي نموذج لغوي. كل الأسئلة «تحتاج مراجعة المالك»؛ لا سؤال معتمد. الأدلة المتوقعة بنيوية (كل فقرات القسم) وقد تكون أوسع أو أضيق من الحكم الصحيح؛ يعدّلها المالك. أرقام هذا الملف مسودة تشغيلية وليست حكم جودة.',
            'generator': 'tools/build_eval_draft.py',
            'library': 'assets/initial_data/bootstrap.sqlite.gz (721 وثيقة)',
            'questions': questions,
        }
        os.makedirs(os.path.dirname(OUT), exist_ok=True)
        with open(OUT, 'w', encoding='utf-8') as f:
            json.dump(doc, f, ensure_ascii=False, indent=1)
            f.write('\n')
        print(len(questions), 'questions;', sum(1 for q in questions if 'cat01' in q['tags']), 'cat01;',
              sum(1 for q in questions if q['origin'] == 'auto_from_heading'), 'auto')
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == '__main__':
    main()
