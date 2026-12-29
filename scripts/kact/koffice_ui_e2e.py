from __future__ import annotations
import argparse, json, os, shutil, socket, subprocess, tempfile, time, urllib.request
from pathlib import Path
from urllib.parse import quote
from playwright.sync_api import sync_playwright, expect

ROOT = Path(__file__).resolve().parents[2]
FORMATS = {
    'docx': ('docx/doc_01.docx', 'ui-docx.docx'),
    'xlsx': ('xlsx/sheet_01.xlsx', 'ui-xlsx.xlsx'),
    'pptx': ('pptx/deck_01.pptx', 'ui-pptx.pptx'),
    'pdf': ('pdf/page_01.pdf', 'ui-pdf.pdf'),
}

def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]

def rpc(page, cwd):
    return page.evaluate('''async (cwd) => {
      const ws = new WebSocket('ws://' + location.host + '/api/ws');
      await new Promise((resolve, reject) => { ws.onopen = resolve; ws.onerror = reject; });
      let next = 0;
      const call = (method, params) => new Promise((resolve, reject) => {
        const id = ++next;
        const onmessage = (event) => {
          const value = JSON.parse(event.data);
          if (value.id !== id) return;
          ws.removeEventListener('message', onmessage);
          value.error ? reject(new Error(JSON.stringify(value.error))) : resolve(value.result);
        };
        ws.addEventListener('message', onmessage);
        ws.send(JSON.stringify({ id, method, params }));
      });
      await call('app.hello', { clientName: 'koffice-ui-e2e', protocolVersion: 1, session: sessionStorage.getItem('aster:session') });
      const result = await call('threads.start', { agentId: 'aster', cwd, options: {}, content: [{ type: 'text', text: 'KOffice UI E2E fixture' }] });
      ws.close();
      return result.thread.id;
    }''', cwd)

def run_app(pw, app, args):
    port = free_port()
    token = 'koffice-ui-e2e-token-' + app
    state = Path(tempfile.mkdtemp(prefix='koffice-ui-state-'))
    work = Path(tempfile.mkdtemp(prefix='koffice-ui-work-'))
    for source, name in FORMATS.values(): shutil.copy2(args.koffice_root / 'verification' / 'fixtures' / source, work / name)
    env = os.environ.copy()
    env.update({
        'ASTER_DESKTOP_TOKEN': token,
        'ASTER_DESKTOP_PRODUCT': 'Aster' if app == 'desktop' else 'ToWork',
        'ASTER_DESKTOP_STATE': str(state),
        'ASTER_ACP_BIN': 'none',
        'ASTER_KOFFICE_DIR': str(args.stage),
        'ASTER_WEB_ROOT': str(ROOT / 'apps' / app / 'apps/web/dist'),
    })
    host = ROOT / 'target/k-desktop-host/aster-desktop-host'
    proc = subprocess.Popen([str(host), '--port', str(port)], cwd=ROOT, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    base = f'http://127.0.0.1:{port}'
    try:
        deadline = time.time() + 8
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(base + '/api/health', timeout=.3) as r:
                    if r.status == 200: break
            except Exception: time.sleep(.05)
        else: raise RuntimeError(proc.stderr.read().decode(errors='replace'))
        browser = pw.chromium.launch(headless=True, executable_path=str(args.chrome))
        page = browser.new_page(locale='en-US', viewport={'width': 640, 'height': 759}, service_workers='block')
        page.set_default_timeout(15000)
        errors=[]; page.on('pageerror', lambda e: errors.append(str(e)))
        page.goto(base + '/#token=' + token, wait_until='domcontentloaded')

        page.get_by_text('Quick chat', exact=True).wait_for()
        thread = rpc(page, str(work))
        page.goto(base + '/t/' + quote(thread, safe=''), wait_until='domcontentloaded')
        page.get_by_role('button', name='Open task workspace', exact=True).click()
        drawer = page.locator('[data-right-drawer]')
        panel = page.locator('[data-workspace-pane="editor"]:visible')
        results=[]
        for index, (ext, (_, name)) in enumerate(FORMATS.items()):
            if index:
                page.get_by_role('button', name='Open task workspace', exact=True).click()
                drawer = page.locator('[data-right-drawer]')
            before = (work/name).read_bytes()
            drawer.locator(f'button[title="{name}"]').click()
            panel.get_by_role('button', name='Edit', exact=True).click()
            panel.locator(f'img[alt="{name}"]').wait_for()
            if ext == 'docx':
                panel.get_by_placeholder('Paragraph text…').fill('UI E2E')
                panel.get_by_role('button', name='Accept', exact=True).first.click()
            elif ext == 'xlsx':
                panel.get_by_label('Cell', exact=True).fill('A1')
                panel.get_by_placeholder('Text, number, or =SUM(A1:A5)').fill('42')
                panel.get_by_role('button', name='Accept', exact=True).first.click()
            elif ext == 'pptx':
                panel.get_by_placeholder('New slide title / text…').fill('UI E2E slide')
                panel.get_by_role('button', name='Slides', exact=True).click()
            else:
                panel.get_by_role('button', name='90°', exact=True).click()
            save = panel.get_by_role('button', name='Save', exact=True)
            expect(save).to_be_enabled()
            save.click()
            deadline = time.time()+8
            while time.time() < deadline and (work/name).read_bytes() == before: time.sleep(.1)
            if (work/name).read_bytes() == before: raise AssertionError(f'{app}/{ext}: save did not change file')
            page.get_by_role('button', name='Close workspace', exact=True).click()
            page.get_by_role('button', name='Open task workspace', exact=True).wait_for()
            results.append(ext)
        if errors: raise AssertionError(f'{app}: page errors {errors}')
        browser.close()
        print(json.dumps({'app': app, 'formats': results}, ensure_ascii=False))
    finally:
        if proc.poll() is None: proc.terminate()
        try: proc.wait(timeout=3)
        except subprocess.TimeoutExpired: proc.kill(); proc.wait()
        shutil.rmtree(state, ignore_errors=True); shutil.rmtree(work, ignore_errors=True)

def main():
    p=argparse.ArgumentParser(); p.add_argument('--koffice-root', type=Path, required=True); p.add_argument('--stage', type=Path, required=True); p.add_argument('--chrome', type=Path, required=True)
    args=p.parse_args()
    with sync_playwright() as pw:
        for app in ('desktop','work'):
            run_app(pw, app, args)
main()
