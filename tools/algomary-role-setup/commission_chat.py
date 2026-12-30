"""Check-only Jais identity by default; explicit stopped synthetic commissioning.

Use on the Windows server only after a scheduled maintenance approval. Never
starts/stops the production gateway; never reads its API key or a library.
Outputs a receipt to stdout only after a real native synthetic test.
"""
from __future__ import annotations
import argparse,contextlib,json,os,sys
from pathlib import Path
from types import SimpleNamespace

# Same accepted registry/runtime helpers on the server, loaded read-only.
DEFAULT=Path(r'C:\AI-Server')

def check(root,commission=False):
    sys.path.append(str(root/'DirectGateway'))
    import probe_roles as probe
    from hybrid_guard import native_selftest
    from direct_catalog import read_registry
    from basair_role_service import WEIGHTS,CTX,RoleError,demand,count_tokens,completion_result
    from basair_role_runtime import (Spec,CHAT_FIXTURE,CHAT_MESSAGES,NativeBackend,registered_chat,engine_files,
                                    memory_budget,open_native)
    cfg=probe.read_config(root/'Config/gateway-direct.json');kit=probe.read_config(root/'Config/kit.json')
    reserve=cfg.get('reserve_ram_gib');demand(type(reserve) in (int,float) and reserve>=32,503,'role_reserved_ram_unavailable')
    g=SimpleNamespace(cfg=cfg,kitcfg=kit,profiles=lambda:{x['id']:x for x in read_registry(root)})
    weights=registered_chat(g)
    exe=Path(kit['Llama']);kitpath=Path(kit['Kit']);engines=tuple(engine_files(exe,kitpath))
    identities={p.name:probe.digest(p) for p in engines}
    NativeBackend._verify_hashes('chat',weights,engines,identities)
    info={'engine_path':str(exe),'engine_identity':identities,'reserve_gib':reserve,'backend_port':cfg['backend_port']}
    if not commission:
        return {'version':1,'mode':'inventory only','role':'chat','weights_exact_candidate':True,'weights_sha256':WEIGHTS['chat'][0],
                'weights_bytes':WEIGHTS['chat'][1],'engine_identity':identities,'live_capability_verified':False,
                'service_changed':False,'configuration_changed':False,'downloads_started':False}
    demand(os.name=='nt',503,'role_windows_acceptance_required')
    probe.verify_helpers()
    with probe.one_probe(root):
        probe.no_concurrent(info)
        with contextlib.ExitStack() as locked:
            for p in (*engines,weights):locked.enter_context(probe.lock_read(p))
            NativeBackend._verify_hashes('chat',weights,engines,identities)
            guard=native_selftest(reserve)
            caps=probe.help_caps(probe.help_output(info,'--help'))
            spec=Spec('chat',weights,exe,engines,identities,caps,'commissioning')
            required=memory_budget(WEIGHTS['chat'][1],reserve)
            with open_native(spec,reserve,required,cfg['backend_port']) as session:
                watch=probe.ConcurrencyWatch(info,session.proc,session.port);watch.start()
                try:
                    watch.check()
                    tokens=count_tokens(session,'chat',prompt=CHAT_MESSAGES)
                    demand(0<tokens<CTX-64,503,'role_chat_tokenizer_unverified')
                    repeated=count_tokens(session,'chat',prompt=CHAT_MESSAGES)
                    demand(repeated==tokens,503,'role_chat_tokenizer_unverified')
                    result=completion_result(session.call('/v1/chat/completions',{'model':'local-chat','messages':CHAT_MESSAGES,
                                      'max_tokens':64,'temperature':.1,'top_p':.8,'stream':False,'cache_prompt':False}))
                    demand(isinstance(result['text'],str) and result['text'].strip(),503,'role_chat_generation_unverified')
                    session.proc._sample();watch.check()
                    metrics={'peak_commit_gib':session.proc.peak_commit_gib,'min_available_gib':session.proc.min_available_gib}
                    demand(metrics['peak_commit_gib']<=16 and metrics['min_available_gib']>=reserve+8,503,'role_native_receipt_unverified')
                finally:watch.close()
            probe.no_concurrent(info)
            return {'version':1,'role':'chat','fixture_id':CHAT_FIXTURE,'model_sha256':WEIGHTS['chat'][0],'model_bytes':WEIGHTS['chat'][1],
                    'actual_context':CTX,'alias':'local-chat','engine_identity':identities,'engine_capabilities':caps,
                    'native_guard':guard,'template_tokenizer_verified':True,'synthetic_prompt_tokens':tokens,
                    'synthetic_generation_verified':True,'commit_cap_gib':16,'reserve_gib':reserve,**metrics,
                    'gateway_remains_stopped':True,'user_data_accessed':False,'configuration_changed':False,'downloads_started':False}

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--root',type=Path,default=DEFAULT);p.add_argument('--commission',action='store_true')
    a=p.parse_args()
    try:print(json.dumps(check(a.root,a.commission),ensure_ascii=False,indent=2))
    except Exception as exc:
        # Only known generic error code; never raw backend output or paths.
        from basair_role_service import RoleError
        print('STOP: '+(exc.code if isinstance(exc,RoleError) else 'role_commissioning_unverified'),file=sys.stderr);raise SystemExit(1) from None
