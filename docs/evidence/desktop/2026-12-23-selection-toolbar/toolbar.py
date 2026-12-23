"""Drive native workspace file operations and selection controls with the Office fixture."""
from pathlib import Path
from urllib.parse import urlencode, urlsplit
from playwright.sync_api import expect, sync_playwright
from zipfile import ZipFile
from xml.etree import ElementTree
import shutil
import subprocess
import sys
import tempfile
import time

CASES = {
    'docx': ('word', 'Third paragraph', 'office.preset.concise', 'Make concise'),
    'md': ('markdown', None, 'office.selection.translate', 'Translate'),
    'xlsx': ('excel', 'Value', 'office.preset.cleanData', 'Clean data'),
    'pptx': ('pptx', 'Office sample', 'office.preset.headline', 'Tighten headline'),
}


def exercise(page, login, root, ext):
    name = 'sample.' + ext
    file = root / name
    original = file.read_bytes()
    kind, preview, key, label = CASES[ext]
    query = urlencode(dict(cwd=root, name=name, lang='en', workspace='windows', entry=time.time()))
    page.goto(login._replace(path='/scripts/office/index.html', query=query, fragment=login.fragment[6:]).geturl(),
              wait_until='domcontentloaded')
    if preview:
        page.get_by_text(preview, exact=True).first.wait_for()
    page.get_by_role('button', name='Edit', exact=True).first.click()
    toolbar = page.locator(f'[data-office-selection-tools="{kind}"]')
    expect(toolbar).to_have_count(0)
    if ext == 'docx':
        line = page.locator('.ProseMirror[contenteditable=true] p').nth(1)
        line.click()
        line.select_text()
    elif ext == 'md':
        area = page.locator('textarea').first
        area.focus()
        area.evaluate("""e => {
            const start = e.value.indexOf('Aster sample');
            e.setSelectionRange(start, start + 12);
            e.dispatchEvent(new Event("select", { bubbles: true }));
        }""")
    elif ext == 'xlsx':
        canvas = page.locator('.fortune-sheet-canvas').first
        box = canvas.bounding_box()
        page.mouse.click(box["x"] + 70, box["y"] + 34)
    else:
        target = page.locator('span').filter(has_text='Office sample').last
        target.click(position=dict(x=6, y=3))
    expect(toolbar).to_be_visible()
    if page.viewport_size["width"] == 550:
        assert toolbar.evaluate("""el => {
            const box = el.getBoundingClientRect();
            return box.left >= 0 && box.right <= innerWidth && el.clientWidth === el.scrollWidth;
        }""")
        print('PASS narrow', ext, flush=True)
        return
    chip = toolbar.locator(f'button[data-office-selection-action="{key}"]')
    expect(chip).to_have_text(label)
    chip.click()
    draft = page.locator('textarea[aria-label="Improve with AI"]')
    expect(draft).to_be_focused()
    expect(draft).to_have_value(label)
    expect(page.locator('[data-office-proposed]')).to_have_count(0)
    page.get_by_role('button', name='Send', exact=True).click()
    expect(page.locator('[data-office-proposed]').first).to_have_text('Reviewed')
    assert original == file.read_bytes()
    page.get_by_role('button', name='Use suggestion', exact=True).click()
    page.get_by_role('button', name='Save', exact=True).first.click()
    if ext == 'md':
        page.get_by_text('Reviewed', exact=True).first.wait_for()
    else:
        page.get_by_text('File saved', exact=True).first.wait_for()
    assert original != file.read_bytes()
    if ext == 'md':
        assert file.read_bytes() == original.replace(b'Aster sample', b'Reviewed')
    else:
        entries = dict(docx='word/document.xml', pptx='ppt/slides/slide1.xml', xlsx='xl/worksheets/sheet1.xml')
        with ZipFile(file) as archive:
            node = ElementTree.fromstring(archive.read(entries[ext]))
            values = [n.text for n in node.iter() if n.tag.endswith('}t')]
            if ext == 'xlsx':
                cell = node.find('.//{*}c[@r="A1"]')
                if cell.get('t') == 's':
                    table = ElementTree.fromstring(archive.read('xl/sharedStrings.xml'))
                    assert ''.join(table[int(cell.findtext('{*}v'))].itertext()) == 'Reviewed'
                else:
                    assert ''.join(cell.itertext()) == 'Reviewed'
            elif ext == 'docx':
                assert values == ['Aster sample', 'Reviewed', 'Third paragraph'], values
            else:
                assert values == ['Reviewed'], values
    print('PASS', ext, label, flush=True)


def run(app, assets, formats):
    host = Path("apps", app, "target/debug/aster-client").resolve(strict=True)
    with tempfile.TemporaryDirectory() as temp, sync_playwright() as pw:
        root = Path(temp).resolve()
        project = root / 'project 选区'
        project.mkdir()
        for ext in formats:
            shutil.copyfile(assets / ('sample.' + ext), project / ('sample.' + ext))
        env = dict(PATH='/usr/bin:/bin', HOME=temp, ASTER_WEB_DIR=str(assets / 'dist'),
                   ASTER_HOME=str(root/'profile'), TOWORK_HOME=str(root/'profile'), TMPDIR=temp)
        with subprocess.Popen([host, 'serve', '--port', '0'], env=env, cwd=project,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as server:
            try:
                login = urlsplit(server.stdout.readline().decode().strip())
                assert login.hostname == '127.0.0.1' and login.fragment.startswith('token=')
                browser = pw.chromium.launch(headless=True)
                page = browser.new_page(viewport=dict(width=1200, height=850))
                page.set_default_timeout(7500)
                page.add_init_script('window.__ASTER_DESKTOP__ = { platform: "windows", chrome: "custom" };')
                page.set_viewport_size(dict(width=550, height=850))
                for ext in formats:
                    exercise(page, login, project, ext)
                page.set_viewport_size(dict(width=1200, height=850))
                for ext in formats:
                    print('START', app, ext, flush=True)
                    exercise(page, login, project, ext)
                browser.close()
            finally:
                server.terminate()
                server.wait(timeout=15)


if __name__ == '__main__':
    app = sys.argv[1]
    run(app, Path(sys.argv[2]).resolve(), sys.argv[3:] or list(CASES))
