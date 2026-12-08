import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import vm from "node:vm";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const script = fs.readFileSync(path.join(root, "site/app.js"), "utf8");
function pages(directory) {
  return fs.readdirSync(directory, { withFileTypes: true }).flatMap(entry => {
    const file = path.join(directory, entry.name);
    return entry.isDirectory() ? pages(file) : entry.name === "index.html" ? [file] : [];
  });
}
function redirect(html, query) {
  const canonical = html.match(/rel="canonical" href="([^"]+)"/)[1];
  const location = new URL(`${canonical}${query}`);
  const language = html.match(/<html lang="([^"]+)"/)[1];
  let destination;
  vm.runInNewContext(script, {
    URL, URLSearchParams,
    document: {
      documentElement: { lang: language, dataset: {} },
      querySelector(selector) {
        const target = selector.match(/hreflang="([^"]+)"/)?.[1];
        const href = target && html.match(new RegExp(`rel="alternate" hreflang="${target}" href="([^"]+)"`))?.[1];
        return href ? { href } : null;
      },
    },
    window: {
      location: { href: location.href, search: location.search, hash: location.hash, replace: url => { destination = String(url); } },
      matchMedia: () => ({ matches: false, addEventListener() {} }),
    },
    localStorage: { getItem: () => null },
  });
  return destination;
}

test("legacy language links use each page's real translated URL, preserving query and fragment", () => {
  for (const file of pages(path.join(root, "site"))) {
    const html = fs.readFileSync(file, "utf8");
    const chinese = html.includes('<html lang="zh-CN">');
    const target = chinese ? "en" : "zh-CN";
    const alternate = html.match(new RegExp(`rel="alternate" hreflang="${target}" href="([^"]+)"`))[1];
    for (const queryLanguage of chinese ? ["en", "EN"] : ["zh", "zh-cn", "zh-CN"]) {
      assert.equal(redirect(html, `?lang=${queryLanguage}&utm_source=guide#main`), `${alternate}?utm_source=guide#main`, file);
    }
  }
});

test("same-language, missing and unsupported language parameters do not redirect", () => {
  for (const file of pages(path.join(root, "site"))) {
    const html = fs.readFileSync(file, "utf8");
    const current = html.includes('<html lang="zh-CN">') ? "zh" : "en";
    for (const query of ["", "?lang=fr", `?lang=${current}`]) assert.equal(redirect(html, query), undefined, file);
  }
});

test("all site pages share unified cache keys, anti-FOUC theme init, and valid relative assets", () => {
  const siteRoot = path.join(root, "site");
  const cssVersions = new Set();
  const jsVersions = new Set();

  for (const file of pages(siteRoot)) {
    const html = fs.readFileSync(file, "utf8");
    const cssMatch = html.match(/styles\.css\?v=([^"]+)/);
    const jsMatch = html.match(/app\.js\?v=([^"]+)/);
    assert.ok(cssMatch, `Missing styles.css version in ${file}`);
    assert.ok(jsMatch, `Missing app.js version in ${file}`);
    cssVersions.add(cssMatch[1]);
    jsVersions.add(jsMatch[1]);

    const themeIdx = html.indexOf('localStorage.getItem("site-theme")');
    const cssIdx = html.indexOf("styles.css?v=");
    assert.ok(themeIdx > 0 && themeIdx < cssIdx, `Anti-FOUC script must precede stylesheet in ${file}`);

    for (const match of html.matchAll(/\b(?:href|src)="([^"]+)"/g)) {
      const ref = match[1];
      if (/^(?:https?:|mailto:|#)/.test(ref)) continue;
      const clean = ref.split(/[?#]/)[0];
      if (!clean) continue;
      const resolved = path.resolve(path.dirname(file), clean);
      const exists = fs.existsSync(resolved) || fs.existsSync(path.join(resolved, "index.html"));
      assert.ok(exists, `Broken relative link "${ref}" in ${path.relative(root, file)}`);
    }
  }

  assert.equal(cssVersions.size, 1, `Expected 1 unified CSS version, found: ${[...cssVersions].join(", ")}`);
  assert.equal(jsVersions.size, 1, `Expected 1 unified JS version, found: ${[...jsVersions].join(", ")}`);
});
