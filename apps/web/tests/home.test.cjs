'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const { createRequire } = require('node:module');
const path = require('node:path');
const test = require('node:test');

const root = path.resolve(__dirname, '../../..');
const publicRequire = createRequire(path.join(root, 'packages/ui/package.json'));
const { JSDOM } = process.env.JS_DOM_MODULE
  ? require(path.resolve(process.env.JS_DOM_MODULE))
  : publicRequire('jsdom');
const publicRoot = path.join(root, 'apps/web/dist');
const html = fs.readFileSync(path.join(publicRoot, 'index.html'), 'utf8');
const script = fs.readFileSync(path.join(publicRoot, 'home.js'), 'utf8');
const pageUrl = 'https://aster-ai-lab.github.io/aster/';

function page(t, { execute = true, reducedMotion = false, platform = 'MacIntel', fakeTimers = false, hoverCapable = false } = {}) {
  const dom = new JSDOM(html, { url: pageUrl, runScripts: 'outside-only' });
  t.after(() => dom.window.close());
  const { window } = dom;
  const { document } = window;
  const scrollCalls = [];
  const clipboard = [];
  const timerQueue = [];
  let timerSequence = 0;
  window.matchMedia = (query) => ({
    media: query,
    matches: query === '(prefers-reduced-motion: reduce)' ? reducedMotion : query === '(hover: hover) and (pointer: fine)' ? hoverCapable : false,
    addEventListener() {},
    removeEventListener() {}
  });
  window.requestAnimationFrame = (callback) => {
    callback(0);
    return 1;
  };
  window.scrollTo = (options) => scrollCalls.push(options);
  Object.defineProperty(window.navigator, 'platform', { value: platform, configurable: true });
  Object.defineProperty(window.navigator, 'userAgent', {
    value: platform === 'MacIntel' ? 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)' : platform,
    configurable: true
  });
  Object.defineProperty(window, 'isSecureContext', { value: true, configurable: true });
  Object.defineProperty(window.navigator, 'clipboard', {
    configurable: true,
    value: { writeText: async (value) => clipboard.push(value) }
  });
  if (fakeTimers) {
    window.setTimeout = (callback) => {
      timerSequence += 1;
      timerQueue.push({ id: timerSequence, callback });
      return timerSequence;
    };
    window.clearTimeout = (id) => {
      const index = timerQueue.findIndex((timer) => timer.id === id);
      if (index >= 0) timerQueue.splice(index, 1);
    };
  }
  if (execute) window.eval(script);
  return {
    window,
    document,
    scrollCalls,
    clipboard,
    key(element, key) {
      const event = new window.KeyboardEvent('keydown', { key, bubbles: true, cancelable: true });
      element.dispatchEvent(event);
      return event;
    },
    resize(width) {
      window.innerWidth = width;
      window.dispatchEvent(new window.Event('resize'));
    },
    flushTimers() {
      let count = 0;
      while (timerQueue.length) {
        const timer = timerQueue.shift();
        timer.callback();
        count += 1;
        if (count > 500) throw new Error('Timer queue did not settle');
      }
    }
  };
}

function selectedScenario(ui, id, tablistId = 'desktop-tabs') {
  const tablist = ui.document.getElementById(tablistId);
  const tabs = [...tablist.querySelectorAll('[role="tab"]')];
  assert.equal(tabs.length, 5);
  for (const tab of tabs) {
    const selected = tab.id === `tab-${id}`;
    const panel = ui.document.getElementById(tab.getAttribute('aria-controls'));
    assert.equal(tab.getAttribute('aria-selected'), String(selected));
    assert.equal(tab.tabIndex, selected ? 0 : -1);
    assert.equal(panel.hidden, !selected);
    assert.equal(panel.getAttribute('aria-labelledby'), tab.id);
    assert.ok(panel.querySelector('img').alt.trim());
  }
  assert.equal(tablist.querySelector('.scenario-tab-indicator').dataset.activeTab, `tab-${id}`);
}

