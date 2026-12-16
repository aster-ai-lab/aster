
const {spawn}=require('node:child_process'),fs=require('node:fs'),os=require('node:os'),path=require('node:path'),assert=require('node:assert/strict'),{once}=require('node:events'),{createInterface}=require('node:readline');
(async()=>{
const home=fs.mkdtempSync(path.join(os.tmpdir(),"Desktop 测试 "));
const bin=path.join(home,'测试 Aster.app','Contents','MacOS')
fs.mkdirSync(bin,{recursive:true})
const exe=path.join(bin,'Aster')
const bundled=path.join(bin,'aster-acp')
fs.copyFileSync(process.argv[3],exe)
fs.copyFileSync(process.argv[2],bundled)
const env={LOCAL_TEST:'synthetic',HOME:home,TMPDIR:home,PATH:'/usr/bin:/bin',LANG:'en_US.UTF-8'}
const fixtures=JSON.parse(fs.readFileSync("fixtures.json","utf8"))
let workspace
const requests=[]
const http=require("node:http")
const server=http.createServer((req,res)=>{
 let data=""
 req.on("data",chunk=>data+=chunk).on("end",()=>{
 const body=JSON.parse(data||"{}")
 if(!body.stream){res.setHeader("Content-Type","application/json");res.end(JSON.stringify({id:"fixture",object:"chat.completion",created:123,model:body.model,choices:[{index:0,message:{role:"assistant",content:"A test"},finish_reason:"stop"}]}));return}
 requests.push([req.url,body.model,JSON.stringify(body).includes('test-message-')])

 const reply="reply-"+requests.length+"\n\n"+Object.keys(fixtures).map(k=>"["+k+"]("+k+")").join(" · ")
 const scratch=path.join(home,'.aster/client/scratch')
 const dir=fs.readdirSync(scratch).find(x=>x.includes("test-message-1"))
 workspace=path.join(scratch,dir)
 for(const name of Object.keys(fixtures)) fs.copyFileSync(name,path.join(workspace,name))
 res.setHeader("Content-Type","text/event-stream")
 const chunks=req.url.includes("responses")?
 [{type:"response.created",response:{id:"r1",status:"in_progress"}},
 {type:"response.output_text.delta",delta:reply},{type:"response.completed",response:{id:"r1",status:"completed",usage:{input_tokens:11,output_tokens:3}}}]:
 [{id:"cmpl1",object:"chat.completion.chunk",created:123,model:body.model,choices:[{index:0,delta:{role:"assistant",content:reply},finish_reason:null}]},{id:"cmpl1",object:"chat.completion.chunk",created:123,model:body.model,choices:[{index:0,delta:{},finish_reason:"stop"}]}]
 res.write("data: "+JSON.stringify(chunks[0])+"\n\n")
 setTimeout(()=>res.end(chunks.slice(1).concat([{id:"cmpl1",object:"chat.completion.chunk",created:123,model:body.model,choices:[],usage:{prompt_tokens:1234,completion_tokens:20,total_tokens:1254}}]).map(c=>"data: "+JSON.stringify(c)+"\n\n").join("")+"data: [DONE]\n\n"),500)
 })
})
server.listen(0,'127.0.0.1');await once(server,"listening");server.unref()
const host="http://127.0.0.1:"+server.address().port
const config='default_model = "one/foo"\n'+['one','two'].map(id=>'providers "'+id+'" { protocol = "openai"\n api_key = env("LOCAL_TEST")\n base_url = "'+host+'/'+id+'/v1"\n models "foo" {}\n models "bar" { reasoning = true\n reasoning_control = { mode = "effort", levels = ["low", "high"], default_level = "high" } } }\n').join('');
fs.mkdirSync(path.join(home,'.aster'),{recursive:true});fs.writeFileSync(path.join(home,'.aster/config.acl'),config);
const child=spawn(exe,['serve','--port','0'],{env,cwd:home,stdio:['ignore','pipe','pipe']});
const lines=createInterface({input:child.stdout});const [link]=await once(lines,"line");const base=new URL(link);

const gui=spawn(path.resolve('AXAster'),[],{stdio:['pipe','pipe','inherit']})
gui.stdout.pipe(process.stdout)
const jump=route=>gui.stdin.write(new URL('/'+route+'?theme=dark'+base.hash,base).href+'\n')
jump('new')
createInterface({input:process.stdin}).on('line',line=>{if(line==='repair'||line==='replace'){
 const repair=line==='repair'
 fs.copyFileSync(repair?'report.docx':'updated.docx',path.join(workspace,repair?'broken.docx':'report.docx'))
 console.log('changed')
 }else gui.stdin.write(line+'\n')})
gui.on('exit',()=>{child.kill();server.close();fs.rmSync(home,{recursive:true,force:true,maxRetries:5});process.exit()})
})()
