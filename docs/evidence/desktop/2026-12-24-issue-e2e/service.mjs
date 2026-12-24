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
const home = realpathSync(mkdtempSync(join(tmpdir(),"desktop-e2e-")));
const cwd = join(home,"project 甲");
mkdirSync(cwd);
mkdirSync(join(home,".aster"));
const env = {PATH:dirname(acp)+":/usr/bin:/bin", HOME:home, TMPDIR:home,
  ASTER_HOME:join(home,".aster/client"), ASTER_STATE_HOME:join(home,".state"), ASTER_LOG_DIR:join(home,"logs")};
const useCodex = Boolean(process.argv[4]);
const calls = [];
const received=Promise.withResolvers(), release=Promise.withResolvers();
let relay;
if(useCodex){
  const codex=join(home,".codex");
  mkdirSync(codex);
  env.CODEX_HOME=codex;
  env.PATH=dirname(process.argv[4])+":"+env.PATH;

  relay=createServer(async(req,res)=>{
   let body="";
   for await(const chunk of req)body+=chunk;
   if(!req.url.endsWith("/responses")){res.writeHead(404);res.end();return;}
   const data=JSON.parse(body);

   calls.push(data.input);
   const id="r_"+calls.length;
   const answer=calls.length===3?"共十二项。":calls.length===4?"English summary with 12 entries.":"保留数字 12。";
   const tool=calls.length<=2;
   const item=tool?{type:"function_call",id:"fc_"+id,name:"exec_command",call_id:"call_"+id,
      arguments:JSON.stringify({cmd:"echo English-output-"+calls.length}),status:"completed"}:{id:"msg_"+id,type:"message",role:"assistant",status:"completed",content:[{type:"output_text",text:answer,annotations:[]}]};
   res.writeHead(200,{"Content-Type":"text/event-stream"});
   for(const event of [
    {type:"response.created",response:{id,status:"in_progress",output:[]}},
    {type:"response.output_item.added",output_index:0,item:tool?{...item,status:"in_progress",arguments:""}:{...item,status:"in_progress",content:[]}},
    tool?{type:"response.function_call_arguments.delta",output_index:0,item_id:item.id,delta:item.arguments}:{type:"response.output_text.delta",output_index:0,content_index:0,item_id:item.id,delta:answer},
    {type:"response.output_item.done",output_index:0,item},
    {type:"response.completed",response:{id,status:"completed",output:[item]}}
   ]) res.write("event: "+event.type+"\ndata: "+JSON.stringify(event)+"\n\n");
   res.end();
  });
  relay.listen(0,"127.0.0.1");
  await once(relay,"listening");
  writeFileSync(join(codex,"config.toml"),`
  model = "gpt-5.4"
  model_provider = "localtest"
  [model_providers.localtest]
  name = "localtest"
  base_url = "http://127.0.0.1:${relay.address().port}/v1"
  wire_api = "responses"
  requires_openai_auth = false
  [projects."${cwd}"]
  trust_level = "trusted"
  `);
} else {
  const fixture = join(home,"fixture");
  mkdirSync(fixture);
  writeFileSync(join(fixture,"cli-config.json"),JSON.stringify({authInfo:{email:"test@example.com",authId:"fixture",userId:"fixture"}}));
  writeFileSync(join(fixture,"token"),"synthetic-only");
  writeFileSync(join(fixture,"models"),"Available models\n\nauto - Auto (current, default)\n");
  Object.assign(env,{ASTER_CURSOR_HOME:fixture,ASTER_CURSOR_TOKEN_FILE:join(fixture,"token"),
    ASTER_CURSOR_MODELS_FILE:join(fixture,"models")});


  relay = createServer(async (req,res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    const data = JSON.parse(body);
    if (data.stream) calls.push(JSON.stringify(data.messages));
    if(calls.length===1){received.resolve();await release.promise;}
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
}
let proc, ws, seq=0;
const pending=new Map();
const timer=setTimeout(()=>{proc?.kill();rmSync(home,{recursive:true,force:true});process.exit(1)},150000);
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
  const info=(await rpc("agents.list",{})).agents.find(a=>a.id===(useCodex?"codex":"aster"));
  assert.ok(info?.installed,"Missing ACP");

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
    const {thread,items,queue,queuePaused}=await rpc("threads.open",{threadId});
    if(!useCodex && queuePaused && queue.length){
      assert.equal(queue[0].content[0].text,"queued-002");
      console.log("Explicitly resuming a paused queue");
      await rpc("threads.updateQueue",{threadId,action:{type:"pause",paused:false}});
    }
    const ends=items.filter(item=>item.type==="turn_end");
    if(thread.status==="idle" && ends.length>=count)return ends;
    if(thread.status==="error")throw Error("Turn failed");
    await pause(200);
  }
  throw Error("Completion timed out");
}
try{
  await boot();
  if(useCodex){
  const {thread:{id:threadId}}=await rpc("threads.start",{agentId:"codex",cwd,content:content("请用中文回答。"),options:{}});
    await completed(threadId,1);
    await rpc("threads.send",{threadId,content:content("/compact")});
    await completed(threadId,2);
    console.log("compaction requests",calls.length);
    await rpc("threads.send",{threadId,content:content("继续，保留数字。")});
    await completed(threadId,3);
    const {items}=await rpc("threads.open",{threadId});
    assert.equal(calls.length,5);
    assert.ok(JSON.stringify(calls[4]).includes("English summary with 12 entries."));
    for(let i=1;i<=2;i++)assert.ok(calls[i].some(m=>m.type==="function_call_output" && JSON.stringify(m.output).includes("English-output-"+i)));
    for(const [i,text] of ["请用中文回答。","继续，保留数字。"].entries()){
      const input=calls[i*4].filter(m=>m.role==="user").at(-1);
      assert.equal(input.content.at(-1).text,text);
    }
    assert.ok(items.some(m=>m.text==="保留数字 12。"));
    console.log("PASS real Codex server");
  } else {
  assert.equal(await hasImport(),true);
    const {thread:{id:threadId}}=await rpc("threads.start",{agentId:"aster",cwd,content:content("first-001"),options:{}});
    await received.promise;
    await rpc("threads.send",{threadId,content:content("queued-002")});
    const before=await rpc("threads.open",{threadId});
    assert.equal(before.queue.length,1);
    assert.equal(before.queue[0].content[0].text,"queued-002");
    await rpc("settings.update",{patch:{agents:{aster:{enabled:true,extraArgs:["--deny-account-imports"]}}}});
    assert.equal(await hasImport(),false);
    assert.equal(calls.length,1);
    const retired=await rpc("threads.open",{threadId});
    assert.equal(retired.queuePaused,true);
    assert.equal(retired.queue.length,1);
    assert.equal(retired.commands.length,0);
    release.resolve();
    const ends=await completed(threadId,2);
    assert.deepEqual(ends.map(e=>e.stopReason),["cancelled","end_turn"]);
    assert.equal(calls.length,2);
    assert.ok(calls[1].includes("queued-002"));
    assert.equal((await rpc("threads.open",{threadId})).queue.length,0);
    await stop();
    await boot();
    assert.equal(await hasImport(),false);
    console.log("PASS revocation, queue delivered once and restart");
  }
}finally{
  release.resolve();
  await stop();
  clearTimeout(timer);
  relay.close();
  rmSync(home,{recursive:true,force:true});
}