test('homepage assets resolve under project Pages and no-JS content stays available', (t) => {
  const { document } = page(t, { execute: false });
  for (const element of document.querySelectorAll('img[src], script[src], link[rel="stylesheet"][href], link[rel="icon"][href]')) {
    const url = new URL(element.getAttribute('src') || element.getAttribute('href'), pageUrl);
    assert.equal(url.origin, new URL(pageUrl).origin);
    assert.ok(url.pathname.startsWith('/aster/'));
    const asset = path.join(publicRoot, url.pathname.slice('/aster/'.length));
    assert.ok(fs.statSync(asset).isFile(), asset);
    assert.ok(fs.statSync(asset).size > 0, asset);
  }
  const ids = [...document.querySelectorAll('[id]')].map((element) => element.id);
  assert.equal(ids.length, new Set(ids).size);
  const releaseLinks = [...document.querySelectorAll('a[href*="/releases/download/"]')];
  const { downloads } = JSON.parse(fs.readFileSync(path.join(__dirname, '../content/releases.json'), 'utf8'));
  const desktop = downloads.filter((item) => item.product === 'desktop');
  assert.ok([2, 6].includes(desktop.length));
  assert.equal(releaseLinks.length, 3 * desktop.length + 6);
  assert.equal(new Set(releaseLinks.map((link) => link.href)).size, desktop.length + 6);
  assert.deepEqual(
    [...document.querySelectorAll('.desktop-nav a')].map((link) => link.textContent.trim()),
    ['首页', '场景', '能力', '安全', '文档']
  );
  assert.deepEqual(
    [...document.querySelectorAll('.mobile-nav a')].map((link) => link.textContent.trim()),
    ['首页', '场景', '能力', '安全', '文档']
  );
  assert.deepEqual(
    [...document.querySelectorAll('.capability-strip a')].map((link) => link.getAttribute('href')),
    ['#scenarios', '#tui', '#connections', '#security']
  );
  assert.equal(document.querySelector('.hero-actions .hero-workflow-link').getAttribute('href'), '#scenarios');
  assert.match(document.querySelector('.hero-actions .hero-workflow-link').textContent, /查看使用场景/);
  assert.equal(document.querySelector('.brand small'), null);
  assert.equal(document.querySelector('.hero-notes'), null);
  assert.equal(document.querySelectorAll('.download-grid .download-card').length, 3);
  assert.deepEqual(
    [...document.querySelectorAll('.download-grid .platform-name')].map((element) => element.textContent.trim()),
    ['macOS', 'Windows', 'Linux']
  );
  for (const { platform, url, format } of desktop) {
    const links = [...document.querySelectorAll(`[data-download-platform="${platform}"] a, [data-platform="${platform}"] a`)];
    const matches = links.filter((link) => link.href === url);
    assert.equal(matches.length, 3);
    for (const link of matches) assert.ok(link.textContent.includes(format));
  }
  const linux = document.querySelector('.download-grid [data-platform="linux"]');
  assert.equal(linux.querySelectorAll('a').length, desktop.length === 6 ? 2 : 0);
  assert.equal(linux.textContent.includes('敬请期待'), desktop.length === 2);
  assert.equal(document.body.textContent.includes('麒麟'), false);
  assert.ok(document.querySelector('#cli-downloads'));
  assert.match(document.querySelector('.download-group-heading').textContent, /内置 Aster ACP/);
  assert.equal(document.querySelectorAll('.scenario-panel').length, 10);
  for (const panel of document.querySelectorAll('.scenario-panel')) assert.equal(panel.hidden, false);
  assert.equal(document.querySelectorAll('select, iframe, [contenteditable]').length, 0);
  assert.equal(/workbuddy/i.test(document.body.textContent), false);
});

