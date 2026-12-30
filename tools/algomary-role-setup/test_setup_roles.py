import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import setup_roles as s

class InspectTests(unittest.TestCase):
    def test_read_only_absent_root(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)/'absent'
            data=s.state(root)
            self.assertFalse(root.exists())
            self.assertFalse(data['changed'])
            self.assertFalse(data['roles_enabled'])

    def test_no_role_hash_or_key_disclosure(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); roles=root/'Config'/'BasairRoles'; roles.mkdir(parents=True)
            secret='a'*64
            (roles/'settings.json').write_text(json.dumps({'enabled':True,'token_sha256':secret}),encoding='utf-8')
            before=(roles/'settings.json').read_bytes()
            data=s.state(root)
            self.assertTrue(data['separate_role_hash_configured'])
            self.assertNotIn(secret,json.dumps(data))
            self.assertEqual(before,(roles/'settings.json').read_bytes())

    def test_do_not_overwrite_active_tls(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); tls=root/'Config'/'OwnerTLS'; tls.mkdir(parents=True)
            (tls/'settings.json').write_text(json.dumps({'version':1,'enabled':True}),encoding='utf-8')
            with self.assertRaises(s.Blocked):
                s.verify_disabled_targets(root,mock.Mock())
            self.assertTrue((tls/'settings.json').exists())

    def test_hash_manifest_detects_changed_stage_file(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            for name in s.STAGED_FILES:
                p=root/name; p.parent.mkdir(parents=True,exist_ok=True); p.write_text('fixture',encoding='utf-8')
            manifest=s.staged_manifest(root)
            target=root/s.STAGED_FILES[0]; target.write_text('changed',encoding='utf-8')
            self.assertNotEqual(manifest,s.staged_manifest(root))

    def test_no_changes_on_non_windows(self):
        with mock.patch.object(s.os,'name','posix'):
            with self.assertRaises(s.Blocked):
                s.ensure_admin()

if __name__=='__main__':
    unittest.main()
