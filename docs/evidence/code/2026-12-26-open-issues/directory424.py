"""Strict K ACP directory verification with scripted local model and real shell."""
import argparse, hashlib, json, os, shlex, shutil, subprocess, sys, tempfile, threading, time
from pathlib import Path
from http.server import BaseHTTPRequestHandler, HTTPServer

REPO=next(p for p in Path(__file__).resolve().parents if (p/'scripts/kact/session_contracts.py').is_file())
sys.path.insert(0,str(REPO/'scripts/kact'))
from session_contracts import Peer
from tool_contracts import send

class Scenario(BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_POST(self):
        assert self.path=='/v1/chat/completions'
        req=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        delta,finish={'content':'[]'},'stop'
        if req.get('stream') and req.get('tools'):
            i=self.server.index
            self.server.index+=1
            assert any(t['function']['name']=='bash' for t in req['tools'])
            if i<len(self.server.commands):
                delta=dict(role='assistant',tool_calls=[dict(index=0,id=f'bash_{i}',type='function',
                  function=dict(name='bash',arguments=json.dumps(dict(command=self.server.commands[i]))))])
                finish='tool_calls'
            else:
                if self.server.case=='stale' and i==len(self.server.commands):
                    # An external change between the check and final turn.
                    (self.server.work/'output/checked').write_bytes(b'evil')
                delta=dict(content='FINISHED')
        usage=dict(prompt_tokens=64,completion_tokens=16,total_tokens=80)
        if req.get('stream'):
            choices=[dict(index=0,delta=delta),dict(index=0,delta={},finish_reason=finish)]
            body=''.join('data: '+json.dumps(dict(choices=[c]))+'\n\n' for c in choices)
            body+='data: '+json.dumps(dict(choices=[],usage=usage))+'\n\ndata: [DONE]\n\n'
        else:
            body=json.dumps(dict(id='mock',object='chat.completion',usage=usage,
                 choices=[dict(index=0,finish_reason='stop',message=dict(role='assistant',content='[]'))]))
        self.send_response(200)
        self.send_header('Content-Type','text/event-stream' if req.get('stream') else 'application/json')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body.encode())

def trial(base, binary, case, commands, count):
    with tempfile.TemporaryDirectory(dir=base,prefix='trial-') as tmp:
        root=Path(tmp).resolve()
        work=root/'workspace'
        inputs=work/'inputs'
        inputs.mkdir(parents=True)
        for n in range(count):
            (inputs/f'{n}.txt').write_bytes(b'index\n')
        if case not in ('mkdir','file_below_new_directory','directory_only'):
            (work/'output').mkdir()
            (work/'output').chmod(0o700)
            (work/'output/checked').write_bytes(b'kept')
        before=(work/'output').stat().st_mtime_ns if case=='cleanup' else None
        env=dict(PATH='/usr/bin:/bin',HOME=str(root),GIT_CEILING_DIRECTORIES=str(root))
        assert subprocess.run(['git','rev-parse','--is-inside-work-tree'],env=env,cwd=work,capture_output=True).returncode!=0
        launcher=root/'isolated'
        launcher.write_text('#!/bin/sh\nexport GIT_CEILING_DIRECTORIES='+shlex.quote(str(root))+
            ' TMPDIR="$HOME" PATH=/usr/bin:/bin\nexec '+shlex.quote(str(binary))+' "$@"\n')
        launcher.chmod(0o700)
        with HTTPServer(('127.0.0.1',0),Scenario) as server:
            server.commands=commands
            server.index=0
            server.work=work
            server.case=case
            worker=threading.Thread(target=server.serve_forever,daemon=True)
            worker.start()
            try:
                overlay=root/'loopback.acl'
                overlay.write_text('providers "unused" { api_key="synthetic" base_url="http://127.0.0.1:%d/v1" models "disabled" {} }\nmemory {llm_extraction=false}\n'%server.server_port)
                with Peer(launcher,root,flags=['--config-overlay',overlay]) as peer:
                    session=peer.rpc('session/new',dict(cwd=str(work),mcpServers=[],_meta=dict(asterHost=dict(completionPolicy='contract_enforced'))))
                    sid=session['result']['sessionId']
                    peer.request+=1
                    send(peer,dict(method='session/prompt',id=peer.request,params=dict(sessionId=sid,
                        prompt=[dict(type='text',text='Run the prescribed local check and report the result.')])) )
                    starts,ends,permissions=[],[],[]
                    while True:
                        msg=peer.messages.get(timeout=40)
                        assert msg is not None
                        if msg.get('method')=='session/request_permission':
                            tool=msg['params']['toolCall']
                            assert tool['title'].lower()=='bash' and tool['rawInput'] in [dict(command=c) for c in commands],tool
                            permissions.append(tool['rawInput']['command'])
                            send(peer,dict(id=msg['id'],result={'outcome':dict(outcome='selected',optionId='allow-once')}))
                            continue
                        if msg.get('method')=='session/update':
                            ev=msg['params']['update']
                            if ev.get('sessionUpdate')=='tool_call': starts.append(ev.get('rawInput'))
                            if ev.get('sessionUpdate')=='tool_call_update' and ev.get('status') in ('completed','failed'): ends.append(ev.get('status'))
                            continue
                        if msg.get('id')==peer.request:
                            break
            finally:
                server.shutdown()
                worker.join(2)
        logs=list((work/'.aster').rglob('*.jsonl'))
        facts=[json.loads(line) for log in logs for line in log.read_text().splitlines() if line.strip()]
        tools=[f['payload'] for f in facts if f.get('type')=='tool.result']
        assert len(logs)==1 and len(tools)==len(commands) and server.index==len(commands)+1
        assert starts==[dict(command=cmd) for cmd in commands],starts
        assert len(ends)==len(commands)
        expected_exit=[0]*len(commands)
        if case=='failed':
            expected_exit[-1]=1
        effects=[]
        for tool,cmd,code in zip(tools,commands,expected_exit,strict=True):
            receipt=tool['receipt']
            assert receipt['exit_code']==code,receipt
            assert receipt['outcome']==('succeeded' if code==0 else 'failed')
            data=json.loads(receipt['output'])
            assert not data['observation_incomplete']
            assert data['metadata']['verification_shell_command']==cmd
            assert receipt['effects']['completeness']=='complete'
            effects.append(receipt['effects']['changes'])
        assert str(work) not in json.dumps(effects)
        output=work/'output'
        assert output.is_dir() and not (output/'temp').exists()
        assert len(list(inputs.iterdir()))==count
        if case=='cleanup':
            assert (output/'checked').read_bytes()==b'kept'
            assert output.stat().st_mtime_ns!=before
            assert effects==[[],[]]
        elif case=='mkdir':
            assert effects[1]==[] and len(effects[0])==1
            row=effects[0][0]
            assert row['path']=='output' and row['before']['kind']=='missing'
            assert row['after']['kind']=='directory' and 'content_digest' not in row['after']
        elif case in ('changed_directory','stale'):
            assert len(effects[0])==1 and effects[0][0]['after']['kind']=='directory' and effects[1]==[]
            assert (output/'checked').read_bytes()==(b'evil' if case=='stale' else b'kept')
        elif case in ('file_below_new_directory','directory_only'):
            assert sorted(change['path'] for change in effects[0])==['output','output/checked']
            assert effects[1]==[]
        else:
            assert any(effects)
        completed=[fact['payload'] for fact in facts if fact['type']=='turn.complete']
        if 'error' in msg:
            error=msg['error']
            assert not completed and error['code']==-32603
            assert error['data']['error_kind']=='completion_gate'
            assert 'workspace mutation' in error['data']['message']
            terminal='rejected'
        else:
            assert msg['result']['stopReason']=='end_turn' and len(completed)==1
            assert completed[0]['forced_stop'] is None
            terminal=completed[0]['terminal']
            if terminal=='verified':
                assert len(completed[0]['effect_digest'])==64
        return dict(case=case,input_files=count,non_git=True,policy='contract_enforced',
                    commands=commands,exit_codes=expected_exit,status=ends,permissions=permissions,
                    provider_turns=server.index,effects=effects,terminal=terminal,
                    completion=msg.get('error',{}).get('data',{}).get('message',terminal))

