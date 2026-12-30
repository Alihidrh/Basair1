"""Guided commissioning of Basair roles on the existing Windows Algomary 2.2 server.
Default is read-only. Never downloads a model, stops/starts a service, installs a
trust root or sends library text. Prepare and activate are separate confirmations.
"""
from __future__ import annotations
import argparse
import ctypes
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import ssl
import subprocess
import sys
from types import SimpleNamespace

sys.dont_write_bytecode = True
DEFAULT_ROOT = Path(r'C:\AI-Server')
PREFIX = 'BasairRoleStage-'
# Exact accepted 2.2 server helper sources; a different version needs a new
# audited setup package, never a guessed compatibility override.
HELPER_HASHES = {
    'basair_role_service.py':'0e71fdc0fc6f866043d42c8cd3f3d59e7b2bf530787c239446164258acc55284',
    'basair_role_runtime.py':'f3e760a20ba0cda5a238fb7ca104423871e56342068c9ba006470584c1ae184e',
    'probe_roles.py':'fce4a79b77de46082925fa567f204475c9c5cc60ed3278757689ff7f5b215741',
    'owner_tls.py':'3ad31b7583278ce95d7b153492466a7707dcecb484007a541b3c793eb718adaf',
    'hybrid_guard.py':'76eb0dfd60a8e33b209573e86605372b53527f26874c5b21272221b78195ddac',
    'gguf_context.py':'41d2ce3dff6b666dbb183168be7b3b100287682702bec03ad52b422bd6555798',
}
ROLE_FILES = tuple(HELPER_HASHES)
LIVE_DIRS = ('BasairRoles', 'OwnerTLS')
STAGED_FILES = (
    'Config/BasairRoles/chat-probe.json',
    'Config/BasairRoles/embedding-probe.json',
    'Config/BasairRoles/embedding-golden.json',
    'Config/OwnerTLS/settings.json',
    'Config/OwnerTLS/certificate-chain.pem',
    'Config/OwnerTLS/private-key.pem',
)
class Blocked(RuntimeError):
    pass

def require(ok, message):
    if not ok:
        raise Blocked(message)

def setting(path):
    if not path.exists():
        return None
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 8192,
            'Configuration path is invalid')
    d = json.loads(path.read_text(encoding='utf-8-sig'))
    require(isinstance(d, dict), 'Configuration is malformed')
    return d

def json_write(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2, allow_nan=False),
                    encoding='utf-8')

def digest(path):
    with path.open('rb') as source:
        h = hashlib.sha256()
        for block in iter(lambda: source.read(1024*1024), b''):
            h.update(block)
        return h.hexdigest()

def state(root):
    c = root / 'Config'
    d = root / 'DirectGateway'
    roles = c / 'BasairRoles'
    tls = c / 'OwnerTLS'
    r = setting(roles/'settings.json') or {}
    t = setting(tls/'settings.json') or {}
    g = setting(c/'gateway-direct.json') or {}
    return {
        'installed_role_files': {name:(d/name).is_file() for name in ROLE_FILES},
        'accepted_source_hashes': {name:(d/name).is_file() and (d/name).stat().st_size<=1024*1024 and not (d/name).is_symlink() and digest(d/name)==expected
            for name,expected in HELPER_HASHES.items()},
        'roles_enabled': r.get('enabled') is True,
        'separate_role_hash_configured': bool(re.fullmatch('[a-f0-9]{64}', str(r.get('token_sha256','')))),
        'chat_receipt_present': (roles/'chat-probe.json').is_file(),
        'embedding_receipt_present': (roles/'embedding-probe.json').is_file(),
        'independent_golden_present': (roles/'embedding-golden.json').is_file(),
        'tls_enabled': t.get('enabled') is True,
        'server_certificate_present': (tls/'certificate-chain.pem').is_file(),
        'reserve_ram_gib': g.get('reserve_ram_gib'),
        'changed': False,
    }

def local_modules(root):
    require(os.name == 'nt', 'Use this package on the Windows AI server only')
    d = root/'DirectGateway'
    require(all((d/name).is_file() for name in ROLE_FILES), 'Server role support is missing; install verified 2.2 role package first')
    require(all((d/name).stat().st_size<=1024*1024 and not (d/name).is_symlink() and digest(d/name)==expected
                for name,expected in HELPER_HASHES.items()), 'Server role helper source differs from accepted 2.2; no helper executed')
    sys.path.insert(0, str(d))
    import probe_roles, owner_tls, basair_role_runtime, basair_role_service
    for module in (probe_roles, owner_tls, basair_role_runtime, basair_role_service):
        require(Path(module.__file__).resolve().parent == d.resolve(), 'Wrong installed helper loaded')
    spec = importlib.util.spec_from_file_location('basair_commission_local',Path(__file__).with_name('commission_chat.py'))
    require(spec is not None and spec.loader is not None, 'Bundled Jais commissioning helper is absent')
    commission = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(commission)
    return probe_roles, owner_tls, basair_role_runtime, basair_role_service, commission

