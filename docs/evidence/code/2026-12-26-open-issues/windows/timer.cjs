const {chromium} = require("./pw");
const fs = require("node:fs");
const path = require("node:path");
const {spawn, execFileSync} = require("node:child_process");
const {once} = require("node:events");
const {createInterface} = require("node:readline");
const assert = require("node:assert/strict");
const [exe,project,prompt,title] = process.argv.slice(2);
const tasks = () => JSON.parse(fs.readFileSync(path.join(process.env.ASTER_HOME, "state.json"))).scheduledTasks ?? {};
const wait = ms => new Promise(resolve => setTimeout(resolve,ms));
const button = (p,name) => p.getByRole("button",{name,exact:true});
const enabled = p => p.getByRole("switch",{name:"Enabled",exact:true});
const active = async (p,expected) => {
    for(let i=0;i<80;i++){
        if(await enabled(p).isChecked()===expected)return;
        await wait(100);
    }
    throw Error("Wrong enabled state");
};
const errors=[];
let browser;
async function host(route,test){
    let page;
    const proc = spawn(exe,["serve","--port","0"],{cwd:project,stdio:["ignore","pipe","pipe"],windowsHide:true});
    const exit = once(proc,"exit");
    proc.stderr.on("data",()=>{});
    try {
        const line = await Promise.race([
            once(createInterface({input:proc.stdout}),"line",{signal:AbortSignal.timeout(30000)}),
            exit.then(([code])=>{throw Error("Host exited "+code)})
        ]);
        const url = new URL(line[0]);
        assert.equal(url.hostname,"127.0.0.1");
        assert(url.hash);
        url.pathname=route;
        url.searchParams.set("lang","en");
        if(route==="/new"){
            url.searchParams.set("agent","aster");
            url.searchParams.set("project",project);
        }
        page=await browser.newPage({viewport:{width:1440,height:940},locale:"en-US",serviceWorkers:"block"});
        await page.route("**/*",r=>new URL(r.request().url()).origin===url.origin?r.continue():r.abort());
        page.on("pageerror",e=>errors.push(e.name));
        page.setDefaultTimeout(35000);
        await page.goto(url.href,{waitUntil:"domcontentloaded"});
        await test(page,proc.pid);
    } catch(error){
        if(page)console.log("State", (await page.locator("body").innerText({timeout:2000})).slice(-350).replaceAll(project,"<project>"));
        throw error;
    } finally{
        if(page)await page.close();
        if(proc.exitCode===null)proc.kill();
        await exit;
    }
}
async function main(){
    browser=await chromium.launch({headless:true,executablePath:"C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",args:["--disable-background-networking","--disable-sync","--no-first-run","--disable-component-update"]});
    console.log("Edge",browser.version());
    let id,source;
    try {
        await host("/new",async (page,pid)=>{
            await page.getByText("gpt").first().waitFor();
            await page.locator("textarea[data-composer]").first().fill(prompt);
            await button(page,"Send").click();
            const review=button(page,"Review scheduled task");
            await review.waitFor();
            await page.getByText("Review and save the draft").first().waitFor();
            const query="Get-CimInstance Win32_Process -Filter 'ParentProcessId="+pid+" AND Name=\u0027\u0027aster-acp.exe\u0027\u0027' | Select-Object -ExpandProperty ExecutablePath";
            const powershell=path.join(process.env.SystemRoot,"System32","WindowsPowerShell","v1.0","powershell.exe");
            const image=execFileSync(powershell,["-NoProfile","-NonInteractive","-Command",query],{encoding:"utf8",timeout:15000}).trim();
            assert.equal(image.toLowerCase(),path.resolve("aster-acp.exe").toLowerCase());
            assert.equal(Object.keys(tasks()).length,0);
            await review.click();
            const dialog=page.getByRole("dialog");
            assert.equal(await dialog.getByLabel("Cron expression",{exact:true}).inputValue(),"10 * * * *");
            await button(dialog,"Cancel").click();
            assert.equal(Object.keys(tasks()).length,0);
            await review.click();
            const before=Date.now();
            await button(dialog,"Save").click();
            await page.getByRole("heading",{name:title,exact:true}).waitFor();
            const duration=Date.now()-before;
            console.log("Save to visible ms",duration);
            assert(duration<3000);
            await page.getByText("Created from chat",{exact:true}).waitFor();
            await page.getByText("Next run").first().waitFor();
            const saved=tasks();
            assert.equal(Object.keys(saved).length,1);
            id=Object.keys(saved)[0];
            source=saved[id].draftSource;
            assert(source[0].startsWith("aster:") && source[1]);
            assert.equal(saved[id].title,title);
            assert.equal(saved[id].prompt,"Drink water.");
            assert(saved[id].nextRun>Date.now());
            await enabled(page).click();
            await active(page,false);
            assert(tasks()[id].paused);
            console.log("PASS native ACP, draft, cancel, save, pause");
        });
        await host("/tasks",async page=>{
            await button(page,title).click();
            await active(page,false);
            await page.getByText("Created from chat",{exact:true}).waitFor();
            await button(page,"Edit").click();
            const dialog=page.getByRole("dialog");
            await dialog.getByLabel("Name",{exact:true}).fill("Revised water break");
            await dialog.getByLabel("Cron expression",{exact:true}).fill("* * * * *");
            await button(dialog,"Save").click();
            await page.getByRole("heading",{name:"Revised water break",exact:true}).waitFor();
            assert.deepEqual(tasks()[id].draftSource,source);
            assert(tasks()[id].paused);
            assert.equal(tasks()[id].expression,"* * * * *");
            await enabled(page).click();
            await active(page,true);
            const due=tasks()[id].nextRun;
            assert(due>Date.now());
            console.log("PASS persisted, listed, edited, resumed");
            for(let i=0;i<360 && !tasks()[id].runs?.length;i++) await wait(250);
            const current=tasks()[id];
            assert.equal(current.runs.length,1);
            const run=current.runs[0];
            assert(!run.manual && run.threadId && !current.failed);
            assert(due<=run.at && run.at<current.nextRun);
            console.log("Automatic trigger delay ms",run.at-due);
            await wait(1500);
            await button(page,"Delete").click();
            await button(page.getByRole("dialog"),"Delete").click();
            await page.getByRole("dialog").waitFor({state:"hidden"});
            assert.equal(Object.keys(tasks()).length,0);
            assert.deepEqual(errors,[]);
        });
    } finally{await browser.close();}
}
main().catch(error=>{console.error(error.message);process.exitCode=1});
