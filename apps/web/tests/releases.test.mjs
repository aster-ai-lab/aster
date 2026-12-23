import assert from 'node:assert/strict';
import { readFile, writeFile, mkdir, mkdtemp, rm } from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import test from 'node:test';
import { selectDownloads, refreshDownloads, renderDownloadDocument, repository } from '../scripts/build_releases.mjs';

function release(tag, names, extra = {}) {
  return { tag_name: tag, draft: false, prerelease: false, published_at: '2026-10-28T00:00:00Z', assets: names.map((name) => ({ name, state: 'uploaded', size: 123, browser_download_url: `${repository}/releases/download/${tag}/${name}` })), ...extra };
}
const base = () => [
  release('v0.7.9', ['Aster-0.7.9-macos-arm64.dmg', 'Aster-0.7.9-windows-x64-setup.exe']),
  release('aster-cli-v0.9.0', [
    'aster-cli-v0.9.0-macos.tar.gz',
    'aster-cli-v0.9.0-linux-musl.tar.gz',
    'aster-cli-v0.9.0-linux-musl-arm64.tar.gz',
    'aster-cli-v0.9.0-linux.tar.gz',
    'aster-cli-v0.9.0-linux-arm64.tar.gz',
    'aster-cli-v0.9.0-windows.zip',
  ]),
];

test('latest downloads follow numeric versions per product/platform and exclude SDK, draft and prerelease assets', () => {
  const data = [release('v0.7.10', ['Aster-0.7.10-macos-arm64.dmg', 'aster_0.7.10_x64-setup.exe']), ...base(),
    release('v9.2.1', ['aster-acp-v9.2.1-macos.tar.gz']),
    release('v0.99.0', ['Aster-0.99.0-macos-arm64.dmg'], { draft: true }),
    release('v0.98.0', ['Aster-0.98.0-macos-arm64.dmg'], { prerelease: true })];
  const selected = selectDownloads(data);
  assert.deepEqual(selected.map(({ version }) => version), ['0.7.10','0.7.9','0.9.0','0.9.0','0.9.0','0.9.0','0.9.0','0.9.0']);
  assert.equal(selected[0].url, `${repository}/releases/download/v0.7.10/Aster-0.7.10-macos-arm64.dmg`);
  assert.equal(selected[1].key, 'desktop.windows');
  assert.equal(selected[1].url, `${repository}/releases/download/v0.7.9/Aster-0.7.9-windows-x64-setup.exe`);
  assert.equal(selected[2].key, 'cli.macos');
  assert.equal(selected[3].key, 'cli.linux-musl');
  assert.equal(selected[4].key, 'cli.linux-musl-arm64');
  assert.equal(selected[5].key, 'cli.linux');
  assert.equal(selected[6].key, 'cli.linux-arm64');
  assert.equal(selected[7].key, 'cli.windows');
  assert.equal(selectDownloads([...base(), release(undefined, ['Aster-0.99.0-macos-arm64.dmg'])])[0].version, '0.7.9');
});

test('retired Studio archives and installers never become Desktop downloads', () => {
  const legacy = [
    release('desktop-stable', ['Aster-darwin-aarch64-v0.11.0.zip']),
    release('v0.6.9', ['Aster-0.6.9-macos-arm64.dmg']),
    release('v0.11.0', ['aster_0.11.0_aarch64.dmg', 'Aster_0.11.0_x64-setup.exe']),
  ];
  assert.throws(() => selectDownloads([...base().slice(1), ...legacy]), /desktop.macos/);
  assert.deepEqual(selectDownloads([...base(), ...legacy]), selectDownloads(base()));
});

test('missing or malformed installation assets refuse rather than selecting another product', () => {
  assert.throws(() => selectDownloads(base().slice(1)), /desktop.macos/);
  const data = base();
  data[0].assets[0].browser_download_url = 'https://github.com.evil.example/installer.dmg';
  assert.throws(() => selectDownloads(data), /Invalid published asset/);
  data[0].assets[0].browser_download_url = `${repository}/releases/download/v0.7.9/Aster-0.7.9-macos-arm64.dmg`;
  data[0].assets[0].state = 'uploading';
  assert.throws(() => selectDownloads(data), /Invalid published asset/);
});

test('real template rendering keeps versions, formats and direct URLs aligned', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'aster-download-build-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  await mkdir(path.join(root, 'content'));
  const downloads = selectDownloads(base());
  await writeFile(path.join(root, 'content/releases.json'), JSON.stringify({ schema: 'aster.web.downloads.v1', downloads }));
  await writeFile(path.join(root, 'content', 'home.html'), '<!doctype html><a href="{{download.desktop.macos.url}}">v{{download.desktop.macos.version}} {{download.desktop.macos.format}}</a>');
  const html = await renderDownloadDocument('home.html', { root });
  assert.ok(html.includes(`${repository}/releases/download/v0.7.9/Aster-0.7.9-macos-arm64.dmg`));
  assert.ok(html.includes('v0.7.9 DMG'));
  downloads[2].version = '0.10.0';
  await writeFile(path.join(root, 'content/releases.json'), JSON.stringify({ schema: 'aster.web.downloads.v1', downloads }));
  await assert.rejects(renderDownloadDocument('home.html', { root }), /missing matching platform archives/);
});