def ensure_admin():
    require(os.name == 'nt' and ctypes.windll.shell32.IsUserAnAdmin(),
            'Open PowerShell as Administrator for explicitly authorized preparation/activation')

def immutable_private_stage(root, tls):
    # Only the newly created folder is assigned an ACL. Existing server folders,
    # permissions, trusted stores and service configuration are untouched.
    stage = root/'Config'/(PREFIX+secrets.token_hex(8))
    stage.mkdir()
    r = subprocess.run(['icacls.exe', str(stage), '/inheritance:r', '/grant:r',
        '*S-1-5-18:(OI)(CI)F','*S-1-5-32-544:(OI)(CI)F'],
        capture_output=True, timeout=30)
    require(r.returncode == 0, 'Could not secure new private staging folder; no certificate copied')
    tls.check_acl([(stage, True)])
    (stage/'Config'/'BasairRoles').mkdir(parents=True)
    (stage/'Config'/'OwnerTLS').mkdir()
    return stage

def owner_only(root, tls):
    tls.inspect_path(root, True)
    tls.inspect_path(root/'Config', True)
    tls.check_acl([(root,False),(root/'Config',False)])
    accounts = setting(root/'Config'/'Accounts'/'settings.json')
    require(not (accounts and accounts.get('enabled') is True), 'Account mode is not commissioned for Basair roles')

def verify_tls_input(cert_dir, host, trust, tls):
    host = tls.valid_host(host)
    require(trust in ('system','local-ca'), 'Select system or local-ca trust')
    cert = cert_dir/'certificate-chain.pem'
    key = cert_dir/'private-key.pem'
    ca = cert_dir/'trusted-ca.pem'
    tls.inspect_path(cert_dir, True)
    tls.bounded(cert, 1024*1024)
    tls.bounded(key, 512*1024)
    rows=[(cert_dir,False),(cert,False),(key,True)]
    if trust == 'local-ca':
        tls.bounded(ca, 1024*1024)
        rows.append((ca,False))
    tls.check_acl(rows)
    try:
        server=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        server.minimum_version=ssl.TLSVersion.TLSv1_2
        server.load_cert_chain(str(cert),str(key),password=lambda:b'')
        client=ssl.create_default_context(cafile=str(ca) if trust=='local-ca' else None)
        client.minimum_version=ssl.TLSVersion.TLSv1_2
        client.hostname_checks_common_name=False
        require(client.verify_mode==ssl.CERT_REQUIRED and client.check_hostname,'TLS verification must be enabled')
        tls.verify_in_memory(server,client,host)
    except (OSError, ssl.SSLError, tls.OwnerTLSError) as exc:
        raise Blocked('Certificate/key pair, CA trust, expiry or exact SAN did not verify; no configuration changed') from exc
    return host, cert, key, ca if trust == 'local-ca' else None

def verify_disabled_targets(root, tls):
    for name in LIVE_DIRS:
        d = root/'Config'/name
        if d.exists():
            tls.inspect_path(d, True)
            old = setting(d/'settings.json')
            require(old is None or old=={'version':1,'enabled':False},
                    f'{name} has existing active or custom settings. Preserve them and request a separate migration.')

def server_context(root, stage, probe):
    from direct_catalog import read_registry
    cfg=probe.read_config(root/'Config'/'gateway-direct.json')
    kit=probe.read_config(root/'Config'/'kit.json')
    return SimpleNamespace(root=stage,cfg=cfg,kitcfg=kit,
        profiles=lambda:{item['id']:item for item in read_registry(root)},accounts=None)

def staged_manifest(stage):
    names=list(STAGED_FILES)
    if (stage/'Config'/'OwnerTLS'/'trusted-ca.pem').exists():
        names.append('Config/OwnerTLS/trusted-ca.pem')
    return {name:digest(stage/name) for name in names}

def verify_stage(root, stage, probe, tls, runtime, *, manifest=True):
    tls.inspect_path(stage, True)
    require(stage.parent == root/'Config' and stage.name.startswith(PREFIX),
            'Choose the stage generated by this tool in the current server Config directory')
    for path in (stage/'Config',stage/'Config'/'OwnerTLS',stage/'Config'/'BasairRoles'):
        tls.inspect_path(path,True)
    require((stage/'Config'/'BasairRoles'/'settings.json').exists() is False,
            'Unexpected staged role settings; no token should be staged before activation')
    if manifest:
        file=stage/'SHA256.json'
        tls.bounded(file,8192)
        require(setting(file)==staged_manifest(stage), 'Staged artifacts changed; repeat verified preparation')
    context,info=tls.owner_tls_context(stage)
    require(context is not None and info.get('certificate_verified') is True,
            'Staged certificate not verified')
    g=server_context(root,stage,probe)
    backend=runtime.NativeBackend(g)
    # Use the installed production verifier, not a second permissive validator.
    chat=backend._read_spec('chat',None)
    embed=backend._read_spec('embedding',None)
    require(chat.golden is None and embed.golden is not None,
            'Independent embedding reference did not verify')
    return info,chat.identity,embed.identity

