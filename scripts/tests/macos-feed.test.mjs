import assert from 'node:assert/strict';
import test from 'node:test';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {
  latestMacRelease,
  legacyMacAssetName,
  macAssetName,
  macReleaseAssetName,
  prepareMacFeed,
  validateMacFeed,
} from '../prepare-macos-feed.mjs';

const mac = (tag, extra = {}, dmg = macAssetName) => ({ tag_name: tag, draft: false, prerelease: false,
  assets: [{ name: 'appcast.xml' }, { name: dmg }], ...extra });
const signature = Buffer.alloc(64).toString('base64');
const feed = (tag, dmg = macAssetName) => `<rss><channel><item><enclosure url="https://github.com/liuzhao1225/codex-account-switcher/releases/download/${tag}/${dmg}" length="123" sparkle:edSignature="${signature}" /></item></channel></rss>`;

test('macOS ignores newer Windows releases, drafts, previews and incomplete releases', () => {
  const releases = [mac('windows-v99.0.0'), mac('macos-v3.0.0', { draft: true }),
    mac('macos-v2.0.0', { prerelease: true }), mac('macos-v1.2.0', { assets: [] }),
    mac('macos-v1.0.9', {}, legacyMacAssetName), mac('macos-v1.0.10', {}, legacyMacAssetName), mac('v0.9.0')];
  assert.equal(latestMacRelease(releases).tag_name, 'macos-v1.0.10');
  assert.equal(latestMacRelease([mac('v0.1.10', {}, legacyMacAssetName)]).tag_name, 'v0.1.10');
  assert.equal(latestMacRelease([mac('v0.2.5')]).tag_name, 'v0.2.5');
});

test('feed validation rejects another platform, unsigned assets, mismatched DMG names, and mixed enclosures', () => {
  validateMacFeed(feed('macos-v1.0.0', legacyMacAssetName), 'macos-v1.0.0', legacyMacAssetName);
  validateMacFeed(feed('v0.2.5', macAssetName), 'v0.2.5', macAssetName);
  assert.throws(() => validateMacFeed(feed('v0.2.5', legacyMacAssetName), 'v0.2.5', macAssetName));
  assert.throws(() => validateMacFeed(feed('v0.2.4', macAssetName), 'v0.2.4', legacyMacAssetName));
  assert.throws(() => validateMacFeed(feed('windows-v9.0.0'), 'macos-v1.0.0'));
  assert.throws(() => validateMacFeed(feed('macos-v1.0.0').replace('sparkle:edSignature', 'signature'), 'macos-v1.0.0'));
  assert.throws(() => validateMacFeed(feed('macos-v1.0.0').replace('liuzhao1225/', 'other/'), 'macos-v1.0.0'));
  assert.throws(() => validateMacFeed(feed('macos-v1.0.0').replace('length="123"', 'length="0"'), 'macos-v1.0.0'));
  assert.throws(() => validateMacFeed(feed('macos-v1.0.0') + '<enclosure url="other.exe"/>', 'macos-v1.0.0'));
});

test('site deployment searches beyond 100 Windows releases and copies the Mac feed unchanged', async () => {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), 'switcher-feed-'));
  const output = path.join(directory, 'updates', 'appcast.xml');
  const requests = [];
  try {
    const tag = await prepareMacFeed(async url => {
      requests.push(url);
      if (url.endsWith('&page=1')) return { ok: true, json: async () => Array.from({ length: 100 }, () => mac('windows-v99.0.0')) };
      if (url.endsWith('&page=2')) return { ok: true, json: async () => [mac('macos-v1.0.0', {}, legacyMacAssetName)] };
      assert.ok(url.endsWith('/macos-v1.0.0/appcast.xml'));
      return { ok: true, text: async () => feed('macos-v1.0.0', legacyMacAssetName) };
    }, output);
    assert.equal(tag, 'macos-v1.0.0');
    assert.equal(requests.length, 3);
    assert.equal(await fs.readFile(output, 'utf8'), feed('macos-v1.0.0', legacyMacAssetName));
  } finally { await fs.rm(directory, { recursive: true, force: true }); }
});

test('prepareMacFeed requires the appcast enclosure to match the release DMG asset', async () => {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), 'switcher-feed-universal-'));
  const output = path.join(directory, 'updates', 'appcast.xml');
  try {
    const releases = [mac('v0.2.5', {}, macAssetName)];
    assert.equal(macReleaseAssetName(releases[0]), macAssetName);
    await assert.rejects(
      prepareMacFeed(async () => ({ ok: true, text: async () => feed('v0.2.5', legacyMacAssetName) }), output, releases),
      /signed macOS DMG/,
    );
    const tag = await prepareMacFeed(
      async () => ({ ok: true, text: async () => feed('v0.2.5', macAssetName) }),
      output,
      releases,
    );
    assert.equal(tag, 'v0.2.5');
    assert.equal(await fs.readFile(output, 'utf8'), feed('v0.2.5', macAssetName));
  } finally { await fs.rm(directory, { recursive: true, force: true }); }
});

test('unified releases win equal-version ties over historical platform releases', () => {
  assert.equal(latestMacRelease([mac('macos-v0.1.11', {}, legacyMacAssetName), mac('v0.1.11', {}, legacyMacAssetName)]).tag_name, 'v0.1.11');
  assert.equal(latestMacRelease([mac('v0.1.12'), mac('macos-v0.1.11', {}, legacyMacAssetName)]).tag_name, 'v0.1.12');
  validateMacFeed(feed('v0.1.12'), 'v0.1.12');
});
