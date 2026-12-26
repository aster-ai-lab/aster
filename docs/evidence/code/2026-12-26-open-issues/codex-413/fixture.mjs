// By default forward all host inputs and fixture events unchanged. The
// stock test reserves thread-1 for image approval. Prime it with a thread
// allocation only, so the first user turn reaches the #413 branch, thread-2.
import {spawn} from "node:child_process";
import {createInterface} from "node:readline";
import {appendFileSync} from "node:fs";
import assert from "node:assert/strict";
const [fixture, trace, ...args] = process.argv.slice(2);
const englishControl=args[0]==="--english-control";
if(englishControl)args.shift();
assert.equal(args[0],"app-server");
const child=spawn(fixture,args,{stdio:["pipe","pipe","pipe"]});
const priming="fixture-allocate-empty-thread";
let pending=false, allocated=false;
const log=v=>appendFileSync(trace,JSON.stringify(v)+"\n");
child.stderr.on("data",s=>log({error:String(s)}));
child.on("exit",code=>process.exit(code??1));
createInterface({input:child.stdout}).on("line",line=>{
  const msg=JSON.parse(line);
  if (msg.id===priming) {
    assert.equal(msg.result.thread.id,"thread-1");
    allocated=true;
    log({event:"allocated-empty-thread"});
    return;
  }
  // Control trial replaces only the final synthetic answer after compaction.
  if(englishControl && msg.method==="item/completed" && msg.params.turnId==="followup" && msg.params.item.id==="final"){
    assert.equal(msg.params.item.type,"agentMessage");
    assert.equal(msg.params.item.text,"共 12 项。");
    msg.params.item.text="There are 12 entries.";
    line=JSON.stringify(msg);
  }
  if(msg.method==="item/completed")log({event:"item", item:msg.params.item});
  if(msg.method==="turn/completed")log({event:"turn", id:msg.params.turn.id});
  process.stdout.write(line+"\n");
});
const incoming=createInterface({input:process.stdin});
incoming.on("line",line=>{
  const msg=JSON.parse(line);
  if (msg.method==="thread/start" && !pending) {
    pending=true;
    child.stdin.write(JSON.stringify({id:priming,method:"thread/start",params:{cwd:msg.params.cwd}})+"\n");
  }
  if(msg.method==="turn/start")assert(allocated);
  log({method:msg.method,...(["thread/start","turn/start"].includes(msg.method)?{params:msg.params}:{})});
  child.stdin.write(line+"\n");
});
incoming.on("close",()=>child.stdin.end());