def prompt_path(label):
    val=input(label+': ').strip().strip('"')
    require(bool(val), 'Required input not supplied; nothing changed')
    return Path(val).absolute()

def prepare(root):
    ensure_admin()
    probe,tls,runtime,service,commission=local_modules(root)
    owner_only(root,tls)
    verify_disabled_targets(root,tls)
    golden=prompt_path('Independent embedding-golden.json exported by LOCAL Basair on its desktop (not this gateway)')
    tls.bounded(golden,128*1024)
    probe.golden_reference(golden)
    require(input('Type BASAIR-DESKTOP to confirm independent native Basair provenance (never gateway-generated): ').strip()=='BASAIR-DESKTOP',
            'Independent reference was not confirmed')
    cert_dir=prompt_path('Folder of owner-approved certificate-chain.pem, private-key.pem and trusted-ca.pem (if local CA)')
    host=input('Exact approved HTTPS hostname/IP from certificate SAN: ').strip()
    trust=input('Certificate trust type [system/local-ca]: ').strip()
    host,cert,key,ca=verify_tls_input(cert_dir,host,trust,tls)
    print('HTTPS SAN/chain/key verified in memory. Existing listener configuration unchanged.')
    print('Certificate chain file SHA256:',digest(cert))
    if ca is not None:
        print('Public CA PEM file SHA256 (verify independently before trusting on client):',digest(ca))
    current=probe.inventory(root)
    require(current.get('embedding_exact_candidate') is True,'Existing pinned Qwen3 embedding is not present/verified')
    chat_check=commission.check(root,False)
    require(chat_check.get('weights_exact_candidate') is True,'Existing registered Jais weight not verified')
    print('Pinned Jais/Qwen weight inventory verified. Real synthetic probes require an APPROVED maintenance window and stopped gateway.')
    require(input('Only after owner-approved maintenance and MANUALLY stopping Direct Gateway, type COMMISSION: ').strip()=='COMMISSION',
            'Maintenance not authorized; no configuration changed')
    probe.no_concurrent(current)
    print('Running synthetic Jais and Qwen probes; do not start the gateway during them...')
    chat=commission.check(root,True)
    embedding=probe.run(root,'embedding',reference=golden)
    # Reports are generated by the real installed guarded native helpers.
    require(chat.get('synthetic_generation_verified') is True,'Jais synthetic proof not generated')
    require(embedding.get('roles',[{}])[0].get('golden_reference',{}).get('compared') is True,
            'Server did not compare independent golden reference')
    probe.no_concurrent(current)
    stage=immutable_private_stage(root,tls)
    print('Private stage:',stage,'— contains private certificate key, never share this folder')
    r=stage/'Config'/'BasairRoles'
    t=stage/'Config'/'OwnerTLS'
    json_write(r/'chat-probe.json',chat)
    json_write(r/'embedding-probe.json',embedding)
    shutil.copyfile(golden,r/'embedding-golden.json')
    shutil.copyfile(cert,t/'certificate-chain.pem')
    shutil.copyfile(key,t/'private-key.pem')
    if ca is not None:
        shutil.copyfile(ca,t/'trusted-ca.pem')
    json_write(t/'settings.json',{'version':1,'enabled':True,'expected_host':host,'trust':trust})
    json_write(stage/'SHA256.json',staged_manifest(stage))
    # Service account may differ from the interactive Administrator; make the
    # staging owner the Administrators group, not a personal Windows identity.
    proc=subprocess.run(['icacls.exe',str(stage),'/setowner','*S-1-5-32-544','/T'],
                        capture_output=True,timeout=30)
    require(proc.returncode==0,'Could not confirm private staging ownership; do not activate')
    info,_,_=verify_stage(root,stage,probe,tls,runtime)
    print(json.dumps({'stage':str(stage),'host':info['expected_host'],'staged_verified':True,
        'gateway_config_changed':False,'gateway_not_started_or_stopped_by_tool':True},ensure_ascii=False,indent=2))
    print('Do NOT restart until your chosen maintenance decision. Existing HTTP remains configured. Activation is separate and requires client trust preparation.')

