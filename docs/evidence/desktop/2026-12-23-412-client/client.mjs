import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {once} from "node:events";
import {mkdtempSync, mkdirSync, writeFileSync, rmSync, realpathSync} from "node:fs";
import {tmpdir} from "node:os";
import {join, resolve, dirname} from "node:path";
import {createServer} from "node:http";
import {createInterface} from "node:readline";
import {setTimeout as pause} from "node:timers/promises";

const client = resolve(process.argv[2]);
const acp = realpathSync(process.argv[3]);
const home = realpathSync(mkdtempSync(join(tmpdir(),"fork-")));
const cwd = join(home,"project 甲");
mkdirSync(cwd);
mkdirSync(join(home,".aster"));
const env = {PATH:dirname(acp)+":/usr/bin:/bin", HOME:home, TMPDIR:home,
  ASTER_HOME:join(home,".aster/client"), ASTER_STATE_HOME:join(home,".state"), ASTER_LOG_DIR:join(home,"logs")};
const fixture = join(home,"fixture");
mkdirSync(fixture);
writeFileSync(join(fixture,"cli-config.json"),JSON.stringify({authInfo:{email:"test@example.com",authId:"fixture",userId:"fixture"}}));
writeFileSync(join(fixture,"token"),"synthetic-only");
writeFileSync(join(fixture,"models"),"Available models\n\nauto - Auto (current, default)\n");
Object.assign(env,{ASTER_CURSOR_HOME:fixture,ASTER_CURSOR_TOKEN_FILE:join(fixture,"token"),
  ASTER_CURSOR_MODELS_FILE:join(fixture,"models")});
