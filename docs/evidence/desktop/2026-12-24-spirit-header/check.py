"""Drive the real panel and title bar on the client's local Vite server."""
from pathlib import Path
import sys
from playwright.sync_api import sync_playwright

product, port = sys.argv[1:]
assert product in ("work","desktop")
entry = Path("apps",product,"apps/web/panel-controls-check.tsx")
source = """
import {createRoot} from 'react-dom/client';
import {useState} from 'react';
import './src/index.css';
import SpiritPanel from './src/components/chat/SpiritPanel';
import {WindowControls} from './src/components/WindowChrome';
import {initClient} from './src/api/client';
import {TaskDialog} from './src/components/settings/TaskDialog';
await initClient();
const root=createRoot(document.getElementById('root')!);
window.taskFixture=(patch)=>{
  window.saved=null;
  const task={id:'',title:'fixture',prompt:'fixture',agentId:'aster',cwd:'/project',
    repeat:'hourly',expression:'0 * * * *',runs:[],nextRun:Date.now()+3600000,...patch};
  root.render(<TaskDialog key={patch.key} task={task} agents={[{id:task.agentId,name:'Agent'}]}
    folders={[{id:task.cwd,name:'Project'}]} busy={false} error="" close={()=>{}}
    save={value=>window.saved=value}/>);
};
function Fixture() {
  const [open,setOpen]=useState(true);
  return <div className="flex h-screen justify-end">
    <WindowControls/>
    {open && <SpiritPanel intent={{kind:'overview',id:'fixture',text:''}} close={()=>setOpen(false)}/>}
  </div>
}
window.mountFixture=()=>{
const slot=document.createElement('div');
slot.id='spirit-panel';
slot.style.cssText='display:flex;position:absolute;right:0;top:0;height:100%';
document.body.append(slot);
root.render(<Fixture/>);
};
"""
with entry.open('x') as f:
    f.write(source)
try:
    with sync_playwright() as pw:
        browser=pw.chromium.launch(headless=True,timeout=120000)
        page=browser.new_page(locale='en-US')
        page.route_web_socket("**/*",lambda socket: None)
        page.set_default_timeout(90000)
        page.on('pageerror',lambda e:print(str(e)[:200],flush=True))
        def serve(route):
            response=route.fetch(timeout=90000)
            route.fulfill(response=response,body=response.text().replace('/src/main.tsx','/panel-controls-check.tsx'))
        page.route('**/?chrome=*',serve)
        for mode,width in [('windows',1697),('windows',1100),('macos',1290),('web',1290),('windows',1099)]:
            page.set_viewport_size({'width':width,'height':850})
            page.goto(f'http://127.0.0.1:{int(port)}/?chrome={mode}&mock=1',wait_until='domcontentloaded')
            page.wait_for_function("!!window.mountFixture")
            page.evaluate("window.mountFixture()")
            panel=page.locator('#spirit-panel aside')
            if width<1100:
                page.get_by_role('dialog').wait_for()
                assert panel.count()==0
                print(product,mode,width,'dialog',flush=True)
                continue
            close=panel.locator(':scope > div:first-child > h2 + button')
            close.wait_for()
            caption=page.get_by_role('button',name='Close window',exact=True)
            if mode=='windows':
                caption.wait_for()
                bar=caption.locator('..').bounding_box()
                box=close.bounding_box()
                gap=bar['x']-box['x']-box['width']
                print(product,mode,width,'gap',gap,flush=True)
                assert gap>=0, 'Panel close overlaps window controls'
            else:
                assert caption.count()==0
                assert width-close.bounding_box()['x']<80
            page.evaluate("window.calls=[];window.__TAURI_INTERNALS__={invoke:async cmd=>window.calls.push(cmd)}")
            close.click(timeout=5000)
            panel.wait_for(state='detached',timeout=5000)
            assert not page.evaluate("window.calls.includes('plugin:window|close')")
            if mode=='windows':
                caption.click(timeout=5000)
                assert page.evaluate("window.calls.includes('plugin:window|close')")
            print(product,mode,width,'ok',flush=True)
        for key,(patch,label,expected) in enumerate([
            ({},'Full access (YOLO)','yolo'),
            ({'id':'old'},'Normal',None),
            ({'id':'edited','executionMode':'auto'},'Auto','auto'),
            ({'planOnly':True},None,None),
            ({'agentId':'codex'},None,None),
            ({},'Full access (YOLO)','default'),
        ]):
            page.evaluate('patch=>window.taskFixture(patch)',dict(patch,key=key))
            page.wait_for_function('() => document.querySelector("input[name=title]") != null')
            page.evaluate('()=>new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(()=>resolve())))')
            mode=page.get_by_role('button',name='Mode',exact=True)
            if label:
                assert mode.inner_text()==label, mode.inner_text()
            else:
                assert mode.count()==0
            if expected=='default':
                mode.click()
                page.get_by_role('menuitemradio',name='Normal',exact=True).click()
            page.get_by_role('button',name='Save',exact=True).click()
            page.wait_for_function('!!window.saved')
            saved=page.evaluate('window.saved')
            assert saved.get('executionMode')==expected, saved
            print(product,'schedule',key,'ok',flush=True)
        browser.close()
finally:
    entry.unlink()
