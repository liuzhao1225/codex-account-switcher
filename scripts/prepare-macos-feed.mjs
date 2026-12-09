import fs from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { repository } from './sign-windows-update.mjs';
import { compareSemverTags, fetchPublishedReleases } from './prepare-feeds.mjs';

export const macAssetName = 'Codex-Account-Switcher-macos-universal.dmg';
export const legacyMacAssetName = 'Codex-Account-Switcher-macos-arm64.dmg';

export function macReleaseAssetName(release) {
  const names = new Set((release.assets ?? []).map(asset => asset.name));
  if (names.has(macAssetName)) return macAssetName;
  if (names.has(legacyMacAssetName)) return legacyMacAssetName;
  return null;
}

export function latestMacRelease(releases) {
  return releases.filter(release => {
    // Unified v* releases and historical macos-v* releases carry a signed Mac feed.
    return !release.draft && !release.prerelease &&
      /^(macos-)?v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(release.tag_name) &&
      release.assets.some(asset => asset.name === 'appcast.xml') &&
      macReleaseAssetName(release) !== null;
  }).sort((a, b) => {
    const versionOrder = compareSemverTags(a.tag_name, b.tag_name, /^(macos-)?v/);
    if (versionOrder !== 0) return versionOrder;
    return Number(b.tag_name.startsWith('v')) - Number(a.tag_name.startsWith('v'));
  })[0];
}

export function validateMacFeed(xml, tag, expectedAssetName = null) {
  const allowedAssets = expectedAssetName ? [expectedAssetName] : [macAssetName, legacyMacAssetName];
  const expectedUrls = new Set(
    allowedAssets.map(name => `https://github.com/${repository}/releases/download/${tag}/${name}`),
  );
  const enclosures = [...xml.matchAll(/<enclosure\b[^>]*>/g)].map(match => match[0]);
  const attributes = new Map(
    [...(enclosures[0] ?? '').matchAll(/\s([\w:-]+)="([^"]*)"/g)].map(([, name, value]) => [name, value]),
  );
  const url = attributes.get('url') ?? '';
  const signature = attributes.get('sparkle:edSignature') ?? '';
  const size = Number(attributes.get('length'));
  if (!/^(macos-)?v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(tag) || !xml.includes('<rss') || enclosures.length !== 1 ||
      !expectedUrls.has(url) || !/^[A-Za-z0-9+/]{86}==$/.test(signature) ||
      !Number.isSafeInteger(size) || size <= 0) {
    throw new Error('The macOS feed must contain exactly its signed macOS DMG.');
  }
  return { signature, size };
}

export async function syncMacSiteDownloads(siteDir, tag, assetName) {
  const downloadPattern = new RegExp(
    `https://github\\.com/${repository.replace('/', '\\/')}/releases/(?:latest/download|download/(?:macos-)?v\\d+\\.\\d+\\.\\d+)/Codex-Account-Switcher-macos-(?:universal|arm64)\\.dmg(\\.sha256)?`,
    'g',
  );
  const labelPattern = />Codex-Account-Switcher-macos-(?:universal|arm64)\.dmg</g;
  const targetBase = `https://github.com/${repository}/releases/download/${tag}/${assetName}`;

  let updatedFiles = 0;
  async function walk(directory) {
    const entries = await fs.readdir(directory, { withFileTypes: true });
    for (const entry of entries) {
      const fullPath = path.join(directory, entry.name);
      if (entry.isDirectory()) {
        await walk(fullPath);
      } else if (entry.name.endsWith('.html') || entry.name.endsWith('.js')) {
        const original = await fs.readFile(fullPath, 'utf8');
        const updated = original
          .replace(downloadPattern, (_, suffix = '') => `${targetBase}${suffix}`)
          .replace(labelPattern, `>${assetName}<`);
        if (updated !== original) {
          await fs.writeFile(fullPath, updated);
          updatedFiles += 1;
        }
      }
    }
  }
  await walk(siteDir);
  return updatedFiles;
}

export async function prepareMacFeed(
  fetcher = fetch,
  output = 'site/updates/macos/appcast.xml',
  releases = null,
  { siteDir = null } = {},
) {
  const publishedReleases = releases ?? (await fetchPublishedReleases(fetcher));
  const release = latestMacRelease(publishedReleases);
  if (!release) throw new Error('No published macOS release with a signed feed was found.');
  const assetName = macReleaseAssetName(release);
  // Construct a platform-specific asset URL; never follow the repository-wide Latest alias.
  const response = await fetcher(`https://github.com/${repository}/releases/download/${release.tag_name}/appcast.xml`, {
    signal: AbortSignal.timeout(30000),
  });
  if (!response.ok) throw new Error(`macOS feed download failed: ${response.status}`);
  const xml = await response.text();
  validateMacFeed(xml, release.tag_name, assetName);
  await fs.mkdir(new URL('.', pathToFileURL(output)), { recursive: true });
  await fs.writeFile(output, xml); // Preserve the release's original signature and contents.
  if (siteDir) {
    await syncMacSiteDownloads(siteDir, release.tag_name, assetName);
  }
  return release.tag_name;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  console.log(`macOS update feed: ${await prepareMacFeed()}`);
}
