// node run.mjs [desktop|work] [--english-control]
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
const englishControl=process.argv.slice(2).includes("--english-control");
const apps=process.argv.slice(2).filter(a=>a!=="--english-control");
for (const app of apps.length?apps:["desktop","work"]) {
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
  async function boot(){
    proc=spawn(host,["serve","--port","0"],{env,cwd:project,stdio:["ignore","pipe","ignore"]});
    const [link]=await once(createInterface({input:proc.stdout}),"line",{signal:timeout(10000)});
    const {origin,hash,hostname}=new URL(link);
    assert(["localhost","127.0.0.1","[::1]"].includes(hostname));
    const token=new URLSearchParams(hash.slice(1)).get("token");
    const auth=await fetch(origin+"/api/auth/local",{method:"POST",headers:{Origin:origin,"Content-Type":"application/json"},body:JSON.stringify({token}),signal:timeout(5000)});
    assert.equal(auth.status,200);
    const {session}=await auth.json();
    return {origin,session};
  }
  async function connect({origin,session}){
    if(ws?.readyState===WebSocket.OPEN)await disconnect();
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
        if(error)throw Object.assign(Error(method+" "+error.message),{code:error.code});
        return result;
      }finally{
        clearTimeout(timer);pending.delete(id);
      }
    }
    await rpc("app.hello",{clientName:"fixture",protocolVersion:1,session});
    return rpc;
  }
  async function disconnect(){
    const closed=once(ws,"close",{signal:timeout(5000)});
    ws.close();
    await closed;
  }
  try {
    // Also exercise all assertions in the compiled adapter fixture directly.
    execFileSync(fixture,[],{cwd:project,env,timeout:30000,stdio:["ignore","ignore","pipe"]});
    const fixtureArgs=englishControl?["--english-control"]:[];
    writeFileSync(codex,"#!/bin/sh\nexec "+[process.execPath,join(base,"fixture.mjs"),fixture,trace,...fixtureArgs].map(quote).join(" ")+' "$@"\n',{mode:0o700});
    writeFileSync(trace,"");
    const login=await boot();
    let rpc=await connect(login);
    const info=(await rpc("agents.list",{})).agents.find(a=>a.id==="codex");
    assert(info?.installed);
    assert.equal(info.path,codex,"Expected isolated fixture");
    const prompts=["请用中文汇总。","请继续，保留数字。"];
    const content=text=>[{type:"text",text}];
    const start={agentId:"codex",cwd:project,content:content(prompts[0]),options:{},clientMessageId:"start-413"};
    const {thread:{id:threadId}}=await rpc("threads.start",start);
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
    rpc=await connect(login);
    assert.equal((await rpc("threads.start",{...start,recoverOnly:true})).thread.id,threadId);
    const afterCompact=await rpc("threads.open",{threadId});
    assert.deepEqual(afterCompact.items.filter(it=>it.type==="user_message").map(it=>it.content),[start.content]);
    const send={threadId,content:content(prompts[1]),clientMessageId:"send-413"};
    await Promise.all([rpc("threads.send",send),rpc("threads.send",send)]);
    await completed("followup");
    rpc=await connect(login);
    await rpc("threads.send",{...send,content:[],recoverOnly:true});
    await assert.rejects(rpc("threads.send",{...send,clientMessageId:"missing-413",recoverOnly:true}),{code:"delivery_unknown"});
    const items=await completed("followup");
    await disconnect();
    const stopped=once(proc,"exit",{signal:timeout(5000)});
    proc.kill("SIGINT");
    await stopped;
    rpc=await connect(await boot());
    await assert.rejects(rpc("threads.start",{...start,recoverOnly:true}),{code:"delivery_unknown"});
    await assert.rejects(rpc("threads.send",{...send,recoverOnly:true}),{code:"delivery_unknown"});
    const events=traceLines();
    assert(!events.some(e=>e.error));
    const turns=events.filter(e=>e.method==="turn/start").map(e=>e.params);
    assert.deepEqual(turns,prompts.map(text=>({threadId:"thread-2",input:[{type:"text",text,text_elements:[]}]})));
    const outputs=events.filter(e=>e.item?.type==="commandExecution").map(e=>e.item.aggregatedOutput);
    assert.deepEqual(outputs,["English file list","12 entries"]);
    const compact=events.findIndex(e=>e.item?.type==="contextCompaction");
    assert(compact>events.findLastIndex(e=>e.item?.type==="commandExecution") && compact<events.findLastIndex(e=>e.method==="turn/start"));
    const answer=englishControl?"There are 12 entries.":"共 12 项。";
    assert.deepEqual(events.filter(e=>e.item?.type==="agentMessage").map(e=>e.item.text),[answer]);
    const history=JSON.stringify(items);
    for(const text of [...prompts,...outputs,"Codex compacted the context"])assert(history.includes(text),text);
    assert.equal(items.filter(m=>m.text===answer).length,1);
    assert.deepEqual(items.filter(m=>m.type==="agent_message").map(m=>m.text),[answer]);
    assert.equal(items.filter(m=>m.type==="tool_call").length,2);
    assert.deepEqual(items.filter(m=>m.type==="user_message").map(m=>m.content),prompts.map(content));
    assert.deepEqual(events.filter(e=>e.method==="thread/start").map(e=>e.params),[{cwd:project}]);
    const report={app,status:"PASS",adapterSuite:true,realHost:true,fakeAppServer:true,realModel:false,
      englishControl,reconnects:2,duplicateSends:1,acknowledgedRecoveries:2,unknownRecoveries:3,serviceRestarts:1,
      hostSha256:sha256(host),fixtureSha256:sha256(fixture),turns,outputs,contextCompaction:true,answer,
      history:items.map(it=>({type:it.type,turnId:it.turnId}))};
    writeFileSync(join(base,app+(englishControl?"-english-control":"")+".json"),JSON.stringify(report,null,2)+"\n");
    console.log(app,"PASS 2 reconnects, 1 restart, concurrent duplicates deduplicated, 2 exact Chinese turns, 2 English tools, 1 reply",answer);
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