test('each Desktop preview links to its corresponding original in both themes', (t) => {
  const { document, window } = page(t, { execute: false });
  const preference = new window.EventTarget();
  preference.matches = true;
  const matchMedia = window.matchMedia;
  window.matchMedia = (query) => query === '(prefers-color-scheme: dark)' ? preference : matchMedia(query);
  window.eval(script);
  const pairs = [
    ['desktop-home-light.png', 'desktop-home-bbfd2b11.png'],
    ['workspace-light.png', 'desktop-workspace-08cd22ed.png'],
    ['models-light.png', 'models.png'],
    ['spirits-light.png', 'spirits.png'],
    ['tasks-light.png', 'tasks.png'],
    ['skills-light.png', 'skills.png'],
  ];
  for (const [light, dark] of pairs) {
    const image = document.querySelector(`picture img[src="./screenshots/${light}"]`);
    const source = image.parentElement.querySelector('source');
    assert.equal(source.media, '(prefers-color-scheme: dark)');
    assert.equal(source.srcset, `./screenshots/${dark}`);
    const link = image.closest('a');
    assert.equal(link.getAttribute('href'), source.srcset);
    assert.deepEqual(fs.readFileSync(path.join(publicRoot, source.srcset)),
      fs.readFileSync(path.join(root, 'apps/web/public', source.srcset)));
  }
  preference.matches = false;
  preference.dispatchEvent(new window.Event('change'));
  for (const image of document.querySelectorAll('picture img')) {
    assert.equal(image.closest('a').href, image.src);
  }
});

test('Desktop and TUI use original real captures and all homepage links resolve without JavaScript', (t) => {
  const { document } = page(t, { execute: false });
  const captures = [
    ['.product-window img[src$="/desktop-home-light.png"]', 'apps/web/public/screenshots/desktop-home-light.png'],
    ['#desktop-panels img[src$="/workspace-light.png"]', 'apps/web/public/screenshots/workspace-light.png'],
    ['#desktop-panels img[src$="/models-light.png"]', 'apps/web/public/screenshots/models-light.png'],
    ['#desktop-panels img[src$="/spirits-light.png"]', 'apps/web/public/screenshots/spirits-light.png'],
    ['#desktop-panels img[src$="/tasks-light.png"]', 'apps/web/public/screenshots/tasks-light.png'],
    ['#desktop-panels img[src$="/skills-light.png"]', 'apps/web/public/screenshots/skills-light.png'],
    ['#tui img[src$="/tui-home.png"]', 'docs/evidence/web/2026-12-22-home-tui/screens/tui-home.png'],
    ['#tui img[src$="/tui.png"]', 'docs/evidence/web/2026-12-22-home-tui/screens/tui.png'],
    ['#tui img[src$="/tui-model.png"]', 'docs/evidence/web/2026-12-22-home-tui/screens/tui-model.png'],
    ['#tui img[src$="/tui-context.png"]', 'docs/evidence/web/2026-12-22-home-tui/screens/tui-context.png'],
    ['#tui img[src$="/tui-resume.png"]', 'docs/evidence/web/2026-12-22-home-tui/screens/tui-resume.png']
  ];
  assert.equal(document.querySelectorAll('#desktop-panels img').length, 5);
  assert.equal(document.querySelectorAll('#tui-panels img').length, 5);
  const desktopImages = [...document.querySelectorAll('.product-window img, #desktop-panels img')];
  assert.equal(new Set(desktopImages.map((image) => image.src)).size, 6);
  for (const [selector, source] of captures) {
    const image = document.querySelector(selector);
    const published = path.join(publicRoot, image.getAttribute('src'));
    assert.equal(Buffer.compare(fs.readFileSync(published), fs.readFileSync(path.join(root, source))), 0, `${selector} must use its original real UI capture`);
    assert.equal(image.closest('a').getAttribute('href'), image.getAttribute('src'));
  }
  assert.equal(document.querySelector('#tui .text-link').hash, '#cli-downloads');
  assert.equal(document.querySelector('#tui pre'), null);
  assert.deepEqual(
    [...document.querySelectorAll('#tui .tui-example code')].map((entry) => entry.textContent),
    ['aster', '搜索 readme 匹配不到 README.md，帮我写个 Rust 回归测试。', '/model', '/context', '/resume']
  );
  assert.equal(document.querySelector('#overview, .product-grid, #faq'), null);
  for (const link of document.querySelectorAll('a[href]')) {
    const url = new URL(link.getAttribute('href'), pageUrl);
    if (url.origin !== new URL(pageUrl).origin) continue;
    assert.ok(url.pathname.startsWith('/aster/'), link.href);
    const pathname = url.pathname.slice('/aster/'.length);
    const filename = path.join(publicRoot, !pathname || pathname.endsWith('/') ? `${pathname}index.html` : pathname);
    assert.ok(fs.statSync(filename).isFile(), link.href);
    if (url.pathname === new URL(pageUrl).pathname && url.hash) {
      assert.ok(document.getElementById(decodeURIComponent(url.hash.slice(1))), link.href);
    }
  }
});

