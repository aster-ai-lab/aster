import { readFile, writeFile } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import path from 'node:path';

const webRoot = fileURLToPath(new URL('../', import.meta.url));
export const repository = 'https://github.com/aster-ai-lab/aster';
// These artifact names are the existing desktop/CLI publishers' contracts.
export const targets = [
  {
    key: 'desktop.macos', product: 'desktop', platform: 'macos', arch: 'aarch64', label: 'Apple 芯片',
    formats: [['Aster-', '-macos-arm64.dmg', 'DMG']],
  },
  {
    key: 'desktop.windows', product: 'desktop', platform: 'windows', arch: 'x86_64', label: 'x64',
    formats: [['Aster-', '-windows-x64-setup.exe', 'EXE']],
  },
  {
    key: 'desktop.macos-x64', product: 'desktop', platform: 'macos', arch: 'x86_64', label: 'Intel x64', extended: true,
    formats: [['Aster-', '-macos-x64.dmg', 'DMG']],
  },
  {
    key: 'desktop.windows-arm64', product: 'desktop', platform: 'windows', arch: 'aarch64', label: 'ARM64', extended: true,
    formats: [['Aster-', '-windows-arm64-setup.exe', 'EXE']],
  },
  {
    key: 'desktop.linux', product: 'desktop', platform: 'linux', arch: 'x86_64', label: 'x64', extended: true,
    formats: [['Aster-', '-linux-x64.deb', 'DEB']],
  },
  {
    key: 'desktop.linux-arm64', product: 'desktop', platform: 'linux', arch: 'aarch64', label: 'ARM64', extended: true,
    formats: [['Aster-', '-linux-arm64.deb', 'DEB']],
  },
  { key: 'cli.macos', product: 'cli', platform: 'macos', arch: 'release archive', formats: [['aster-cli-v', '-macos.tar.gz', 'TAR.GZ']] },
  { key: 'cli.linux-musl', product: 'cli', platform: 'linux-musl', arch: 'x86_64 static musl', formats: [['aster-cli-v', '-linux-musl.tar.gz', 'TAR.GZ']] },
  { key: 'cli.linux-musl-arm64', product: 'cli', platform: 'linux-musl-arm64', arch: 'aarch64 static musl', formats: [['aster-cli-v', '-linux-musl-arm64.tar.gz', 'TAR.GZ']] },
  { key: 'cli.linux', product: 'cli', platform: 'linux', arch: 'x86_64', formats: [['aster-cli-v', '-linux.tar.gz', 'TAR.GZ']] },
  { key: 'cli.linux-arm64', product: 'cli', platform: 'linux-arm64', arch: 'aarch64', formats: [['aster-cli-v', '-linux-arm64.tar.gz', 'TAR.GZ']] },
  { key: 'cli.windows', product: 'cli', platform: 'windows', arch: 'release archive', formats: [['aster-cli-v', '-windows.zip', 'ZIP']] },
];

function versionParts(value) {
  if (!/^\d+\.\d+\.\d+$/.test(value)) return null;
  const parts = value.split('.').map(Number);
  return parts.every(Number.isSafeInteger) ? parts : null;
}

function newer(a, b) {
  for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] > b[i];
  return false;
}

export function selectDownloads(releases) {
  if (!Array.isArray(releases)) throw new Error('Release metadata must be an array');
  const downloads = targets.map((target) => {
    let selected;
    let selectedVersion;
    for (const release of releases) {
      if (release.draft !== false || release.prerelease !== false || !release.published_at) continue;
      for (const [prefix, suffix, format] of target.formats) {
        for (const asset of release.assets) {
          if (!asset.name.startsWith(prefix) || !asset.name.endsWith(suffix)) continue;
          const version = asset.name.slice(prefix.length, -suffix.length);
          const parts = versionParts(version);
          if (!parts || (target.product === 'desktop' && newer(target.extended ? [0, 8, 0] : [0, 7, 0], parts))) continue;
          const versionTag = `${target.product === 'cli' ? 'aster-cli-v' : 'v'}${version}`;
          if (release.tag_name !== versionTag) continue;
          const url = `${repository}/releases/download/${release.tag_name}/${asset.name}`;
          if (asset.state !== 'uploaded' || !(asset.size > 0) || asset.browser_download_url !== url) throw new Error(`Invalid published asset: ${target.key}: ${asset.name}`);
          if (!selected || newer(parts, selectedVersion)) {
            selectedVersion = parts;
            selected = { key: target.key, product: target.product, platform: target.platform, arch: target.arch, version, format, tag: release.tag_name, asset: asset.name, url };
          }
        }
      }
    }
    if (!selected && !target.extended) throw new Error(`No published stable installation asset: ${target.key}`);
    return selected;
  }).filter(Boolean);
  checkTargets(downloads);
  return downloads;
}

