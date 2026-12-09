#!/usr/bin/env python3
"""Build an offline collection kit around a SHA-verified native Windows release.

Developer-only builder. Owner needs Windows PowerShell 5.1, not Python/Flutter.
Keeps IA-01 question IDs/schema; no second evaluation/retrieval engine.
"""
import argparse
import copy
import gzip
import hashlib
import json
from pathlib import Path
import sqlite3
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
PACKAGE_SHA = '2e9f7f0c28471cebd6e5b294b1ef5936f86c472c24f3f5e4a7b58c0ee570d56d'
SAMPLE_IDS = ('q01', 'q03', 'q13', 'q28', 'q46', 'q48')


def sample():
    draft = json.loads((ROOT / 'docs/eval/basair_eval_questions_draft.json').read_text())
    data = copy.deepcopy(draft)
    data['about'] = ('عينة مقترحة من IA-01، 6/48، لا أسئلة معتمدة. الأدلة بنيوية؛ '
                     'المضامين مقترحات استخراجية من متن الفقرات وليست إجابات مرجعية. '
                     'يلزم اعتماد بشري ومطابقة هوية مكتبة الاختبار قبل أي حكم جودة.')
    data['questions'] = [q for q in data['questions'] if q['id'] in SAMPLE_IDS]
    data['baselineSelection'] = {'source': 'docs/eval/basair_eval_questions_draft.json',
                                 'sourceSha256': hashlib.sha256((ROOT / 'docs/eval/basair_eval_questions_draft.json').read_bytes()).hexdigest(),
                                 'ownerApproved': False, 'semanticCoverageCertified': False}
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / 'seed.sqlite'
        path.write_bytes(gzip.decompress((ROOT / 'assets/initial_data/bootstrap.sqlite.gz').read_bytes()))
        db = sqlite3.connect(f'file:{path}?mode=ro', uri=True)
        try:
            for q in data['questions']:
                q['review'] = 'needs_owner_review'
                q['supportingPassages'], q['conceptDraft'] = [], []
                for ref in q['expected']:
                    rows = db.execute('SELECT id, body FROM segments WHERE document_id=? AND sequence=? ORDER BY id',
                                      (ref['documentId'], ref['sequence'])).fetchall()
                    # Same heading/twin exclusion as the IA-01 draft generator.
                    headings = {b.strip().lstrip('#').strip() for _, b in rows if b.lstrip().startswith('#')}
                    bodies = [(i, b) for i, b in rows if not b.lstrip().startswith('#') and b.strip() not in headings]
                    if not bodies:
                        raise ValueError(f'No body evidence for {q["id"]}: {ref}')
                    for row_id, body in bodies:
                        q['supportingPassages'].append({**ref, 'segmentId': row_id, 'body': body,
                                                       'bodySha256': hashlib.sha256(body.encode()).hexdigest(),
                                                       'library': 'repository bootstrap; must match actual test library'})
                    q['conceptDraft'].append({'evidence': ref, 'extractivePrompt': bodies[0][1][:220],
                                              'status': 'needs_owner_review', 'kind': 'body_prefix_not_reference_answer'})
        finally:
            db.close()
    return data


def build(package, output, release_info=None):
    info = json.loads(release_info.read_text()) if release_info else None
    expected = info['package_verification']['archive_sha256'] if info else PACKAGE_SHA
    if info:
        import re
        if not re.fullmatch(r'[0-9a-f]{40}', info.get('source_commit', '')) or not info.get('build_and_tests_completed') or not info['package_verification'].get('zip_matches_release_every_file'):
            raise ValueError('Refuse unverified release provenance')
    if hashlib.sha256(package.read_bytes()).hexdigest() != expected:
        raise ValueError('Refuse altered Windows package')
    data = sample()
    encoded = json.dumps(data, ensure_ascii=False).replace('<', '\\u003c').replace('&', '\\u0026')
    template = (ROOT / 'tools/baseline/Approval.template.html').read_text()
    html = template.replace('__SAMPLE_JSON__', encoded)
    output.parent.mkdir(parents=True, exist_ok=True)
    # Reproducible payload order/timestamps. Archive contains no owner data.
    names = ('START.cmd', 'Baseline.ps1', 'Common.ps1', 'SqliteSnapshot.cs',
             'Compatibility.template.json', 'Release.json', 'StageMeasurements.csv')
    files = {name: (ROOT / 'tools/baseline' / name).read_bytes() for name in names}
    files['Approval.html'] = html.encode()
    files['basair_eval_questions_sample.json'] = (json.dumps(data, ensure_ascii=False, indent=2)+'\n').encode()
    package_name = 'Basair_Windows_x64.zip' if info else 'Basair_Windows_b220fa8_x64.zip'
    files[package_name] = package.read_bytes()
    if info:
        receipt = json.loads(files['Release.json'])
        receipt.update(binaryCommit=info['source_commit'], approvedPlanCommit=info['source_commit'],
                       workflowRun=info['workflow_run_id'], windowsPackageSha256=expected,
                       packageFile=package_name, applicationSmokeTestCompleted=False,
                       realModelQualityCertified=False,
                       sourceEquivalence='Application built from binaryCommit; documentation may subsequently advance')
        receipt.pop('artifactId', None)
        receipt.pop('githubArtifactSha256', None)
        files['Release.json'] = (json.dumps(receipt, indent=2)+'\n').encode()
        files['windows-build-info.json'] = release_info.read_bytes()
    files['README_AR.md'] = (ROOT / 'docs/Basair_AI_Real_Baseline_Runbook.md').read_bytes()
    files['manifest.sha256'] = ''.join(f'{hashlib.sha256(body).hexdigest()}  {name}\n' for name, body in sorted(files.items())).encode()
    with zipfile.ZipFile(output, 'w', zipfile.ZIP_DEFLATED) as archive:
        for name, body in sorted(files.items()):
            info = zipfile.ZipInfo(name, (2026, 12, 9, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            archive.writestr(info, body)
    return output


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--package', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--release-info', type=Path, help='Verified native workflow build-info JSON for a newer release')
    args = parser.parse_args()
    path = build(args.package, args.output, args.release_info)
    print(path, hashlib.sha256(path.read_bytes()).hexdigest())