test('scenario tabs switch panels and support arrow, Home and End keys', (t) => {
  const ui = page(t);
  selectedScenario(ui, 'workspace');
  for (const id of ['models', 'skills', 'spirits', 'tasks', 'workspace']) {
    ui.document.querySelector(`#tab-${id}`).click();
    selectedScenario(ui, id);
  }
  assert.deepEqual([...ui.document.querySelectorAll('#panel-spirits .replay-step')].map(step => step.textContent),
    ['新建星灵', '用 Markdown 编辑职责', '选择或新建分组', '在高级设置中关联项目']);
  ui.document.querySelector('#tab-workspace').focus();
  for (const [key, expected] of [
    ['ArrowLeft', 'tasks'], ['ArrowRight', 'workspace'], ['End', 'tasks'],
    ['Home', 'workspace'], ['ArrowRight', 'models'], ['ArrowRight', 'skills'], ['ArrowRight', 'spirits']
  ]) {
    assert.equal(ui.key(ui.document.activeElement, key).defaultPrevented, true);
    selectedScenario(ui, expected);
    assert.equal(ui.document.activeElement.id, `tab-${expected}`);
  }
  assert.equal(ui.key(ui.document.activeElement, 'ArrowDown').defaultPrevented, false);
});

test('scenario selection carries a sliding indicator and directional panel motion', (t) => {
  const ui = page(t);
  const indicator = ui.document.querySelector('.scenario-tab-indicator');
  assert.equal(ui.document.querySelector('.scenario-tabs').classList.contains('is-enhanced'), true);

  ui.document.querySelector('#tab-skills').click();
  assert.equal(indicator.dataset.activeTab, 'tab-skills');
  assert.equal(ui.document.querySelector('#panel-skills').style.getPropertyValue('--panel-direction'), '1');

  ui.document.querySelector('#tab-workspace').click();
  assert.equal(indicator.dataset.activeTab, 'tab-workspace');
  assert.equal(ui.document.querySelector('#panel-workspace').style.getPropertyValue('--panel-direction'), '-1');
});

test('tab indicators use the final layout after page resources finish loading', (t) => {
  const ui = page(t, { execute: false });
  let loaded = false;
  for (const tablist of ui.document.querySelectorAll('.scenario-tabs')) {
    tablist.getBoundingClientRect = () => ({ left: 48 });
    [...tablist.querySelectorAll('[role="tab"]')].forEach((tab, index) => {
      tab.getBoundingClientRect = () => ({ width: loaded ? 102 : 36, left: 54 + index * 106 });
    });
  }
  ui.window.eval(script);
  loaded = true;
  ui.window.dispatchEvent(new ui.window.Event('load'));
  for (const [group, offset] of [['desktop-tabs', 6], ['tui-tabs', 112]]) {
    const indicator = ui.document.querySelector(`#${group} .scenario-tab-indicator`);
    assert.equal(indicator.style.width, '102px');
    assert.equal(indicator.style.transform, `translateX(${offset}px)`);
  }
});