cases=[
    ('cleanup',['printf tmp > output/temp && rm output/temp','test -f output/checked'],'narrative'),
    ('mkdir',['mkdir output','test -d output'],'verified'),
    ('changed_directory',['chmod 750 output','test -f output/checked'],'verified'),
    ('file_below_new_directory',['mkdir output && printf kept > output/checked','test -f output/checked'],'verified'),
    ('directory_only',['mkdir output && printf kept > output/checked','test -d output'],'rejected'),
    ('ordinary_file',['printf replacement > output/checked','test -f output/checked'],'verified'),
    ('unverified',['chmod 750 output'],'rejected'),
    ('failed',['chmod 750 output','test -f output/missing'],'rejected'),
    ('write_then_check',['chmod 750 output && test -d output'],'rejected'),
    ('stale',['chmod 750 output','test -f output/checked'],'rejected'),
]

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

if __name__=='__main__':
    opts=argparse.ArgumentParser()
    opts.add_argument('binary',type=Path)
    opts.add_argument('out',type=Path)
    opts.add_argument('--cases',nargs='+',choices=[c for c,_,_ in cases])
    args=opts.parse_args()
    binary=args.binary.resolve(strict=True)
    original=digest(binary)
    base=args.out.resolve()
    base.mkdir(parents=True)
    isolated=base/'bin/aster-acp'
    isolated.parent.mkdir()
    shutil.copy2(binary,isolated)
    shutil.copytree(binary.parent/'embedding',isolated.parent/'embedding')
    assert digest(isolated)==original
    rows=[]
    for case,commands,expected in cases:
        if args.cases and case not in args.cases: continue
        start=time.monotonic()
        row=trial(base,isolated,case,commands,5000)
        row.update(seconds=round(time.monotonic()-start,3),expected=expected,ok=row['terminal']==expected)
        rows.append(row)
        (base/(case+'.json')).write_text(json.dumps(row,indent=2)+'\n')
        print(case,row['terminal'],expected,row['ok'],row['seconds'],flush=True)
    assert digest(binary)==original==digest(isolated)
    failures=[row['case'] for row in rows if not row['ok']]
    result=dict(sha256=original,script=digest(Path(__file__)),cases=len(rows),failures=failures,rows=rows)
    (base/'result.json').write_text(json.dumps(result,indent=2)+'\n')
    print('Unexpected outcomes:',failures)
    sys.exit(bool(failures))