function checkTargets(downloads) {
  const desktop = downloads.filter((item) => item.product === 'desktop');
  // Only 0.7.x shipped the original two-target matrix. Missing 0.8+ packages must fail closed.
  const legacy = desktop.length === 2 && desktop.every(({ version }) => {
    const parts = versionParts(version);
    return parts && parts[0] === 0 && parts[1] === 7;
  });
  const expected = legacy ? targets.filter((target) => !target.extended) : targets;
  if (downloads.length !== expected.length || downloads.some((item, index) => item.key !== expected[index].key)) {
    throw new Error('Invalid download snapshot target order or missing installer');
  }
  if (desktop.length > 2 && new Set(desktop.map((item) => item.version)).size !== 1) {
    throw new Error('Desktop installers must belong to the same release');
  }
  if (new Set(downloads.filter((item) => item.product === 'cli').map((item) => item.version)).size !== 1) {
    throw new Error('Latest CLI release is missing matching platform archives');
  }
  return expected;
}

function desktopLinks(platform, downloads, expected) {
  const links = [];
  let release;
  for (const [index, target] of expected.entries()) {
    if (target.product !== 'desktop' || target.platform !== platform) continue;
    const { version, url } = downloads[index];
    const [prefix, suffix, format] = target.formats[0];
    if (!versionParts(version) || url !== `${repository}/releases/download/v${version}/${prefix}${version}${suffix}`) {
      throw new Error(`Invalid desktop snapshot: ${target.key}`);
    }
    release = version;
    links.push(`<a href="${url}" aria-label="下载 Aster ${platform} ${target.label} ${format}">${target.label} · ${format}</a>`);
  }
  if (!links.length) return '<span class="platform-meta">敬请期待</span>';
  return `<span class="platform-meta">v${release}</span><span class="download-action">${links.join('')}</span>`;
}

export async function refreshDownloads({ metadata, root = webRoot } = {}) {
  const pages = metadata ?? JSON.parse(execFileSync('gh', ['api', 'repos/aster-ai-lab/aster/releases', '--paginate', '--slurp'], { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 }));
  const releases = Array.isArray(pages[0]) ? pages.flat() : pages;
  const downloads = selectDownloads(releases);
  await writeFile(path.join(root, 'content/releases.json'), JSON.stringify({ schema: 'aster.web.downloads.v1', downloads }, null, 2) + '\n');
  return downloads;
}

export async function renderDownloadDocument(source, { root = webRoot } = {}) {
  const snapshot = JSON.parse(await readFile(path.join(root, 'content/releases.json'), 'utf8'));
  if (snapshot.schema !== 'aster.web.downloads.v1') throw new Error('Invalid download snapshot schema');
  const expected = checkTargets(snapshot.downloads);
  const values = new Map(snapshot.downloads.flatMap((item) => ['url','version','format'].map((field) => [`download.${item.key}.${field}`, item[field]])));
  for (const platform of ['macos', 'windows', 'linux']) {
    values.set(`download.desktop.${platform}.links`, desktopLinks(platform, snapshot.downloads, expected));
  }
  const template = await readFile(path.join(root, 'content', source), 'utf8');
  const html = template.replace(/\{\{([^{}]+)\}\}/g, (_, key) => {
    if (!values.has(key)) throw new Error(`Unknown download placeholder: ${key}`);
    return values.get(key);
  });
  return html.replace('<!doctype html>', '<!doctype html>\n<!-- Generated from content/' + source + ' and releases.json by Astro. -->');
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  const args = process.argv.slice(2);
  let metadataFile;
  for (let index = 0; index < args.length; index++) {
    if (args[index] === '--metadata' && args[index + 1] && !args[index + 1].startsWith('--')) metadataFile = args[++index];
    else if (!['--refresh', '--check'].includes(args[index])) throw new Error('Usage: build_releases.mjs [--refresh] [--check] [--metadata file]');
  }
  if (args.includes('--refresh')) {
    await refreshDownloads({ metadata: metadataFile ? JSON.parse(await readFile(metadataFile, 'utf8')) : undefined });
  }
  await renderDownloadDocument('home.html');
  const snapshot = JSON.parse(await readFile(path.join(webRoot, 'content/releases.json'), 'utf8'));
  process.stdout.write(JSON.stringify(snapshot.downloads.map(({ key, version, tag }) => ({ key, version, tag }))) + '\n');
}
