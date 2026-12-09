"""Checks of the offline IA-01 collection adapter; no model quality claims."""
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('kit', ROOT / 'tools/build_baseline_kit.py')
kit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(kit)


class BaselineKitTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sample = kit.sample()

    def test_reuses_ia01_ids_questions_and_reference_schema(self):
        original = json.loads((ROOT / 'docs/eval/basair_eval_questions_draft.json').read_text())
        by_id = {q['id']: q for q in original['questions']}
        self.assertEqual(self.sample['schema'], 'basair-eval-questions/1')
        self.assertEqual(tuple(q['id'] for q in self.sample['questions']), kit.SAMPLE_IDS)
        for q in self.sample['questions']:
            self.assertEqual(q['question'], by_id[q['id']]['question'])
            self.assertEqual(q['expected'], by_id[q['id']]['expected'])

    def test_no_gold_or_semantic_approval_fabricated(self):
        self.assertFalse(self.sample['baselineSelection']['ownerApproved'])
        self.assertFalse(self.sample['baselineSelection']['semanticCoverageCertified'])
        for q in self.sample['questions']:
            self.assertEqual(q['review'], 'needs_owner_review')
            self.assertFalse(q.get('reviewedBy'))
            for concept in q['conceptDraft']:
                self.assertEqual(concept['kind'], 'body_prefix_not_reference_answer')

    def test_full_bodies_not_headings_have_exact_sha_and_row_identity(self):
        for q in self.sample['questions']:
            expected = {(r['documentId'], r['sequence']) for r in q['expected']}
            actual = set()
            for p in q['supportingPassages']:
                self.assertFalse(p['body'].lstrip().startswith('#'))
                self.assertIsInstance(p['segmentId'], int)
                self.assertEqual(hashlib.sha256(p['body'].encode()).hexdigest(), p['bodySha256'])
                actual.add((p['documentId'], p['sequence']))
            self.assertEqual(actual, expected)

    def test_builder_refuses_modified_native_package(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder) / 'bad.zip'
            p.write_bytes(b'not the pinned native package')
            with self.assertRaisesRegex(ValueError, 'altered'):
                kit.build(p, Path(folder) / 'out.zip')
            self.assertFalse((Path(folder) / 'out.zip').exists())

    def test_reproducible_offline_kit_and_payload_manifest(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder) / 'fixture.zip'
            p.write_bytes(b'synthetic ZIP placeholder, not executable')
            with patch.object(kit, 'PACKAGE_SHA', hashlib.sha256(p.read_bytes()).hexdigest()):
                a = kit.build(p, Path(folder) / 'a.zip')
                b = kit.build(p, Path(folder) / 'b.zip')
            self.assertEqual(a.read_bytes(), b.read_bytes())
            with zipfile.ZipFile(a) as archive:
                self.assertIsNone(archive.testzip())
                for line in archive.read('manifest.sha256').decode().splitlines():
                    sha, name = line.split('  ', 1)
                    self.assertEqual(hashlib.sha256(archive.read(name)).hexdigest(), sha)
                self.assertIn('START.cmd', archive.namelist())
                self.assertIn('SqliteSnapshot.cs', archive.namelist())
                self.assertFalse(any(n.endswith(('.gguf', '.sqlite')) for n in archive.namelist()))

    def test_new_release_receipt_is_bound_to_verified_native_source_and_bytes(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            package = root / 'native.zip'
            package.write_bytes(b'synthetic package for provenance contract only')
            info = {'source_commit': 'a' * 40, 'workflow_run_id': 123,
                    'build_and_tests_completed': True,
                    'package_verification': {
                        'archive_sha256': hashlib.sha256(package.read_bytes()).hexdigest(),
                        'zip_matches_release_every_file': True}}
            record = root / 'info.json'
            record.write_text(json.dumps(info))
            out = kit.build(package, root / 'kit.zip', record)
            with zipfile.ZipFile(out) as archive:
                receipt = json.loads(archive.read('Release.json'))
                self.assertEqual(receipt['binaryCommit'], info['source_commit'])
                self.assertEqual(receipt['packageFile'], 'Basair_Windows_x64.zip')
                self.assertEqual(receipt['windowsPackageSha256'], info['package_verification']['archive_sha256'])
                self.assertFalse(receipt['realModelQualityCertified'])
                self.assertFalse(receipt['applicationSmokeTestCompleted'])
                self.assertEqual(archive.read('Basair_Windows_x64.zip'), package.read_bytes())
            for field, value in [('build_and_tests_completed', False), ('source_commit', 'not a commit')]:
                bad = dict(info, **{field: value})
                record.write_text(json.dumps(bad))
                with self.assertRaisesRegex(ValueError, 'provenance'):
                    kit.build(package, root / 'refused.zip', record)
            record.write_text(json.dumps(info))
            package.write_bytes(b'tampered')
            with self.assertRaisesRegex(ValueError, 'altered'):
                kit.build(package, root / 'refused.zip', record)

    def test_approval_page_is_offline_and_data_escaped(self):
        template = (ROOT / 'tools/baseline/Approval.template.html').read_text()
        self.assertIn("connect-src 'none'", template)
        self.assertNotIn('fetch(', template)
        self.assertNotIn('innerHTML', template)
        encoded = json.dumps(self.sample, ensure_ascii=False).replace('<', '\\u003c').replace('&', '\\u0026')
        self.assertNotIn('<', encoded)
        self.assertEqual(json.loads(encoded), self.sample)


if __name__ == '__main__':
    unittest.main()
