// Private worker protocol. Only QuickJS values cross the JS API. The
// supervisor treats every frame as untrusted, owns permissions and timeouts,
// and can reap the worker even if a synchronous script never yields.
namespace programs;
import std;
import json;
import os;
import aster_js;
import .value;

// Generate the JavaScript calling convention expected by PTC scripts.
// No native callbacks, module loader, paths, environment or credentials are
// exposed to the VM. Arguments and results travel as data via JS_NewStringLen.
fn adapter() -> const u8[:] {
    return """
(() => {
  "use strict";
  const parse=JSON.parse, encode=JSON.stringify, requests=[];
  let finish, outstanding, run;
  const tool=(name,args={})=>new Promise(resolve=>{
    const body=encode({kind:"tool",name:String(name),args:args??{}});
    requests.push({body,resolve});
  });
  const tools=Object.freeze(new Proxy({}, {
    get(_,k){if(typeof k==="string" && k!=="then") return a=>tool(k,a)},
    has(_,k){return typeof k==="string"}
  }));
  const read=(p,opts={})=>{
    const spec=typeof p==="string"?{file_path:p}:(p?.file_path?p:p?.args);
    if(typeof spec?.file_path!=="string") throw new TypeError("ctx.read expects a path or {file_path}");
    return tool("read",{...opts,...spec});
  };
  const search=mode=>async(query,opts={})=>{
    const args={...opts,query};
    if(mode) args.mode=mode;
    if("glob" in args){args.include=args.glob;delete args.glob}
    if("-i" in args){args.case_sensitive=!args["-i"];delete args["-i"]}
    return (await tool("search",args)).output;
  };
  const bash=async(spec)=>{
    const args=typeof spec==="string"?{command:spec}:spec;
    if(typeof args?.command!=="string") throw new TypeError("ctx.bash expects command");
    const result=await tool("bash",args);
    const {output,exitCode}=result;
    if(exitCode!==0) throw Object.assign(new Error(output||"bash failed"),{name:"BashExitError",output,exitCode,result});
    return Object.assign(String(output),{output,exitCode,result});
  };
  const ctx=Object.freeze({tool,tools,read,bash,verify:bash,
    async readFile(...args){const r=await read(...args);return r.text??r.output},
    search:search(),grep:search("grep"),bm25:search("bm25"),glob:search("glob"),
    ls:async(path=".")=>(await tool("ls",{path})).output,
    webSearch:args=>tool("web_search",args),git:args=>tool("git",args)
  });
  for(const key of ["eval","Function","Worker","fetch","WebSocket"])
    Object.defineProperty(globalThis,key,{value:undefined,configurable:false,writable:false});
  for(const fn of [function(){},async function(){},function*(){},async function*(){}])
    Object.defineProperty(Object.getPrototypeOf(fn),"constructor",{value:undefined,configurable:false,writable:false});
  return function pump(data){
    if(typeof data==="function") {run=data;return}
    if(data!==undefined){
      const value=parse(data);
      if(outstanding){const r=outstanding;outstanding=null;r.resolve(value);return}
      Promise.resolve().then(()=>run(ctx,value))
        .then(result=>{finish=encode({kind:"done",result:result??null})})
        .catch(err=>{finish=encode({kind:"error",error:String(err)})});
      return;
    }
    if(finish!==undefined) return finish;
    if(!requests.length) return encode({kind:"error",error:"JavaScript promise did not settle"});
    outstanding=requests.shift();
    return outstanding.body;
  };
})()
""";
}

fn worker_loop(request: json::Node?, error: u8[>..]&) -> bool {
    let source = value::text(request, "source");
    if source.len == 0 || source.len > 196608 { error.append("Invalid script size"); return false; }
    let rt = js::create();
    if rt == 0 { return false; }
    defer js::destroy(rt);
    js::limit_heap(rt, 67108864);
    js::limit_stack(rt, 524288);
    js::allow_blocking(rt, false);
    let ctx = js::create_context(rt);
    if ctx == 0 { return false; }
    defer js::destroy_context(ctx);
    let driver = js::compile(ctx, adapter(), error);
    if driver.tag == 6 { return false; }
    defer js::release(ctx, driver);
    let program = str("(()=>{\"use strict\";\n", source, "\nreturn run;\n})()");
    let runner = js::compile(ctx, program, error);
    if runner.tag == 6 { return false; }
    defer js::release(ctx, runner);
    let attached = js::call(ctx, driver, js::Value { data: 0, tag: 3 }, 1, runner);
    if attached.tag == 6 { js::report(ctx, error); return false; }
    js::release(ctx, attached);
    if !js::send(ctx, driver, value::encode(json::member(request, "inputs")), error) { return false; }
    loop {
        if !js::drain(rt, error) { return false; }
        var msg: u8[>..] = [];
        if !js::poll(ctx, driver, msg, error) { return false; }
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let frame, err = json::parse(msg, nodes, decoded);
        if err.len > 0 || !value::is_object(frame) { return false; }
        let kind = value::text(frame, "kind");
        if kind != "tool" && kind != "done" && kind != "error" { return false; }
        print(value::encode(frame)[..]);
        flush_stdout();
        if kind != "tool" { return true; }
        var reply: u8[>..] = [];
        if !read_line(reply) || !js::send(ctx, driver, reply, error) { return false; }
    }
}

fn worker() {
    var line: u8[>..] = [];
    if !read_line(line) || line.len > 8388608 { return; }
    var nodes: json::Node[>..] = [];
    var bytes: u8[>..] = [];
    let request, issue = json::parse(line, nodes, bytes);
    var error: u8[>..] = [];
    if issue.len != 0 || !worker_loop(request, error) {
        if error.len == 0 { error.append("Invalid program request or engine failure"); }
        print("{\"kind\":\"error\",\"error\":", value::quoted(error)[..], "}");
        flush_stdout();
    }
}
