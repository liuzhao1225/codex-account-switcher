import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import { repository, validateWindowsFeed } from '../sign-windows-update.mjs';
import { validateMacFeed } from '../prepare-macos-feed.mjs';

const expectedRepository = 'amosnothing/codex-account-switcher';
const pagesBase = 'https://amosnothing.github.io/codex-account-switcher';
const read = file => fs.readFileSync(file, 'utf8');

test('clients and release tooling use the fork update channel consistently', () => {
  assert.equal(repository, expectedRepository);
  const packageScript = read('scripts/package-local-app.sh');
  assert.ok(packageScript.includes(`SUFeedURL -string "${pagesBase}/updates/macos/appcast.xml"`));
  const windows = read('windows/CodexAccountSwitcher.Core/WindowsUpdater.cs');
  assert.ok(windows.includes(`FeedUrl = "${pagesBase}/updates/windows/latest.json"`));
  assert.ok(windows.includes(`Repository = "${expectedRepository}"`));
  assert.ok(read('windows/Directory.Build.props').includes(
    `<RepositoryUrl>https://github.com/${expectedRepository}</RepositoryUrl>`));
});

test('macOS rejects upstream assets in the fork channel', () => {
  const xml = `<rss><enclosure url="https://github.com/${expectedRepository}/releases/download/v1.0.0/Codex-Account-Switcher-macos-arm64.dmg" length="123" sparkle:edSignature="${Buffer.alloc(64).toString('base64')}" /></rss>`;
  validateMacFeed(xml, 'v1.0.0');
  assert.throws(() => validateMacFeed(
    xml.replace(expectedRepository, 'liuzhao1225/codex-account-switcher'), 'v1.0.0'));
});

test('Windows cross-language fixtures remain signed for the fork and reject upstream URLs', () => {
  for (const [file, keyName] of [
    ['windows/CodexAccountSwitcher.Checks/CheckSupport.cs', 'CrossLangPublicKey'],
    ['windows/CodexAccountSwitcher.UiChecks/Program.cs', 'testPubKey'],
  ]) {
    const source = read(file);
    const key = source.match(new RegExp(`${keyName} = "([^"]+)"`))[1];
    const json = source.match(/\{\s*"version": "0\.2\.1",[\s\S]*?"signature": "[^"]+"\s*\}/)[0];
    validateWindowsFeed(json, 'v0.2.1', key);
    assert.throws(() => validateWindowsFeed(
      json.replaceAll(expectedRepository, 'liuzhao1225/codex-account-switcher'), 'v0.2.1', key),
    /URLs do not match/);
  }
});
