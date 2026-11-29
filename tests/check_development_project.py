"""Local, synthetic package-contract tests; never builds/runs Basair."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[1]
loader = importlib.util.spec_from_file_location('development_package', ROOT / 'tools/package_development_project.py')
pkg = importlib.util.module_from_spec(loader)
loader.loader.exec_module(pkg)


class DevelopmentPackageTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='package-contract-', dir=ROOT / 'build')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'Releases').mkdir()
        (self.root / 'build').mkdir()
        self.run_git('init', '-b', 'genspark_ai_developer')
        for name in pkg.REQUIRED:
            target = self.root / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes((ROOT / pkg.SPEC).read_bytes() if name == pkg.SPEC else b'synthetic fixture\n')
        (self.root / '.gitignore').write_text('Releases/\nbuild/\n', encoding='utf-8')
        self.commit()
        self.archive = self.root / 'Releases/project.zip'

    def run_git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.root),
                                        '-c', 'user.name=Package Fixture',
                                        '-c', 'user.email=fixture@example.invalid', *args],
                                       stderr=subprocess.DEVNULL)

    def commit(self):
        self.run_git('add', '.')
        self.run_git('commit', '-m', 'synthetic contract fixture')

    def make(self, evidence=()):
        return pkg.create_package(self.root, self.archive, evidence)

    def rewrite(self, transform):
        with zipfile.ZipFile(self.archive) as z:
            files = {name: z.read(name) for name in z.namelist()}
        manifest = json.loads(files[pkg.MANIFEST])
        transform(files, manifest)
        files[pkg.MANIFEST] = json.dumps(manifest).encode()
        with zipfile.ZipFile(self.archive, 'w', zipfile.ZIP_DEFLATED) as z:
            for name, data in files.items():
                z.writestr(name, data)

    def test_complete_source_and_full_history_restore_without_prerequisite(self):
        extra = self.root / 'lib/extra.dart'
        extra.write_text('// second commit\n')
        self.commit()
        record = self.root / 'build/proof.json'
        record.write_text('{"synthetic":true}')
        result = self.make([record])
        self.assertEqual(result['full_history_commits'], 2)
        self.assertTrue(result['self_contained_history_restored'])
        self.assertTrue(result['all_source_bytes_match_git'])
        with zipfile.ZipFile(self.archive) as z:
            self.assertIn(pkg.BUNDLE, z.namelist())
            self.assertIn('handoff/evidence/proof.json', z.namelist())
            self.assertNotIn('.git/config', z.namelist())
        self.assertEqual(pkg.verify_package(self.archive)['archive_sha256'], result['archive_sha256'])

    def test_dirty_and_untracked_source_are_not_silently_omitted(self):
        (self.root / 'lib/main.dart').write_text('modified')
        with self.assertRaises(pkg.PackageError):
            self.make()
        self.run_git('restore', 'lib/main.dart')
        (self.root / 'lib/untracked.dart').write_text('untracked')
        with self.assertRaises(pkg.PackageError):
            self.make()

    def test_existing_download_is_never_overwritten(self):
        self.archive.write_bytes(b'existing download')
        with self.assertRaises(pkg.PackageError):
            self.make()
        self.assertEqual(self.archive.read_bytes(), b'existing download')

    def test_required_components_and_original_specification_are_enforced(self):
        (self.root / 'pubspec.lock').unlink()
        self.commit()
        with self.assertRaises(pkg.PackageError):
            self.make()
        self.run_git('restore', '--source=HEAD~1', 'pubspec.lock')
        (self.root / pkg.SPEC).write_text('changed original')
        self.commit()
        with self.assertRaises(pkg.PackageError):
            self.make()

    def test_tracked_links_and_credentials_are_rejected(self):
        os.symlink('main.dart', self.root / 'lib/link.dart')
        self.commit()
        with self.assertRaises(pkg.PackageError):
            self.make()
        (self.root / 'lib/link.dart').unlink()
        self.commit()
        # Even deleting an unsafe file in a later commit must not launder it
        # into the full reachable history delivered to another account.
        (self.root / 'tools').mkdir(exist_ok=True)
        key = self.root / 'tools/credentials.json'
        key.write_text('{"synthetic":"not a real credential"}')
        self.commit()
        key.unlink()
        self.commit()
        with self.assertRaises(pkg.PackageError):
            self.make()

    def test_sensitive_or_outside_evidence_is_rejected(self):
        for filename in ['private_key.json', 'profile-baseline.json', 'weights.gguf']:
            file = self.root / 'build' / filename
            file.write_text('synthetic only')
            with self.assertRaises(pkg.PackageError):
                self.make([file])
        outside = self.root / 'outside.json'
        outside.write_text('{}')
        self.run_git('add', 'outside.json')
        # Evidence path validation is also tested directly via a safe tracked
        # source file below; no dirty tree exception may stand in for it.
        outside.unlink()
        self.run_git('reset', '--', 'outside.json')
        with self.assertRaises(pkg.PackageError):
            self.make([self.root / 'pubspec.yaml'])

    def test_unsafe_and_case_colliding_windows_paths_are_rejected(self):
        for names in [['../escape'], ['/absolute'], ['a\\b'], ['file:stream'],
                      ['CON.txt'], ['a.'], ['Name', 'name'], ['a', 'a/b']]:
            with self.subTest(names=names), self.assertRaises(pkg.PackageError):
                pkg.safe_names(names)

    def test_changed_bytes_and_extra_entries_are_rejected(self):
        self.make()
        self.rewrite(lambda files, _m: files.__setitem__('lib/main.dart', b'changed'))
        with self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)
        self.archive.unlink()
        self.make()
        self.rewrite(lambda files, _m: files.__setitem__('extra.txt', b'extra'))
        with self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)

    def test_forged_manifest_hash_cannot_hide_source_bundle_mismatch(self):
        self.make()
        def forge(files, manifest):
            files['lib/main.dart'] = b'forged source'
            manifest['source_files']['lib/main.dart'] = pkg.record(files['lib/main.dart'])
        self.rewrite(forge)
        with self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)

    def test_unsafe_handoff_entry_with_a_valid_hash_is_rejected(self):
        self.make()
        def forge(files, manifest):
            name = 'handoff/evidence/credentials.json'
            files[name] = b'synthetic'
            manifest['handoff_files'][name] = pkg.record(files[name])
        self.rewrite(forge)
        with self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)

    def test_zip_non_regular_metadata_is_rejected(self):
        self.make()
        with zipfile.ZipFile(self.archive) as z:
            files = {name: z.read(name) for name in z.namelist()}
        for mode in [0o120777, 0o010644, 0o060644]:
            with self.subTest(mode=mode):
                with zipfile.ZipFile(self.archive, 'w') as z:
                    for name, data in files.items():
                        info = zipfile.ZipInfo(name)
                        if name == 'lib/main.dart':
                            info.create_system = 3
                            info.external_attr = mode << 16
                        z.writestr(info, data)
                with self.assertRaises(pkg.PackageError):
                    pkg.verify_package(self.archive)

    def test_size_limits_are_checked_before_reading_payloads(self):
        self.make()
        with mock.patch.object(pkg, 'MAX_FILE', 1), self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)
        with mock.patch.object(pkg, 'MAX_TOTAL', 1), self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)

    def test_manifest_cannot_claim_a_release_or_boolean_version(self):
        self.make()
        self.rewrite(lambda _files, manifest: manifest.update(release_ready=True))
        with self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)
        self.rewrite(lambda _files, manifest: manifest.update(release_ready=False, version=True))
        with self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)

    def test_incremental_bundle_cannot_masquerade_as_complete_history(self):
        initial = self.run_git('rev-parse', 'HEAD').decode().strip()
        (self.root / 'lib/main.dart').write_text('second synthetic revision')
        self.commit()
        self.make()
        incremental = self.root / 'build/incremental.bundle'
        self.run_git('bundle', 'create', str(incremental), 'refs/heads/genspark_ai_developer', '^' + initial)
        def forge(files, manifest):
            files[pkg.BUNDLE] = incremental.read_bytes()
            manifest['handoff_files'][pkg.BUNDLE] = pkg.record(files[pkg.BUNDLE])
        self.rewrite(forge)
        with self.assertRaises(pkg.PackageError):
            pkg.verify_package(self.archive)


if __name__ == '__main__':
    unittest.main(verbosity=2)