test('Desktop and TUI each show one main image and their keyboard navigation stays independent', (t) => {
  const ui = page(t);
  selectedScenario(ui, 'workspace');
  selectedScenario(ui, 'tui-run', 'tui-tabs');
  assert.equal(ui.document.querySelectorAll('.scenario-panel:not([hidden])').length, 2);
  for (const id of ['tui-run', 'tui-model', 'tui-context', 'tui-resume', 'tui-home']) {
    ui.document.getElementById(`tab-${id}`).click();
    selectedScenario(ui, id, 'tui-tabs');
    selectedScenario(ui, 'workspace');
  }
  ui.document.getElementById('tab-tui-home').focus();
  for (const [key, expected] of [['ArrowLeft', 'tui-resume'], ['Home', 'tui-home'], ['ArrowRight', 'tui-run'], ['End', 'tui-resume']]) {
    assert.equal(ui.key(ui.document.activeElement, key).defaultPrevented, true);
    selectedScenario(ui, expected, 'tui-tabs');
    selectedScenario(ui, 'workspace');
    assert.equal(ui.document.activeElement.id, `tab-${expected}`);
  }
  ui.document.getElementById('tab-models').click();
  selectedScenario(ui, 'models');
  selectedScenario(ui, 'tui-resume', 'tui-tabs');
  assert.equal(ui.document.querySelectorAll('#tui .scenario-replay').length, 0);
  assert.equal(ui.document.querySelectorAll('.scenario-panel:not([hidden])').length, 2);
});

test('scenario explanations advance manually and never autoplay the static screenshot', (t) => {
  const ui = page(t, { fakeTimers: true });
  const root = ui.document.querySelector('#panel-workspace .scenario-copy .scenario-replay');
  assert.equal(ui.document.querySelector('#panel-workspace .panel-points'), null);
  assert.equal(root.querySelector('.replay-event').getAttribute('aria-live'), 'polite');
  const toggle = root.querySelector('.replay-toggle');
  assert.equal(root.querySelectorAll('.replay-step').length, 4);
  assert.equal(root.querySelector('.replay-count').textContent, '1 / 4');
  assert.equal(root.querySelector('.replay-label').textContent, '步骤说明');
  assert.equal(toggle.textContent, '下一步');
  assert.equal(toggle.hasAttribute('aria-pressed'), false);

  toggle.click();
  ui.flushTimers();
  assert.equal(root.querySelector('.replay-count').textContent, '2 / 4');
  toggle.click();
  toggle.click();
  assert.equal(root.querySelector('.replay-count').textContent, '4 / 4');
  assert.equal(root.querySelector('.replay-event').textContent, '编辑并保存修改');
  assert.equal(root.querySelector('.replay-step[aria-current="step"]').textContent, '编辑并保存修改');
  assert.equal(toggle.textContent, '下一步');
  toggle.click();
  assert.equal(root.querySelector('.replay-count').textContent, '1 / 4');
});

test('direct step selection uses real action labels and survives panel and visibility changes', (t) => {
  const ui = page(t, { fakeTimers: true });
  const root = ui.document.querySelector('#panel-workspace .scenario-replay');
  const toggle = root.querySelector('.replay-toggle');
  const steps = root.querySelectorAll('.replay-step');

  toggle.click();
  steps[2].click();
  assert.equal(root.querySelector('.replay-count').textContent, '3 / 4');
  assert.equal(steps[2].textContent, '对照原始文件');
  toggle.click();
  ui.document.querySelector('#tab-models').click();
  assert.equal(root.querySelector('.replay-count').textContent, '4 / 4');
  assert.equal(toggle.textContent, '下一步');

  toggle.click();
  Object.defineProperty(ui.document, 'hidden', { configurable: true, value: true });
  ui.document.dispatchEvent(new ui.window.Event('visibilitychange'));
  ui.flushTimers();
  assert.equal(root.querySelector('.replay-count').textContent, '1 / 4');
});

