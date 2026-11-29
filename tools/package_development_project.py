"""Create/verify a source-only Basair handoff, without network or deployment.

Uses committed bytes, not a recursive workspace copy. The ZIP includes a full
single-branch Git bundle; verification restores it in an empty local bare repo.
Hashes prove consistency, not authorship. Never runs packaged application code.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import stat
import subprocess
import tempfile
import zipfile
from pathlib import Path

SPEC = 'docs/Basair_Final_Development_Prompt_AR_v2.txt'
SPEC_SHA = 'd3bb14f58b589b46e89590c134071ae593683a3e510e8c8c084ba07089aa1b8c'
BUNDLE = 'handoff/project_history.bundle'
MANIFEST = 'handoff/manifest.json'
GUIDE = 'handoff/HANDOFF_AR.txt'
MAX_FILE = 64 * 1024 * 1024
MAX_TOTAL = 256 * 1024 * 1024
DIRECTORIES = {'lib', 'test', 'tests', 'assets', 'docs', 'tools', 'windows', 'Original_Update_Files'}
TOP = {'.gitignore', '.metadata', 'BUILD_WINDOWS.bat', 'SETUP_WINDOWS.bat',
       'analysis_options.yaml', 'pubspec.yaml', 'pubspec.lock', 'README_ابدأ_هنا.md'}
REQUIRED = {SPEC, 'pubspec.yaml', 'pubspec.lock', 'lib/main.dart', 'BUILD_WINDOWS.bat',
            'tools/build_windows.ps1', 'windows/runner/main.cpp',
            'assets/initial_data/bootstrap.sqlite.gz'}


class PackageError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise PackageError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def git(root, *args):
    result = subprocess.run(['git', '-C', str(root), *args], capture_output=True)
    require(result.returncode == 0, 'Local Git operation failed: ' + args[0])
    return result.stdout


def safe_names(names):
    require(len(names) <= 100000, 'Too many paths')
    seen, files = set(), set()
    for name in names:
        require(isinstance(name, str) and bool(name), 'Invalid path')
        require('\\' not in name and not any(ord(c) < 32 for c in name), 'Unsafe path')
        parts = name.split('/')
        for part in parts:
            require(part not in {'', '.', '..'} and not part.endswith((' ', '.')), 'Unsafe path component')
            require(not any(c in '<>:"|?*' for c in part), 'Unsafe Windows path')
            stem = part.split('.')[0].upper()
            require(stem not in {'CON', 'PRN', 'AUX', 'NUL'} and
                    re.fullmatch(r'(COM|LPT)[1-9]', stem) is None, 'Reserved Windows name')
        lower = name.casefold()
        require(lower not in seen, 'Duplicate/case-colliding path')
        seen.add(lower)
        files.add(lower)
    for name in files:
        parts = name.split('/')
        require(not any('/'.join(parts[:i]) in files for i in range(1, len(parts))),
                'File/directory collision')


def sensitive(name):
    parts = name.lower().split('/')
    base = parts[-1]
    return (any(p in {'.git', '.tool-home', '.pub-cache', '.flutter-sdk', 'wineprefix',
                      'appdata', 'profiles', '.test-data'} for p in parts)
            or base.startswith(('.env', 'core.')) or base == 'core'
            or any(word in base for word in ('credentials', 'private_key'))
            or base.endswith(('.gguf', '.db', '.sqlite', '.sqlite3', '.dill', '.core',
                              '.exe', '.dll', '.so', '.pem', '.key', '.pfx', '.p12'))
            or (base.endswith(('.sqlite.gz', '.db.gz')) and
                name != 'assets/initial_data/bootstrap.sqlite.gz'))


def source_path(name):
    parts = name.split('/')
    allowed = (name in TOP or (len(parts) > 1 and parts[0] in DIRECTORIES)
               or (name.startswith('.github/workflows/') and name.endswith(('.yml', '.yaml'))))
    require(allowed and not sensitive(name), 'Unapproved source path: ' + name)


def tree(root, ref):
    result = {}
    for entry in git(root, 'ls-tree', '-rz', ref).split(b'\0'):
        if not entry:
            continue
        meta, raw = entry.split(b'\t', 1)
        mode, kind, _oid = meta.split()
        name = raw.decode('utf-8')
        require(mode in {b'100644', b'100755'} and kind == b'blob', 'Links/submodules forbidden')
        result[name] = mode
    safe_names(list(result))
    for name in result:
        source_path(name)
    require(REQUIRED <= result.keys(), 'Missing project source components')
    return result


def audit_history(root, ref):
    objects = git(root, '-c', 'core.quotePath=false', 'rev-list', '--objects', ref).splitlines()
    for row in objects:
        _oid, _, path = row.partition(b' ')
        if path:
            require(not sensitive(path.decode('utf-8')), 'Sensitive path in reachable history')
    ids = b''.join(row.split(b' ', 1)[0] + b'\n' for row in objects)
    proc = subprocess.run(['git', '-C', str(root), 'cat-file',
                           '--batch-check=%(objecttype) %(objectsize)'],
                          input=ids, capture_output=True)
    require(proc.returncode == 0, 'History audit failed')
    sizes = [int(row.split()[1]) for row in proc.stdout.splitlines() if row.startswith(b'blob ')]
    require(sizes and max(sizes) <= MAX_FILE, 'Oversized history blob')
    return {'commits': int(git(root, 'rev-list', '--count', ref)),
            'largest_blob_bytes': max(sizes)}


def restore_history(bundle, destination, branch, head):
    destination.mkdir()
    git(destination, 'init', '--bare')
    git(destination, 'bundle', 'verify', str(bundle))
    # Empty repository: a bundle with external prerequisites cannot pass here.
    git(destination, 'fetch', '--no-tags', str(bundle),
        f'refs/heads/{branch}:refs/heads/restored')
    require(git(destination, 'rev-parse', 'restored').decode().strip() == head, 'Restored tip mismatch')
    git(destination, 'fsck', '--full')
    return tree(destination, 'restored')


def record(data):
    return {'bytes': len(data), 'sha256': digest(data)}


def verify_package(archive):
    archive = Path(archive).resolve()
    with zipfile.ZipFile(archive) as z:
        entries = z.infolist()
        safe_names([i.filename for i in entries])
        require(all(not i.is_dir()
                    and stat.S_IFMT(i.external_attr >> 16) in {0, stat.S_IFREG}
                    and not (i.flag_bits & 1) and i.file_size <= MAX_FILE for i in entries),
                'Unsafe/oversized/encrypted ZIP entry')
        require(sum(i.file_size for i in entries) <= MAX_TOTAL, 'Archive too large')
        require(z.getinfo(MANIFEST).file_size <= 2 * 1024 * 1024, 'Manifest too large')
        manifest = json.loads(z.read(MANIFEST))
        require(type(manifest['version']) is int and manifest['version'] == 1
                and manifest['release_ready'] is False, 'Invalid development manifest')
        sources, extra = manifest['source_files'], manifest['handoff_files']
        require(not (sources.keys() & extra.keys()), 'Overlapping file roles')
        require(set(z.namelist()) == set(sources) | set(extra) | {MANIFEST}, 'ZIP file-set mismatch')
        safe_names(list(sources))
        for name in sources:
            source_path(name)
        require(REQUIRED <= sources.keys() and BUNDLE in extra and GUIDE in extra, 'Incomplete project')
        for name in extra:
            require(name in {BUNDLE, GUIDE} or
                    (name.startswith('handoff/evidence/') and not sensitive(name) and
                     Path(name).suffix in {'.json', '.log', '.py', '.dart', '.ps1'}), 'Unapproved handoff file')
        for name, expected in {**sources, **extra}.items():
            require(record(z.read(name)) == expected, 'Byte/hash mismatch: ' + name)
        require(digest(z.read(SPEC)) == SPEC_SHA, 'Original specification changed')
        head, branch = manifest['source_head'], manifest['branch']
        require(re.fullmatch(r'[0-9a-f]{40}', head) is not None, 'Invalid commit')
        require(isinstance(branch, str) and
                re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_./-]*', branch) is not None,
                'Unsupported branch name for handoff instructions')
        with tempfile.TemporaryDirectory(prefix='.basair-verify-', dir=archive.parent) as tmp:
            temp = Path(tmp)
            bundle = temp / 'history.bundle'
            bundle.write_bytes(z.read(BUNDLE))
            restored = restore_history(bundle, temp / 'restore.git', branch, head)
            require(set(restored) == set(sources), 'Restored source set mismatch')
            for name in sources:
                require(git(temp / 'restore.git', 'show', 'restored:' + name) == z.read(name),
                        'Restored source bytes mismatch: ' + name)
            history = audit_history(temp / 'restore.git', 'restored')
        require(z.testzip() is None, 'ZIP CRC failure')
    return {'source_head': head, 'source_file_count': len(sources), 'full_history_commits': history['commits'],
            'self_contained_history_restored': True, 'all_source_bytes_match_git': True,
            'zip_crc_ok': True, 'archive_sha256': digest(archive.read_bytes()), 'release_ready': False}


def create_package(root, archive, evidence=()):
    root, archive = Path(root).resolve(), Path(archive).resolve()
    require(archive.is_relative_to(root / 'Releases') and archive.parent.is_dir()
            and archive.suffix == '.zip',
            'Output must be a ZIP under the existing project Releases directory')
    require(not archive.exists(), 'Refusing to overwrite an existing handoff')
    require(Path(git(root, 'rev-parse', '--show-toplevel').decode().strip()).resolve() == root, 'Wrong project root')
    require(git(root, 'status', '--porcelain', '--untracked-files=normal') == b'', 'Commit source changes first')
    require(git(root, 'rev-parse', '--is-shallow-repository').strip() == b'false', 'Shallow history forbidden')
    head = git(root, 'rev-parse', 'HEAD').decode().strip()
    branch = git(root, 'symbolic-ref', '--short', 'HEAD').decode().strip()
    ref = 'refs/heads/' + branch
    names = tree(root, head)
    audit_history(root, ref)
    source = {name: git(root, 'show', head + ':' + name) for name in names}
    require(digest(source[SPEC]) == SPEC_SHA, 'Original specification changed')
    extra = {}
    for path in evidence:
        path = Path(path).absolute()
        require(path.is_relative_to(root / 'build') and not path.is_symlink()
                and path.resolve().is_relative_to(root / 'build'), 'Evidence must be a regular local build record')
        require(path.is_file() and path.stat().st_size <= 4 * 1024 * 1024, 'Oversized/missing evidence')
        name = 'handoff/evidence/' + path.name
        require(not sensitive(name) and 'baseline' not in name.lower()
                and path.suffix in {'.json', '.log', '.py', '.dart', '.ps1'}, 'Unapproved evidence')
        require(name not in extra, 'Duplicate evidence name')
        extra[name] = path.read_bytes()
    guide = ('هذه حزمة مصدر بصائر كاملة وفق commit المرفق، وليست EXE أو بناء Windows معتمدًا.\n'
             'المصدر والأصول وسكربتات Windows والاختبارات في جذر الحزمة.\n'
             'للتطوير: Flutter/Dart وأدوات C++ المناسبة على Windows؛ وللتاريخ/التحقق Git وPython3.10+.\n'
             'Python أداة حزم/تحقق اختيارية للمطور وليست متطلب تشغيل جديدًا لتطبيق بصائر.\n'
             'راجع README_ابدأ_هنا.md وSETUP_WINDOWS.bat ثم BUILD_WINDOWS.bat.\n'
             'SDK وأوزان النماذج والمحركات الخارجية وقاعدة المستخدم والاعتمادات غير مضمنة.\n'
             'bootstrap.sqlite.gz أصل تهيئة متتبع وليس قاعدة المستخدم.\n'
             'للتحقق: python tools/package_development_project.py verify PATH_TO_THIS_ZIP\n'
             'لاستعادة تاريخ Git الكامل دون مستودع سابق، من مجلد جديد:\n'
             f'git clone --branch {branch} handoff/project_history.bundle Basair_Restored\n'
             'لا يلزم استعمال Git للعمل على المصدر المستخرج مباشرة.\n'
             'لم يرفع هذا الملف إلى GitHub؛ الرفع يحتاج مستودعًا وحسابًا مخولين ومراجعة الصلاحيات.\n'
             'ملف .github/workflows قد يحتاج Workflows: write؛ لا تحذف workflow لتجاوز رفض الصلاحية.\n')
    extra[GUIDE] = guide.encode('utf-8')
    with tempfile.TemporaryDirectory(prefix='.basair-package-', dir=archive.parent) as tmp:
        temp = Path(tmp)
        bundle = temp / 'history.bundle'
        git(root, 'bundle', 'create', str(bundle), ref)
        extra[BUNDLE] = bundle.read_bytes()
        manifest = {'version': 1, 'source_head': head, 'branch': branch,
                    'release_ready': False, 'kind': 'complete-development-source-not-Windows-release',
                    'source_files': {n: record(b) for n, b in source.items()},
                    'handoff_files': {n: record(b) for n, b in extra.items()}}
        staged = temp / 'project.zip'
        with zipfile.ZipFile(staged, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as z:
            for name, data in {**source, **extra}.items():
                z.writestr(name, data)
            z.writestr(MANIFEST, json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
        report = verify_package(staged)
        require(git(root, 'rev-parse', 'HEAD').decode().strip() == head and
                git(root, 'status', '--porcelain', '--untracked-files=normal') == b'', 'Source changed during packaging')
        require(not archive.exists(), 'Output appeared during packaging')
        staged.replace(archive)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)
    make = sub.add_parser('create')
    make.add_argument('archive', type=Path)
    make.add_argument('--root', type=Path, default=Path.cwd())
    make.add_argument('--evidence', type=Path, action='append', default=[])
    verify = sub.add_parser('verify')
    verify.add_argument('archive', type=Path)
    args = parser.parse_args()
    report = create_package(args.root, args.archive, args.evidence) if args.action == 'create' else verify_package(args.archive)
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