const desktopPackages = [
  'Aster-0.8.0-macos-arm64.dmg', 'Aster-0.8.0-windows-x64-setup.exe',
  'Aster-0.8.0-macos-x64.dmg', 'Aster-0.8.0-windows-arm64-setup.exe',
  'Aster-0.8.0-linux-x64.deb', 'Aster-0.8.0-linux-arm64.deb',
];

test('the original two installers are valid only for 0.7.x Desktop releases', () => {
  const cli = base()[1];
  const historical = release('v0.7.7', ['Aster-0.7.7-macos-arm64.dmg', 'Aster-0.7.7-windows-x64-setup.exe']);
  assert.equal(selectDownloads([historical, cli]).length, 8);
  for (const version of ['0.8.0', '0.10.0', '1.0.0']) {
    const partial = release(`v${version}`, desktopPackages.slice(0, 2).map((name) => name.replace('0.8.0', version)));
    assert.throws(() => selectDownloads([partial, historical, cli]), /missing installer/);
  }
});

test('rendering refuses a 0.8.0 snapshot missing all four new installers', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'aster-release-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  await mkdir(path.join(root, 'content'));
  const complete = selectDownloads([release('v0.8.0', desktopPackages), base()[1]]);
  const downloads = [...complete.slice(0, 2), ...complete.slice(6)];
  await writeFile(path.join(root, 'content/releases.json'), JSON.stringify({ schema: 'aster.web.downloads.v1', downloads }));
  await writeFile(path.join(root, 'content/home.html'), '<!doctype html>{{download.desktop.linux.links}}');
  await assert.rejects(renderDownloadDocument('home.html', { root }), /missing installer/);
});

test('all six signed-release installer names appear in both menus and the download cards', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'aster-release-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  await mkdir(path.join(root, 'content'));
  const template = await readFile(new URL('../content/home.html', import.meta.url));
  await writeFile(path.join(root, 'content/home.html'), template);
  const metadata = [
    release('v0.8.0', [...desktopPackages, 'Aster-0.8.0-macos-arm64.app.tar.gz', 'Other-0.8.0-linux-x64.deb']),
    release('v0.7.7', ['Aster-0.7.7-macos-arm64.dmg', 'Aster-0.7.7-windows-x64-setup.exe']),
    base()[1],
  ];
  const downloads = await refreshDownloads({ metadata, root });
  const desktop = downloads.filter((item) => item.product === 'desktop');
  assert.deepEqual(desktop.map((item) => item.asset), desktopPackages);
  assert.deepEqual(desktop.map((item) => item.arch), ['aarch64', 'x86_64', 'x86_64', 'aarch64', 'x86_64', 'aarch64']);
  const html = await renderDownloadDocument('home.html', { root });
  assert.ok(!html.includes('敬请期待'));
  assert.ok(!html.includes('Other-0.8.0'));
  for (const { url, format } of desktop) {
    assert.equal(html.split(`href="${url}"`).length - 1, 3);
    assert.ok(html.includes(` · ${format}</a>`));
  }
});

test('incomplete or mixed Desktop installer sets cannot publish a six-target page', () => {
  const cli = base()[1];
  assert.throws(() => selectDownloads([release('v0.8.0', desktopPackages.slice(0, -1)), cli]), /missing installer/);
  const prior = release('v0.7.7', ['Aster-0.7.7-macos-arm64.dmg']);
  assert.throws(() => selectDownloads([release('v0.8.0', desktopPackages.slice(1)), prior, cli]), /same release/);
  const invalid = release('v0.8.0', desktopPackages);
  invalid.assets[4].state = 'uploading';
  assert.throws(() => selectDownloads([invalid, cli]), /Invalid published asset/);
});

test('published page snapshots expose exactly the selected stable URLs without browser API requests', async () => {
  const snapshot = JSON.parse(await readFile(new URL('../content/releases.json', import.meta.url), 'utf8'));
  const html = await readFile(new URL('../dist/index.html', import.meta.url), 'utf8');
  const urls = new Set([...html.matchAll(/href="(https:\/\/github.com\/aster-ai-lab\/aster\/releases\/download\/[^" ]+)"/g)].map((match) => match[1]));
  assert.deepEqual([...urls].sort(), snapshot.downloads.map((item) => item.url).sort());
  assert.ok(!html.includes('{{download.'));
});
