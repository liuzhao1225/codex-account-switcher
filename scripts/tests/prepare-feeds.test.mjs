import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { prepareFeeds } from '../prepare-feeds.mjs';
import { signWindowsUpdate, windowsAssetName } from '../sign-windows-update.mjs';

function generateKeyPair() {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  return {
    privateKeyPem: privateKey.export({ type: 'pkcs8', format: 'pem' }),
    publicKeySpkiBase64: publicKey.export({ type: 'spki', format: 'der' }).toString('base64'),
  };
}

const signature = Buffer.alloc(64).toString('base64');
const macFeedXml = (tag, dmg = 'Codex-Account-Switcher-macos-universal.dmg') =>
  `<rss><channel><item><enclosure url="https://github.com/liuzhao1225/codex-account-switcher/releases/download/${tag}/${dmg}" length="123" sparkle:edSignature="${signature}" /></item></channel></rss>`;

const unifiedRelease = (tag, assets) => ({
  tag_name: tag,
  draft: false,
  prerelease: false,
  assets,
});

test('prepareFeeds fetches multi-page GitHub releases once for both macOS and Windows feeds', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'switcher-prepare-feeds-'));
  const { privateKeyPem, publicKeySpkiBase64 } = generateKeyPair();
  try {
    await fs.writeFile(path.join(dir, windowsAssetName), Buffer.from('win-installer-bytes'));
    const signedFeedPath = await signWindowsUpdate(dir, 'v0.3.0', privateKeyPem, publicKeySpkiBase64);
    const windowsJson = await fs.readFile(signedFeedPath, 'utf8');

    const macOutput = path.join(dir, 'site', 'updates', 'macos', 'appcast.xml');
    const windowsOutput = path.join(dir, 'site', 'updates', 'windows', 'latest.json');
    const requestedUrls = [];

    const page1 = Array.from({ length: 100 }, (_, i) =>
      unifiedRelease(`v0.1.${i}`, [{ name: windowsAssetName }]),
    );
    const page2 = [
      unifiedRelease('macos-v0.2.5', [
        { name: 'appcast.xml' },
        { name: 'Codex-Account-Switcher-macos-arm64.dmg' },
      ]),
      unifiedRelease('v0.3.0', [
        { name: 'appcast.xml' },
        { name: 'Codex-Account-Switcher-macos-universal.dmg' },
        { name: 'windows-update.json' },
        { name: windowsAssetName },
      ]),
    ];

    const result = await prepareFeeds({
      fetcher: async url => {
        requestedUrls.push(url);
        if (url.endsWith('per_page=100&page=1')) return { ok: true, json: async () => page1 };
        if (url.endsWith('per_page=100&page=2')) return { ok: true, json: async () => page2 };
        if (url.endsWith('/v0.3.0/appcast.xml')) return { ok: true, text: async () => macFeedXml('v0.3.0') };
        if (url.endsWith('/v0.3.0/windows-update.json')) return { ok: true, text: async () => windowsJson };
        throw new Error(`Unexpected request: ${url}`);
      },
      macOutput,
      windowsOutput,
      publicKeySpkiBase64,
    });

    assert.deepEqual(result, { mac: 'v0.3.0', windows: 'v0.3.0' });
    assert.deepEqual(requestedUrls, [
      'https://api.github.com/repos/liuzhao1225/codex-account-switcher/releases?per_page=100&page=1',
      'https://api.github.com/repos/liuzhao1225/codex-account-switcher/releases?per_page=100&page=2',
      'https://github.com/liuzhao1225/codex-account-switcher/releases/download/v0.3.0/appcast.xml',
      'https://github.com/liuzhao1225/codex-account-switcher/releases/download/v0.3.0/windows-update.json',
    ]);
    assert.equal(await fs.readFile(macOutput, 'utf8'), macFeedXml('v0.3.0'));
    assert.equal(await fs.readFile(windowsOutput, 'utf8'), windowsJson);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('prepareFeeds still writes appcast.xml when no Windows feed manifest exists', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'switcher-prepare-feeds-nowin-'));
  const { publicKeySpkiBase64 } = generateKeyPair();
  try {
    const macOutput = path.join(dir, 'site', 'updates', 'macos', 'appcast.xml');
    const windowsOutput = path.join(dir, 'site', 'updates', 'windows', 'latest.json');
    const requestedUrls = [];

    const result = await prepareFeeds({
      fetcher: async url => {
        requestedUrls.push(url);
        if (url.endsWith('per_page=100&page=1')) {
          return {
            ok: true,
            json: async () => [
              unifiedRelease('macos-v0.2.0', [
                { name: 'appcast.xml' },
                { name: 'Codex-Account-Switcher-macos-arm64.dmg' },
              ]),
            ],
          };
        }
        if (url.endsWith('/macos-v0.2.0/appcast.xml')) {
          return { ok: true, text: async () => macFeedXml('macos-v0.2.0', 'Codex-Account-Switcher-macos-arm64.dmg') };
        }
        throw new Error(`Unexpected request: ${url}`);
      },
      macOutput,
      windowsOutput,
      publicKeySpkiBase64,
    });

    assert.deepEqual(result, { mac: 'macos-v0.2.0', windows: null });
    assert.equal(requestedUrls.length, 2);
    assert.equal(await fs.readFile(macOutput, 'utf8'), macFeedXml('macos-v0.2.0', 'Codex-Account-Switcher-macos-arm64.dmg'));
    await assert.rejects(fs.access(windowsOutput));
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('prepareFeeds pins site HTML and JS macOS download links to the published release asset for both arm64 and universal inventories', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'switcher-prepare-feeds-site-'));
  const siteDir = path.join(dir, 'site');
  const htmlPath = path.join(siteDir, 'about', 'index.html');
  const jsPath = path.join(siteDir, 'app.js');
  const macOutput = path.join(siteDir, 'updates', 'macos', 'appcast.xml');
  const windowsOutput = path.join(siteDir, 'updates', 'windows', 'latest.json');
  const { publicKeySpkiBase64 } = generateKeyPair();
  const initialHtml = `<a href="https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-universal.dmg">Codex-Account-Switcher-macos-universal.dmg</a><a href="https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-universal.dmg.sha256">SHA</a>`;
  const initialJs = `const mac = "https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-universal.dmg"; const sha = "https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-universal.dmg.sha256";`;
  try {
    await fs.mkdir(path.dirname(htmlPath), { recursive: true });
    await fs.writeFile(htmlPath, initialHtml);
    await fs.writeFile(jsPath, initialJs);

    // 1. Before universal release publishes: latest release only has arm64 DMG.
    const arm64Result = await prepareFeeds({
      fetcher: async url => {
        if (url.endsWith('per_page=100&page=1')) {
          return {
            ok: true,
            json: async () => [
              unifiedRelease('v0.2.4', [
                { name: 'appcast.xml' },
                { name: 'Codex-Account-Switcher-macos-arm64.dmg' },
              ]),
            ],
          };
        }
        if (url.endsWith('/v0.2.4/appcast.xml')) {
          return { ok: true, text: async () => macFeedXml('v0.2.4', 'Codex-Account-Switcher-macos-arm64.dmg') };
        }
        throw new Error(`Unexpected URL: ${url}`);
      },
      macOutput,
      windowsOutput,
      siteDir,
      publicKeySpkiBase64,
    });
    assert.deepEqual(arm64Result, { mac: 'v0.2.4', windows: null });
    const arm64Html = await fs.readFile(htmlPath, 'utf8');
    const arm64Js = await fs.readFile(jsPath, 'utf8');
    assert.ok(arm64Html.includes('releases/download/v0.2.4/Codex-Account-Switcher-macos-arm64.dmg'));
    assert.ok(arm64Html.includes('releases/download/v0.2.4/Codex-Account-Switcher-macos-arm64.dmg.sha256'));
    assert.ok(arm64Html.includes('>Codex-Account-Switcher-macos-arm64.dmg<'));
    assert.ok(!arm64Html.includes('macos-universal.dmg'));
    assert.ok(arm64Js.includes('releases/download/v0.2.4/Codex-Account-Switcher-macos-arm64.dmg'));
    assert.ok(arm64Js.includes('releases/download/v0.2.4/Codex-Account-Switcher-macos-arm64.dmg.sha256'));

    // 2. After universal release publishes: latest release has universal DMG.
    const universalResult = await prepareFeeds({
      fetcher: async url => {
        if (url.endsWith('per_page=100&page=1')) {
          return {
            ok: true,
            json: async () => [
              unifiedRelease('v0.2.5', [
                { name: 'appcast.xml' },
                { name: 'Codex-Account-Switcher-macos-universal.dmg' },
              ]),
            ],
          };
        }
        if (url.endsWith('/v0.2.5/appcast.xml')) {
          return { ok: true, text: async () => macFeedXml('v0.2.5', 'Codex-Account-Switcher-macos-universal.dmg') };
        }
        throw new Error(`Unexpected URL: ${url}`);
      },
      macOutput,
      windowsOutput,
      siteDir,
      publicKeySpkiBase64,
    });
    assert.deepEqual(universalResult, { mac: 'v0.2.5', windows: null });
    const universalHtml = await fs.readFile(htmlPath, 'utf8');
    const universalJs = await fs.readFile(jsPath, 'utf8');
    assert.ok(universalHtml.includes('releases/download/v0.2.5/Codex-Account-Switcher-macos-universal.dmg'));
    assert.ok(universalHtml.includes('releases/download/v0.2.5/Codex-Account-Switcher-macos-universal.dmg.sha256'));
    assert.ok(universalHtml.includes('>Codex-Account-Switcher-macos-universal.dmg<'));
    assert.ok(!universalHtml.includes('macos-arm64.dmg'));
    assert.ok(universalJs.includes('releases/download/v0.2.5/Codex-Account-Switcher-macos-universal.dmg'));
    assert.ok(universalJs.includes('releases/download/v0.2.5/Codex-Account-Switcher-macos-universal.dmg.sha256'));
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});