test('reduced motion keeps the same manual step navigation', (t) => {
  const ui = page(t, { fakeTimers: true, reducedMotion: true });
  const root = ui.document.querySelector('#panel-workspace .scenario-replay');
  const toggle = root.querySelector('.replay-toggle');
  assert.equal(toggle.textContent, '下一步');
  toggle.click();
  assert.equal(root.querySelector('.replay-count').textContent, '2 / 4');
  assert.equal(toggle.hasAttribute('aria-pressed'), false);
  ui.flushTimers();
  assert.equal(root.querySelector('.replay-count').textContent, '2 / 4');
});

test('mobile navigation closes on selection, Escape and desktop resize', (t) => {
  const ui = page(t);
  const trigger = ui.document.querySelector('.menu-toggle');
  const menu = ui.document.querySelector('#mobile-nav');
  trigger.click();
  assert.equal(trigger.getAttribute('aria-expanded'), 'true');
  assert.equal(menu.classList.contains('is-open'), true);
  assert.equal(ui.document.body.classList.contains('menu-open'), true);
  menu.querySelector('a[href="#scenarios"]').click();
  assert.equal(trigger.getAttribute('aria-expanded'), 'false');
  assert.equal(menu.classList.contains('is-open'), false);
  trigger.click();
  ui.key(ui.document.body, 'Escape');
  assert.equal(trigger.getAttribute('aria-expanded'), 'false');
  assert.equal(ui.document.activeElement, trigger);
  trigger.click();
  ui.resize(1100);
  assert.equal(menu.classList.contains('is-open'), false);
  assert.equal(ui.document.body.classList.contains('menu-open'), false);
});

test('download disclosures switch, support keyboard focus and close outside or on Escape', (t) => {
  const ui = page(t);
  const headerTrigger = ui.document.querySelector('.download-dropdown-header [data-download-trigger]');
  const heroTrigger = ui.document.querySelector('.download-dropdown-hero [data-download-trigger]');
  const headerPopover = ui.document.getElementById('download-menu-header');
  const heroPopover = ui.document.getElementById('download-menu-hero');
  assert.equal(headerPopover.hidden, true);
  assert.equal(heroPopover.hidden, true);

  headerTrigger.click();
  assert.equal(headerTrigger.getAttribute('aria-expanded'), 'true');
  assert.equal(headerPopover.hidden, false);
  assert.equal(heroPopover.hidden, true);

  heroTrigger.click();
  assert.equal(headerTrigger.getAttribute('aria-expanded'), 'false');
  assert.equal(headerPopover.hidden, true);
  assert.equal(heroPopover.hidden, false);
  assert.equal(heroTrigger.getAttribute('aria-expanded'), 'true');

  assert.equal(ui.key(heroTrigger, 'ArrowDown').defaultPrevented, true);
  assert.equal(ui.document.activeElement, heroPopover.querySelector('a'));
  ui.key(ui.document.activeElement, 'Escape');
  assert.equal(heroPopover.hidden, true);
  assert.equal(ui.document.activeElement, heroTrigger);

  ui.key(heroTrigger, ' ');
  assert.equal(heroPopover.hidden, false);
  ui.document.body.click();
  assert.equal(heroPopover.hidden, true);
  assert.equal(heroTrigger.getAttribute('aria-expanded'), 'false');

  headerTrigger.click();
  ui.document.querySelector('.menu-toggle').click();
  assert.equal(headerPopover.hidden, true);
});

