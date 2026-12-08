const root = document.documentElement;
const themeButton = document.querySelector("[data-theme-toggle]");
const colorPreference = window.matchMedia("(prefers-color-scheme: dark)");
const requestedLanguage = new URLSearchParams(window.location.search).get("lang")?.toLowerCase();

const targetLanguage = requestedLanguage === "zh" || requestedLanguage === "zh-cn"
  ? "zh-CN" : requestedLanguage === "en" ? "en" : null;
if (targetLanguage && root.lang.toLowerCase() !== targetLanguage.toLowerCase()) {
  const alternate = document.querySelector(`link[rel="alternate"][hreflang="${targetLanguage}"]`);
  if (alternate) {
    const target = new URL(alternate.href);
    target.search = window.location.search;
    target.searchParams.delete("lang");
    target.hash = window.location.hash;
    window.location.replace(target);
  }
}

const isChinese = root.lang.toLowerCase() === "zh-cn";

function currentTheme() {
  const savedTheme = root.dataset.theme;
  if (savedTheme === "light" || savedTheme === "dark") {
    return savedTheme;
  }
  return colorPreference.matches ? "dark" : "light";
}

function updateThemeLabel() {
  if (!themeButton) return;
  const nextTheme = currentTheme() === "dark" ? "light" : "dark";
  const labels = isChinese
    ? { light: "浅色", dark: "深色" }
    : { light: "Light", dark: "Dark" };
  const actionLabel = isChinese
    ? `切换到${labels[nextTheme]}模式`
    : `Switch to ${labels[nextTheme].toLowerCase()} mode`;
  themeButton.dataset.nextTheme = nextTheme;
  themeButton.setAttribute("aria-label", actionLabel);
  themeButton.setAttribute("title", actionLabel);
}

try {
  const savedTheme = localStorage.getItem("site-theme");
  if (savedTheme === "light" || savedTheme === "dark") {
    root.dataset.theme = savedTheme;
  }
} catch (_) {}

themeButton?.addEventListener("click", () => {
  const nextTheme = currentTheme() === "dark" ? "light" : "dark";
  root.dataset.theme = nextTheme;
  try { localStorage.setItem("site-theme", nextTheme); } catch (_) {}
  updateThemeLabel();
});

colorPreference.addEventListener("change", updateThemeLabel);
updateThemeLabel();

function detectPlatform() {
  if (typeof navigator === "undefined") return null;
  const raw = (navigator.userAgentData?.platform || navigator.platform || navigator.userAgent || "").toLowerCase();
  if (raw.includes("win")) return "windows";
  if (raw.includes("mac")) return "mac";
  return null;
}

const detectedOS = detectPlatform();

// 1. Instant navigation: Speculation Rules prerender (Chrome/Edge) + pointerenter/touchstart prefetch fallback.
if (typeof document.createElement === "function" && document.head) {
  if (typeof HTMLScriptElement !== "undefined" && typeof HTMLScriptElement.supports === "function"
      && HTMLScriptElement.supports("speculationrules")) {
    const rules = document.createElement("script");
    rules.type = "speculationrules";
    rules.textContent = JSON.stringify({
      prerender: [{
        where: {
          and: [
            { href_matches: "/*" },
            { not: { selector_matches: "[download], [data-no-prerender]" } }
          ]
        },
        eagerness: "moderate"
      }]
    });
    document.head.appendChild(rules);
  } else if (typeof document.addEventListener === "function") {
    const prefetched = new Set();
    const prefetchLink = (event) => {
      const anchor = event.target?.closest?.("a[href]");
      if (!anchor || anchor.hasAttribute("download")) return;
      let url;
      try { url = new URL(anchor.href, window.location.href); } catch (_) { return; }
      if (url.origin !== window.location.origin) return;
      if (url.pathname === window.location.pathname && url.search === window.location.search) return;
      const key = `${url.origin}${url.pathname}${url.search}`;
      if (prefetched.has(key)) return;
      prefetched.add(key);
      const link = document.createElement("link");
      link.rel = "prefetch";
      link.as = "document";
      link.href = key;
      document.head.appendChild(link);
    };
    document.addEventListener("pointerenter", prefetchLink, { capture: true, passive: true });
    document.addEventListener("touchstart", prefetchLink, { capture: true, passive: true });
    document.addEventListener("focusin", prefetchLink, { capture: true, passive: true });
  }
}