def activate(root, stage):
    ensure_admin()
    probe,tls,runtime,service,_=local_modules(root)
    owner_only(root,tls)
    verify_disabled_targets(root,tls)
    stage=stage.absolute()
    info,_,_=verify_stage(root,stage,probe,tls,runtime)
    # Do not change the existing listener without a distinct explicit decision.
    print('WARNING: Existing owner gateway 18110 switches to HTTPS at the next manual start. No parallel listener is created by this server version.')
    print('All direct clients must trust the approved certificate and switch to https://'+info['expected_host']+':18110; the owner gateway key will not change.')
    require(input('When clients have approved trust and the owner has approved the stopped maintenance transition, type ENABLE HTTPS AND BASAIR: ').strip()=='ENABLE HTTPS AND BASAIR',
            'Activation not authorized; existing HTTP settings unchanged')
    probe.no_concurrent(probe.inventory(root))
    # Revalidate after the interactive confirmation; no auto-stop or restart.
    verify_disabled_targets(root,tls)
    verify_stage(root,stage,probe,tls,runtime)
    token='basair-role-'+secrets.token_hex(32)
    role_settings=stage/'Config'/'BasairRoles'/'settings.json'
    json_write(role_settings,{'version':1,'enabled':True,'token_sha256':hashlib.sha256(token.encode()).hexdigest(),'roles':['chat','embedding']})
    cfg=root/'Config'
    backups={}
    moved=[]
    try:
        # Both directories are prepared on the same volume. While the verified
        # gateway is stopped, preserve previous disabled folders by renaming.
        for name in LIVE_DIRS:
            target=cfg/name
            if target.exists():
                backup=cfg/(name+'-before-'+secrets.token_hex(6))
                target.rename(backup)
                backups[name]=backup
        for name in LIVE_DIRS:
            (stage/'Config'/name).rename(cfg/name)
            moved.append(name)
        ctx,live_info=tls.owner_tls_context(root)
        require(ctx is not None and live_info.get('certificate_verified') is True,'Live TLS validation failed')
        g=server_context(root,root,probe)
        # Existing owner key is used only in memory by the production policy
        # checker to prove the new role token is separate. Never print it.
        g.key=(cfg/'gateway-api-key.txt').read_text(encoding='utf-8-sig').strip()
        policy=service.read_policy(g)
        backend=runtime.NativeBackend(g)
        backend._read_spec('chat',policy)
        backend._read_spec('embedding',policy)
        probe.no_concurrent(probe.inventory(root))
    except Exception:
        unresolved=[]
        for name in reversed(moved):
            try:
                (cfg/name).rename(stage/'Config'/name)
            except OSError:
                unresolved.append(name)
        for name,backup in backups.items():
            try:
                backup.rename(cfg/name)
            except OSError:
                unresolved.append(name)
        if role_settings.exists():
            try:
                role_settings.unlink() # Only the newly created, uninstalled role settings.
            except OSError:
                unresolved.append('staged settings')
        if unresolved:
            raise Blocked('Activation failed and rollback could not be fully confirmed for '+', '.join(unresolved)+'; DO NOT start gateway; preserved backups require administrator review')
        raise Blocked('Activation validation failed; original server folders restored where present; gateway remains stopped')
    print('Verified configuration installed while gateway remains stopped. Backups:',[p.name for p in backups.values()])
    print('NEW BASAIR ROLE TOKEN (local console only; do not paste in logs/chat):')
    print(token)
    print('Save the token in your own trusted environment. Start the gateway MANUALLY only when ready; in Basair use verified HTTPS endpoint + this role token.')

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root',type=Path,default=DEFAULT_ROOT)
    parser.add_argument('--mode',choices=['inspect','prepare','activate'],default='inspect')
    parser.add_argument('--stage',type=Path)
    args=parser.parse_args()
    root=args.root.absolute()
    try:
        if args.mode=='inspect':
            print(json.dumps(state(root),ensure_ascii=False,indent=2))
        elif args.mode=='prepare':
            prepare(root)
        else:
            require(args.stage is not None,'Use --stage with the path printed by verified preparation')
            activate(root,args.stage)
        return 0
    except (Blocked,OSError,ValueError,RuntimeError,TypeError,KeyError,ssl.SSLError,subprocess.SubprocessError) as e:
        # Known generic messages only. Never emit arbitrary paths, secret files,
        # certificate key material, traces, model output or credential values.
        code=getattr(e,'code',None)
        if isinstance(e,Blocked):
            detail=str(e)
        elif isinstance(code,str) and re.fullmatch('[a-z0-9_]+',code):
            detail=code
        elif type(e).__name__=='OwnerTLSError' and re.fullmatch(r'Owner TLS [A-Za-z0-9 ,/._()\-]{1,180}',str(e)):
            detail=str(e) # Exact installed helper's generic ACL/path/verification diagnosis.
        else:
            detail=type(e).__name__
        print('STOP: '+detail,file=sys.stderr)
        return 1
if __name__=='__main__':
    raise SystemExit(main())
