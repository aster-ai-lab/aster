// node run.mjs [desktop|work]
// Uses pre-built aster-client and its own unchanged fake_app_server binary.
// All subprocesses run in a disposable HOME with no inherited credentials.
import assert from "node:assert/strict";
import {spawn,execFileSync} from "node:child_process";
import {once} from "node:events";
import {existsSync,mkdtempSync,mkdirSync,writeFileSync,rmSync,readFileSync,readdirSync} from "node:fs";
import {join,resolve} from "node:path";
import {createInterface} from "node:readline";
import {setTimeout as pause} from "node:timers/promises";
import {createHash} from "node:crypto";
const base=import.meta.dirname;
let repo=base;
while (!existsSync(join(repo,"apps/desktop/crates/aster-agent-codex"))) {
  assert.notEqual(repo,resolve(repo,".."),"Run the script from within an Aster checkout");
  repo=resolve(repo,"..");
}
const sha256=file=>createHash("sha256").update(readFileSync(file)).digest("hex");
const quote=txt=>"'"+txt.replaceAll("'","'\\''")+"'";
for (const app of process.argv.length>2?process.argv.slice(2):["desktop","work"]) {
  assert(["desktop","work"].includes(app));
  const build=join(repo,"apps",app,"target/debug");
  const host=join(build,"aster-client");
  const fixtures=readdirSync(join(build,"deps")).filter(f=>/^fake_app_server-[a-f0-9]+$/.test(f));
  assert.equal(fixtures.length,1,"Expected one compiled fake_app_server");
  const fixture=join(build,"deps",fixtures[0]);
  const home=mkdtempSync(join(base,app+"-home-"));
  const project=join(home,"工程 甲");
  const bin=join(home,"bin"), codex=join(bin,"codex"),trace=join(home,"trace.jsonl");
  const env={PATH:bin+":/usr/bin:/bin",HOME:home,TMPDIR:home,CODEX_HOME:join(home,".codex"),
    ASTER_HOME:join(home,".aster/client"),ASTER_STATE_HOME:join(home,".state"),ASTER_LOG_DIR:join(home,"logs")};
  for(const dir of [project,env.CODEX_HOME,bin,env.ASTER_HOME])mkdirSync(dir,{recursive:true});
  let proc,ws;
  const traceLines=()=>readFileSync(trace,"utf8").trim().split("\n").map(s=>JSON.parse(s));
  const timeout=ms=>AbortSignal.timeout(ms);
  try {
    // Also exercise all assertions in the compiled adapter fixture directly.
    execFileSync(fixture,[],{cwd:project,env,timeout:30000,stdio:["ignore","ignore","pipe"]});
    writeFileSync(codex,"#!/bin/sh\nexec "+[process.execPath,join(base,"fixture.mjs"),fixture,trace].map(quote).join(" ")+' "$@"\n',{mode:0o700});
    writeFileSync(trace,"");
    proc=spawn(host,["serve","--port","0"],{env,cwd:project,stdio:["ignore","pipe","ignore"]});
    const [link]=await once(createInterface({input:proc.stdout}),"line",{signal:timeout(10000)});
    const {origin,hash,hostname}=new URL(link);
    assert(["localhost","127.0.0.1","[::1]"].includes(hostname));
    const token=new URLSearchParams(hash.slice(1)).get("token");
    const auth=await fetch(origin+"/api/auth/local",{method:"POST",headers:{Origin:origin,"Content-Type":"application/json"},body:JSON.stringify({token}),signal:timeout(5000)});
    assert.equal(auth.status,200);
    const {session}=await auth.json();
    ws=new WebSocket(origin.replace("http:","ws:")+"/api/ws",{headers:{Origin:origin}});
    await once(ws,"open",{signal:timeout(5000)});
    const pending=new Map();
    let seq=0;
    ws.onmessage=({data})=>{
      const reply=JSON.parse(data);
      pending.get(reply.id)?.(reply);
    };
    async function rpc(method,params){
      const id=++seq;
      const {promise,resolve,reject}=Promise.withResolvers();
      const timer=setTimeout(()=>reject(Error(method+" timeout")),10000);
      pending.set(id,resolve);
      ws.send(JSON.stringify({id,method,params}));
      try {
        const {result,error}=await promise;
        if(error)throw Error(method+" "+error.message);
        return result;
      }finally{
        clearTimeout(timer);pending.delete(id);
      }
    }
    await rpc("app.hello",{clientName:"fixture",protocolVersion:1,session});
    const info=(await rpc("agents.list",{})).agents.find(a=>a.id==="codex");
    assert(info?.installed);
    assert.equal(info.path,codex,"Expected isolated fixture");
    const prompts=["请用中文汇总。","请继续，保留数字。"];
    const content=text=>[{type:"text",text}];
    const {thread:{id:threadId}}=await rpc("threads.start",{agentId:"codex",cwd:project,content:content(prompts[0]),options:{}});
    assert.equal(threadId,"codex:thread-2");
    async function completed(turnId) {
      for(let i=0;i<100;i++){
        const {thread,items}=await rpc("threads.open",{threadId});
        if(thread.status==="idle" && items.some(it=>it.type==="turn_end" && it.turnId===turnId))return items;
        await pause(50);
      }
      throw Error("No turn end "+turnId);
    }
    await completed("turn-other");
    await rpc("threads.send",{threadId,content:content(prompts[1])});
    const items=await completed("followup");
    const events=traceLines();
    assert(!events.some(e=>e.error));
    const turns=events.filter(e=>e.method==="turn/start").map(e=>e.params);
    assert.deepEqual(turns,prompts.map(text=>({threadId:"thread-2",input:[{type:"text",text,text_elements:[]}]})));
    const outputs=events.filter(e=>e.item?.type==="commandExecution").map(e=>e.item.aggregatedOutput);
    assert.deepEqual(outputs,["English file list","12 entries"]);
    const compact=events.findIndex(e=>e.item?.type==="contextCompaction");
    assert(compact>events.findLastIndex(e=>e.item?.type==="commandExecution") && compact<events.findLastIndex(e=>e.method==="turn/start"));
    const answer="共 12 项。";
    assert.equal(events.filter(e=>e.item?.type==="agentMessage").at(-1).item.text,answer);
    const history=JSON.stringify(items);
    for(const text of [...prompts,...outputs,"Codex compacted the context"])assert(history.includes(text),text);
    assert.equal(items.filter(m=>m.text===answer).length,1);
    assert.deepEqual(items.filter(m=>m.type==="agent_message").map(m=>m.text),[answer]);
    assert.equal(items.filter(m=>m.type==="tool_call").length,2);
    assert.equal(items.filter(m=>m.type==="user_message").length,2);
    assert.deepEqual(events.filter(e=>e.method==="thread/start").map(e=>e.params),[{cwd:project}]);
    const report={app,status:"PASS",adapterSuite:true,realHost:true,fakeAppServer:true,realModel:false,
      hostSha256:sha256(host),fixtureSha256:sha256(fixture),turns,outputs,contextCompaction:true,answer,
      history:items.map(it=>({type:it.type,turnId:it.turnId}))};
    writeFileSync(join(base,app+".json"),JSON.stringify(report,null,2)+"\n");
    console.log(app,"PASS adapter suite, real host, 2 exact Chinese turns, 2 English tool outputs, compaction, Chinese history");
  } catch(error) {
    try { console.error(traceLines()); } catch {}
    throw error;
  } finally {
    ws?.close();
    if(proc && proc.exitCode===null && !proc.signalCode){
      const done=once(proc,"exit",{signal:timeout(5000)});
      proc.kill("SIGINT");
      try {await done;} catch {proc.kill("SIGKILL");}
    }
    rmSync(home,{recursive:true,force:true});
  }
}