// 2. OS-aware download CTA prioritization & direct header download link.
if (typeof document.querySelectorAll === "function") {
  const RELEASE_URLS = {
    mac: "https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-arm64.dmg",
    windows: "https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe"
  };

  if (detectedOS) {
    const headerDownload = document.querySelector("[data-header-download]");
    if (headerDownload) {
      headerDownload.href = RELEASE_URLS[detectedOS];
      const title = isChinese
        ? (detectedOS === "windows" ? "直接下载 Windows 版（最新）" : "直接下载 Mac 版（最新）")
        : (detectedOS === "windows" ? "Download latest for Windows" : "Download latest for Mac");
      headerDownload.setAttribute("title", title);
      headerDownload.setAttribute("aria-label", title);
    }

    document.querySelectorAll("[data-platform-actions]").forEach((group) => {
      const preferred = group.querySelector(`[data-download-os="${detectedOS}"]`);
      const otherOS = detectedOS === "windows" ? "mac" : "windows";
      const alternate = group.querySelector(`[data-download-os="${otherOS}"]`);
      if (preferred && alternate) {
        preferred.classList.remove("button-secondary");
        alternate.classList.add("button-secondary");
        if (group.firstElementChild !== preferred) {
          group.insertBefore(preferred, group.firstElementChild);
        }
      }
    });

    document.querySelectorAll("[data-platform-badge]").forEach((badge) => {
      badge.textContent = isChinese
        ? (detectedOS === "windows" ? "已为你推荐 Windows 10/11 x64 版" : "已为你推荐 macOS Apple Silicon 版")
        : (detectedOS === "windows" ? "Recommended for Windows 10/11 x64" : "Recommended for macOS Apple Silicon");
      badge.hidden = false;
    });
  }

  // 3. Immediate post-download next-step guidance banner.
  const guidePanel = document.querySelector("[data-download-guide]");
  if (guidePanel) {
    const titleEl = guidePanel.querySelector("[data-guide-title]");
    const stepsEl = guidePanel.querySelector("[data-guide-steps]");
    const shaEl = guidePanel.querySelector("[data-guide-sha]");
    const docEl = guidePanel.querySelector("[data-guide-doc]");
    const closeBtn = guidePanel.querySelector("[data-guide-close]");
    const guideBase = guidePanel.dataset.guideBase || (isChinese ? "guides/codex-multiple-accounts/" : "guides/switch-multiple-codex-accounts/");

    const copy = isChinese ? {
      mac: {
        title: "正在下载 Mac 版 · 接下来 3 步完成首次配置",
        steps: [
          "打开已通过 Apple 公证的 DMG，将应用拖入“应用程序”文件夹。",
          "启动后点击顶部菜单栏图标，当前已登录的 Codex 账号会自动导入。",
          "在“管理账号”中通过浏览器添加其他账号，切换时选择并确认即可。"
        ],
        sha: "https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-arm64.dmg.sha256",
        doc: `${guideBase}#install-macos`
      },
      windows: {
        title: "正在下载 Windows 版 · 接下来 3 步完成首次配置",
        steps: [
          "将免安装单文件 EXE 放到固定文件夹后运行（若弹出 SmartScreen，点“更多信息 → 仍要运行”）。",
          "打开主窗口后自动读取已有登录；在“管理账号”中通过浏览器添加其他账号。",
          "关闭窗口会最小化到系统托盘，随时点击托盘图标查看额度并确认切换。"
        ],
        sha: "https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe.sha256",
        doc: `${guideBase}#install-windows`
      }
    } : {
      mac: {
        title: "Downloading for Mac · Next 3 steps",
        steps: [
          "Open the Apple-notarized DMG and drag Codex Account Switcher to Applications.",
          "Click the menu-bar icon — your current Codex sign-in is detected automatically.",
          "Use Manage Accounts to add more accounts in your browser, then select and confirm to switch."
        ],
        sha: "https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-macos-arm64.dmg.sha256",
        doc: `${guideBase}#install-macos`
      },
      windows: {
        title: "Downloading for Windows · Next 3 steps",
        steps: [
          "Move the portable EXE to a folder you keep and run it (if SmartScreen appears, choose More info → Run anyway).",
          "Open the window to see your current login, then add extra accounts via browser sign-in.",
          "Closing the window hides it to the system tray; click the tray icon anytime to check usage and switch."
        ],
        sha: "https://github.com/liuzhao1225/codex-account-switcher/releases/latest/download/Codex-Account-Switcher-windows-x64.exe.sha256",
        doc: `${guideBase}#install-windows`
      }
    };

    document.querySelectorAll("[data-download-os]").forEach((link) => {
      link.addEventListener("click", () => {
        const os = link.dataset.downloadOs === "windows" ? "windows" : "mac";
        const info = copy[os];
        if (titleEl) titleEl.textContent = info.title;
        if (stepsEl) {
          stepsEl.textContent = "";
          info.steps.forEach((line) => {
            const li = document.createElement("li");
            li.textContent = line;
            stepsEl.appendChild(li);
          });
        }
        if (shaEl) shaEl.href = info.sha;
        if (docEl) docEl.href = info.doc;
        guidePanel.hidden = false;
      });
    });

    closeBtn?.addEventListener("click", () => {
      guidePanel.hidden = true;
    });
  }

  // 4. Interactive macOS / Windows workflow tabs (auto-matched to visitor OS).
  document.querySelectorAll("[data-platform-tabs]").forEach((container) => {
    const tabs = Array.from(container.querySelectorAll("[role='tab'][data-platform]"));
    const panels = Array.from(container.querySelectorAll("[role='tabpanel'][data-platform]"));
    if (!tabs.length || !panels.length) return;

    const activate = (platform, focus = false) => {
      tabs.forEach((tab) => {
        const selected = tab.dataset.platform === platform;
        tab.setAttribute("aria-selected", selected ? "true" : "false");
        tab.tabIndex = selected ? 0 : -1;
        if (selected && focus) tab.focus();
      });
      panels.forEach((panel) => {
        panel.hidden = panel.dataset.platform !== platform;
      });
    };

    if (detectedOS && tabs.some((t) => t.dataset.platform === detectedOS)) {
      activate(detectedOS);
    }

    tabs.forEach((tab, index) => {
      tab.addEventListener("click", () => activate(tab.dataset.platform));
      tab.addEventListener("keydown", (event) => {
        if (event.key !== "ArrowRight" && event.key !== "ArrowLeft") return;
        event.preventDefault();
        const next = (index + (event.key === "ArrowRight" ? 1 : -1) + tabs.length) % tabs.length;
        activate(tabs[next].dataset.platform, true);
      });
    });
  });

  // 5. Article/Guide scroll-spy TOC + GPU reading progress bar.
  const tocLinks = Array.from(document.querySelectorAll('.article-aside nav a[href^="#"]'));
  if (tocLinks.length && typeof IntersectionObserver !== "undefined") {
    const linkById = new Map();
    const sections = [];
    tocLinks.forEach((link) => {
      const id = link.getAttribute("href")?.slice(1);
      if (!id) return;
      const target = document.getElementById(id);
      if (target) {
        linkById.set(id, link);
        sections.push(target);
      }
    });

    if (sections.length) {
      let activeId = sections[0].id;
      const mark = (id) => {
        activeId = id;
        tocLinks.forEach((link) => {
          if (link === linkById.get(id)) {
            link.setAttribute("aria-current", "location");
          } else {
            link.removeAttribute("aria-current");
          }
        });
      };
      mark(activeId);

      const observer = new IntersectionObserver((entries) => {
        const visible = entries.filter((e) => e.isIntersecting).sort((a, b) => a.boundingClientRect.top - b.boundingClientRect.top);
        if (visible.length) {
          mark(visible[0].target.id);
        }
      }, { rootMargin: "-88px 0px -65% 0px", threshold: 0 });

      sections.forEach((section) => observer.observe(section));
    }
  }

  const progressBar = document.querySelector("[data-reading-progress]");
  if (progressBar && typeof window.addEventListener === "function") {
    let ticking = false;
    const updateProgress = () => {
      ticking = false;
      const scrollable = document.documentElement.scrollHeight - window.innerHeight;
      const ratio = scrollable > 0 ? Math.min(1, Math.max(0, window.scrollY / scrollable)) : 0;
      progressBar.style.transform = `scaleX(${ratio})`;
    };
    window.addEventListener("scroll", () => {
      if (!ticking) {
        ticking = true;
        window.requestAnimationFrame(updateProgress);
      }
    }, { passive: true });
    updateProgress();
  }
}