test('download disclosures open on hover, close after leaving and stay pinned after click', (t) => {
  const ui = page(t, { fakeTimers: true, hoverCapable: true });
  const dropdown = ui.document.querySelector('.download-dropdown-hero');
  const trigger = dropdown.querySelector('[data-download-trigger]');
  const popover = ui.document.getElementById('download-menu-hero');
  const hover = (type) => dropdown.dispatchEvent(new ui.window.MouseEvent(type));

  hover('mouseenter');
  assert.equal(trigger.getAttribute('aria-expanded'), 'true');
  assert.equal(popover.hidden, false);
  hover('mouseleave');
  ui.flushTimers();
  assert.equal(trigger.getAttribute('aria-expanded'), 'false');
  assert.equal(popover.hidden, true);

  hover('mouseenter');
  trigger.click();
  hover('mouseleave');
  ui.flushTimers();
  assert.equal(trigger.getAttribute('aria-expanded'), 'true');
  assert.equal(popover.hidden, false);
  ui.document.body.click();
  assert.equal(trigger.getAttribute('aria-expanded'), 'false');
  assert.equal(popover.hidden, true);
});

test('Windows visitors can download the x64 installer from both menus and the current platform card', (t) => {
  const { document } = page(t, { platform: 'Windows NT 10.0; Win64; x64' });
  const card = document.querySelector('.download-card.is-current');
  assert.equal(card.dataset.platform, 'windows');
  const x64 = card.querySelector('a[href$="-windows-x64-setup.exe"]');
  assert.ok(x64);
  const options = [...document.querySelectorAll('[data-download-platform="windows"]')];
  assert.equal(options.length, 2);
  for (const option of options) {
    assert.equal(option.querySelector('a[href$="-windows-x64-setup.exe"]').href, x64.href);
    assert.equal(option.querySelector('.platform-current').textContent, '当前设备');
  }
});

test('current desktop platform is labelled and the quickstart command can be copied', async (t) => {
  const ui = page(t);
  const current = ui.document.querySelectorAll('.download-card.is-current');
  assert.equal(current.length, 1);
  assert.equal(current[0].dataset.platform, 'macos');
  assert.equal(current[0].querySelector('.current-badge').textContent, '当前设备');
  assert.equal(ui.document.querySelectorAll('[data-download-platform="macos"] .platform-current').length, 2);
  const button = ui.document.querySelector('[data-copy-command]');
  button.click();
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(ui.clipboard, ['./aster --cwd /path/to/project']);
  assert.equal(button.querySelector('span').textContent, '已复制');
});

test('hero title types every character in place and retires the cursor', (t) => {
  const ui = page(t, { fakeTimers: true });
  const title = ui.document.querySelector('[data-typing-title]');
  const characters = [...title.querySelectorAll('.typing-char')];
  assert.equal(title.getAttribute('aria-label'), 'Aster，让想法落地');
  assert.equal(title.classList.contains('is-typing'), true);
  assert.equal(characters.length, Array.from('Aster，让想法落地').length);
  assert.equal(characters.every((character) => !character.classList.contains('is-visible')), true);
  ui.flushTimers();
  assert.equal(characters.every((character) => character.classList.contains('is-visible')), true);
  assert.equal(title.textContent, 'Aster，让想法落地');
  const cursor = title.querySelector('.typing-cursor');
  assert.equal(cursor.classList.contains('is-complete'), true);
  assert.equal(cursor.classList.contains('is-active'), false);
});

test('reduced motion preserves the original hero title without typing', (t) => {
  const ui = page(t, { reducedMotion: true, fakeTimers: true });
  const title = ui.document.querySelector('[data-typing-title]');
  assert.equal(title.textContent, 'Aster，让想法落地');
  assert.equal(title.classList.contains('is-typing'), false);
  assert.equal(title.querySelectorAll('.typing-char, .typing-cursor').length, 0);
});

test('back to top respects reduced motion and uses the recorded scroll position', (t) => {
  const ui = page(t, { reducedMotion: true });
  Object.defineProperty(ui.window, 'scrollY', { value: 1000, configurable: true });
  ui.window.dispatchEvent(new ui.window.Event('scroll'));
  const button = ui.document.querySelector('.back-to-top');
  assert.equal(button.classList.contains('is-visible'), true);
  button.click();
  assert.equal(ui.scrollCalls.length, 1);
  assert.equal(ui.scrollCalls[0].top, 0);
  assert.equal(ui.scrollCalls[0].behavior, 'auto');
});