const calls = [];
const relay = createServer(async (req,res) => {
  let body = "";
  for await (const chunk of req) body += chunk;
  const data = JSON.parse(body);
  if (data.stream) calls.push(JSON.stringify(data.messages));
  const events = [{role:"assistant",content:"test-response"},{}].map((delta,i) =>
    "data: "+JSON.stringify({id:"fixture",object:"chat.completion.chunk",created:1,model:data.model,
      choices:[{index:0,delta,finish_reason:i?"stop":null}]})+"\n\n").join("");
  res.writeHead(200,{"Content-Type":"text/event-stream"});
  res.end(events+"data: [DONE]\n\n");
});
relay.listen(0,"127.0.0.1");
await once(relay,"listening");
writeFileSync(join(home,".aster/config.acl"),`
default_model = "mock/previous"
import_accounts = ["cursor"]
project_doc_max_bytes = 0
memory { llm_extraction = false }
providers "mock" {
 protocol = "openai"
 base_url = "http://127.0.0.1:${relay.address().port}/v1"
 api_key = "local-only-fixture"
 models "previous" {}
}
`);
let proc, ws, seq=0;
const pending=new Map();
const timer=setTimeout(()=>{proc?.kill();process.exit(1)},150000);
async function boot() {
  proc=spawn(client,["serve","--port","0"],{env,cwd,stdio:["ignore","pipe","ignore"]});
  const lines=createInterface({input:proc.stdout});
  const [link]=await once(lines,"line");
  const {origin,hash}=new URL(link);
  const token=new URLSearchParams(hash.slice(1)).get("token");
  const auth=await fetch(origin+"/api/auth/local",{method:"POST",headers:{Origin:origin,"Content-Type":"application/json"},body:JSON.stringify({token})});
  assert.equal(auth.status,200);
  const {session}=await auth.json();
  ws=new WebSocket(origin.replace("http:","ws:")+"/api/ws",{headers:{Origin:origin}});
  await once(ws,"open");
  ws.onmessage=({data})=>{
    const r=JSON.parse(data);
    if(pending.has(r.id)){pending.get(r.id)(r); pending.delete(r.id)}
  };
  await rpc("app.hello",{clientName:"fixture",protocolVersion:1,session});
  const info=(await rpc("agents.list",{})).agents.find(a=>a.id==="aster");
  assert.ok(info?.installed,"Missing ACP");
  assert.equal(info.capabilities.fork.atTurn,true,"No fork capability");
}
async function rpc(method,params) {
  const id=++seq;
  const answer=new Promise(ok=>pending.set(id,ok));
  ws.send(JSON.stringify({method,id,params}));
  const {result,error}=await answer;
  if(error) throw new Error(method+" "+error.code+" "+error.message);
  return result;
}
async function stop(){
  ws?.close();
  if(proc && proc.exitCode===null && !proc.signalCode) {
    const exit=once(proc,"exit");
    proc.kill("SIGINT");
    await exit;
  }
}
async function hasImport(){
  const {options}=await rpc("agents.options",{agentId:"aster",cwd,prepare:true});
  const model=options.find(o=>o.category==="model");
  const configured=model.choices.find(c=>c.value==="mock/previous");
  assert.equal(configured.credentialSource,"configured");
  assert.equal(configured.serviceHost,"127.0.0.1");
  const imported=model.choices.find(c=>c.value.startsWith("cursor/"));
  if(imported){
    assert.equal(imported.credentialSource,"cursor");
    assert.equal(imported.serviceHost,"api2.cursor.sh");
  }
  return Boolean(imported);
}
const content=text=>[{type:"text",text}];
async function completed(threadId,count){
  for(let i=0;i<160;i++){
    const {thread,items}=await rpc("threads.open",{threadId});
    const ends=items.filter(item=>item.type==="turn_end");
    if(thread.status==="idle" && ends.length>=count)return ends;
    if(thread.status==="error")throw Error("Turn failed");
    await pause(200);
  }
  throw Error("Completion timed out");
}
try{
  await boot();
  assert.equal(await hasImport(),true);
  const {thread:{id:threadId}}=await rpc("threads.start",{agentId:"aster",cwd,content:content("first-001"),options:{}});
  const [{turnId}]=await completed(threadId,1);
  assert.ok(turnId);
  const extraArgs=["--deny-account-imports"];
  await rpc("settings.update",{patch:{agents:{aster:{enabled:true,extraArgs}}}});
  assert.equal(await hasImport(),false);
  await rpc("threads.send",{threadId,content:content("second-002")});
  await completed(threadId,2);
  const ids=[];
  for(const title of ["Branch A","Branch B"]){
    const {thread}=await rpc("threads.fork",{threadId,turnId});
    assert.equal(thread.forkParentId,threadId);
    assert.equal(thread.forkTurnId,turnId);
    ids.push(thread.id);
    await rpc("threads.send",{threadId:thread.id,content:content(title)});
    await completed(thread.id,1);
    assert.ok(calls.at(-1).includes("first-001") && calls.at(-1).includes(title));
    assert.ok(!calls.at(-1).includes("second-002"));
    if(title==="Branch B")assert.ok(!calls.at(-1).includes("Branch A"));
    await rpc("threads.update",{threadId:thread.id,title});
  }
  assert.equal(new Set([threadId,...ids]).size,3);
  await rpc("threads.update",{threadId:ids[0],archived:true});
  await stop();
  console.log("Two independent prefixes, rename and archive passed");
  await boot();
  assert.equal(await hasImport(),false);
  const list=()=>rpc("threads.list",{forkParentId:threadId,includeArchived:true});
  let rows=(await list()).threads;
  for(let i=0;i<40 && rows.length<2;i++){await pause(250);rows=(await list()).threads}
  assert.equal(rows.length,2);
  for(const [i,id] of ids.entries()){
    const row=rows.find(t=>t.id===id);
    assert.equal(row.title,["Branch A","Branch B"][i]);
    assert.equal(row.archived,i===0);
    assert.equal(row.forkTurnId,turnId);
  }
  const ends=await completed(threadId,2);
  assert.equal(ends[0].turnId,turnId);
  console.log("Restart, original boundary, branch grouping and archive passed");
}finally{
  await stop();
  clearTimeout(timer);
  relay.close();
  rmSync(home,{recursive:true,force:true});
}
