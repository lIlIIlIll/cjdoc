import { test, expect } from '@playwright/test';
import { createServer } from 'node:http';
import { readFile, mkdir } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import path from 'node:path';
import { declarationUrl } from './generated-route.mjs';

const site = process.env.CJDOC_I18N_SITE;
if (!site) throw new Error('CJDOC_I18N_SITE is required for the i18n browser gate');
const root = path.resolve(site);
const composedSite = process.env.CJDOC_I18N_COMPOSED_SITE;
if (!composedSite) throw new Error('CJDOC_I18N_COMPOSED_SITE is required for version-navigation browser coverage');
const composedRoot = path.resolve(composedSite);
const manifest = JSON.parse(await readFile(path.join(root, 'site-manifest.json'), 'utf8'));
const search = JSON.parse(await readFile(path.join(root, 'html/en/search-index.json'), 'utf8'));
const member = search.entries.find(x => x.name === 'increment' && x.parameterTypes?.[0] === 'Int64');
const context = manifest.routes.find(x => x.language === 'zh-CN' && x.symbolId === member.id && x.pageId?.startsWith('context:') && !x.sectionId);
const parameter = manifest.routes.find(x => x.language === 'zh-CN' && x.symbolId === member.id && x.pageId === context.pageId && x.sectionId?.endsWith(':doc:param:value'));
const translated = manifest.routes.find(x => x.language === 'en' && x.symbolId === member.id && x.pageId === context.pageId && x.sectionId === parameter.sectionId);
const guidePageId = manifest.routes.find(route => route.language === 'zh-CN' &&
  route.href === 'html/zh-CN/concepts/guides/start.html').pageId;
const shots = process.env.CJDOC_I18N_SCREENSHOTS;
if (shots) await mkdir(shots, { recursive: true });
let server;
let base;
let versionsBase;

test.beforeAll(async () => {
  server = createServer(async (request, response) => {
    const url = new URL(request.url || '/', 'http://127.0.0.1');
    const mount = url.pathname.startsWith('/docs/')
      ? { prefix: '/docs/', root }
      : url.pathname.startsWith('/versions/')
        ? { prefix: '/versions/', root: composedRoot }
        : null;
    if (!mount) return response.writeHead(404).end();
    const pathname = decodeURIComponent(url.pathname.slice(mount.prefix.length));
    const relative = !pathname || pathname.endsWith('/') ? pathname + 'index.html' : pathname;
    const file = path.resolve(mount.root, relative);
    if (!file.startsWith(mount.root + path.sep)) return response.writeHead(404).end();
    try {
      const bytes = await readFile(file);
      const ext = path.extname(file);
      response.writeHead(200, { 'Content-Type': ({ '.js': 'text/javascript', '.css': 'text/css', '.html': 'text/html', '.json': 'application/json' })[ext] || 'application/octet-stream' });
      response.end(bytes);
    } catch { response.writeHead(404).end(); }
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const origin = `http://127.0.0.1:${server.address().port}`;
  base = `${origin}/docs/`;
  versionsBase = `${origin}/versions/`;
});
test.afterAll(async () => { if (server) await new Promise(resolve => server.close(resolve)); });

function destination(mode, href) {
  return mode === 'file' ? pathToFileURL(path.join(root, href.split('#')[0])).href + (href.includes('#') ? '#' + href.split('#')[1] : '') : base + href;
}


for (const scenario of [
  { name: 'desktop-light-http', mode: 'http', viewport: { width: 1440, height: 900 }, colorScheme: 'light' },
  { name: 'mobile-dark-file', mode: 'file', viewport: { width: 390, height: 844 }, colorScheme: 'dark' },
  // A 720 CSS-pixel viewport at scale 2 reproduces the layout and raster size
  // of 200% desktop zoom; the receipt records this as layout emulation.
  { name: 'desktop-200-percent-layout', mode: 'http', viewport: { width: 720, height: 450 }, colorScheme: 'dark', deviceScaleFactor: 2 },
]) {
  test.describe(scenario.name, () => {
    test.use({ viewport: scenario.viewport, colorScheme: scenario.colorScheme, deviceScaleFactor: scenario.deviceScaleFactor || 1 });
    test('switch the exact inline overload and parameter, then reload and go back', async ({ page }) => {
      const errors = [];
      const requests = [];
      page.on('pageerror', e => errors.push(String(e)));
      page.on('request', r => requests.push(r.url()));
      await page.goto(destination(scenario.mode, parameter.href));
      const detail = page.locator(`details[id="${context.href.split('#')[1]}"]`);
      await expect(detail).toHaveJSProperty('open', true);
      await expect(page.locator('html')).toHaveAttribute('lang', 'zh-CN');
      await page.locator('.cj-header .cj-lang-toggle__summary').focus();
      await page.keyboard.press('Enter');
      const english = page.locator('.cj-lang-toggle a[hreflang="en"]');
      await expect(english).toHaveAttribute('href', new RegExp(translated.href.split('#')[1] + '$'));
      await english.focus();
      await expect(english).toBeFocused();
      if (shots) await page.screenshot({ path: path.join(shots, scenario.name + '-zh.png') });
      await page.keyboard.press('Enter');
      await expect(page.locator('html')).toHaveAttribute('lang', 'en');
      expect(page.url()).toContain(translated.href.split('#')[1]);
      await expect(page.locator(`details[id="${context.href.split('#')[1]}"]`)).toHaveJSProperty('open', true);
      await expect(page.getByText('Sapphire arithmetic marker.', { exact: false }).first()).toBeVisible();
      await page.reload();
      await expect(page.locator(`details[id="${context.href.split('#')[1]}"]`)).toHaveJSProperty('open', true);
      if (shots) await page.screenshot({ path: path.join(shots, scenario.name + '-en.png') });
      expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1)).toBe(true);
      await page.goBack();
      await expect(page.locator('html')).toHaveAttribute('lang', 'zh-CN');
      expect(errors).toEqual([]);
      expect(requests.every(url => url.startsWith('file:') || url.startsWith(base))).toBe(true);
    });
  });
}

test('current language is the header toggle, with keyboard and outside dismissal', async ({ page }) => {
  await page.goto(base + 'html/zh-CN/index.html');
  const switcher = page.locator('.cj-header .cj-lang-toggle');
  const toggle = switcher.locator('.cj-lang-toggle__summary');
  await expect(toggle).toHaveText('中文');
  await expect(page.locator('.cj-header .cj-lang-toggle__current')).toHaveCount(1);
  await expect(page.locator('main .cj-lang-toggle')).toHaveCount(0);
  await expect(switcher).toHaveJSProperty('open', false);
  await toggle.focus();
  await page.keyboard.press('Enter');
  await expect(switcher).toHaveJSProperty('open', true);
  await expect(switcher.locator('a[hreflang="en"]')).toBeVisible();
  await page.keyboard.press('Escape');
  await expect(switcher).toHaveJSProperty('open', false);
  await expect(toggle).toBeFocused();
  await toggle.click();
  await expect(switcher.locator('a[hreflang="zh-CN"]')).toHaveAttribute('aria-current', 'page');
  await page.locator('main h1').click();
  await expect(switcher).toHaveJSProperty('open', false);
});


test('search English author text, read the fallback and follow the guide binding', async ({ page }) => {
  await page.goto(base + 'html/en/index.html');
  // The palette is created on the first request; a normal load ships no dialog
  // and the trigger advertises no control it has not built yet.
  const trigger = page.locator('[data-cjdoc-search-trigger]');
  await expect(page.locator('[data-cjdoc-search-dialog]')).toHaveCount(0);
  await expect(page.locator('[data-cjdoc-search]')).toHaveCount(0);
  await expect(trigger).toHaveAttribute('aria-expanded', 'false');
  expect(await trigger.getAttribute('aria-controls')).toBeNull();
  await trigger.click();
  await expect(page.locator('[data-cjdoc-search-dialog]')).toHaveCount(1);
  await expect(trigger).toHaveAttribute('aria-controls', 'cjdoc-search-dialog');
  await expect(trigger).toHaveAttribute('aria-expanded', 'true');
  const input = page.locator('[data-cjdoc-search]');
  await expect(input).toBeVisible();
  // The created field keeps the site-relative root the trigger published.
  expect(await input.evaluate(node => node.dataset.root)).toBe(
    await trigger.evaluate(node => node.dataset.cjdocRootPrefix));
  // Reopening reuses the single created instance.
  await page.keyboard.press('Escape');
  await expect(page.locator('[data-cjdoc-search-dialog]')).toBeHidden();
  await expect(trigger).toBeFocused();
  await page.keyboard.press('Control+k');
  await expect(page.locator('[data-cjdoc-search-dialog]')).toBeVisible();
  await expect(input).toBeFocused();
  expect(await page.evaluate(() => document.querySelectorAll('dialog').length)).toBe(1);
  await input.fill('Sapphire');
  const hit = page.locator('[data-cjdoc-results] a').first();
  await expect(hit).toBeVisible();
  await hit.click();
  await expect(page.getByText('Sapphire arithmetic marker.', { exact: false }).first()).toBeVisible();
  const add = search.entries.find(x => x.name === 'add');
  await page.goto(base + 'html/en/' + add.href);
  await expect(page.getByText('Original text: zh-CN').first()).toBeVisible();
  const guide = page.locator('[data-guide-id="start"]');
  await guide.click();
  await expect(page.getByRole('heading', { name: 'Integer arithmetic guide' })).toBeVisible();
  await page.getByRole('navigation', { name: 'Related APIs' }).getByRole('link', { name: 'language_fixture.add', exact: true }).click();
  expect(page.url()).toContain(add.href);
  if (shots) await page.screenshot({ path: path.join(shots, 'fallback-and-guide.png'), fullPage: true });
});

test('guide section identity survives translated headings', async ({ page }) => {
  const source = manifest.routes.find(x => x.language === 'zh-CN' && x.pageId === guidePageId && x.sectionId === 'usage');
  const target = manifest.routes.find(x => x.language === 'en' && x.pageId === guidePageId && x.sectionId === 'usage');
  await page.goto(base + source.href);
  await page.locator('.cj-lang-toggle__current').click();
  await page.locator('.cj-lang-toggle a[hreflang="en"]').click();
  expect(decodeURIComponent(page.url())).toContain(target.href);
  await expect(page.getByRole('heading', { name: 'Usage', exact: true })).toBeVisible();
});

test('switch languages at a package declaration row, not its symbol detail', async ({ page }) => {
  const packageId = manifest.routes.find(route => route.language === 'zh-CN' &&
    route.pageId?.startsWith('package:') && route.pageId.endsWith(':language_fixture') &&
    !route.sectionId).pageId;
  const rows = manifest.routes.filter(route => route.pageId === packageId && route.sectionId);
  for (const mode of ['http', 'file']) {
    const zh = manifest.routes.find(route => route.language === 'zh-CN' &&
      route.pageId === packageId && !route.sectionId);
    await page.goto(destination(mode, zh.href));
    const add = page.locator('main tr[data-member-name="add"]');
    const anchor = await add.getAttribute('id');
    expect(anchor).toMatch(/^symbol-/);
    const source = rows.find(route => route.language === 'zh-CN' && route.sectionId === anchor);
    const target = rows.find(route => route.language === 'en' && route.sectionId === anchor);
    expect(source.symbolId).toBeNull();
    expect(target.symbolId).toBeNull();
    await page.goto(destination(mode, source.href));
    await page.locator('.cj-lang-toggle__current').click();
    const english = page.locator('.cj-lang-toggle a[hreflang="en"]');
    await expect(english).toHaveAttribute('data-position-state', 'mapped');
    await english.press('Enter');
    await expect(page.locator('html')).toHaveAttribute('lang', 'en');
    await expect(page).toHaveURL(declarationUrl(destination(mode, target.href), page.url()));
    await expect(page.locator('body')).toHaveAttribute('data-cjdoc-page-id', packageId);
    await expect(add).toBeVisible();
    expect(await add.getAttribute('id')).toBe(anchor);
  }
});

test('a missing translated chapter recovers across mapped, empty-hash and browser-history states', async ({ page }) => {
  const source = manifest.routes.find(x => x.language === 'zh-CN' && x.pageId === guidePageId && x.sectionId === 'advanced');
  const mappedSource = manifest.routes.find(x => x.language === 'zh-CN' && x.pageId === guidePageId && x.sectionId === 'usage');
  const mappedTarget = manifest.routes.find(x => x.language === 'en' && x.pageId === guidePageId && x.sectionId === 'usage');
  const targetPage = manifest.routes.find(x => x.language === 'en' && x.pageId === guidePageId && !x.sectionId);
  await page.goto(base + source.href);
  await expect(page.getByRole('heading', { name: '高级用法', exact: true })).toBeVisible();
  await page.locator('.cj-lang-toggle__current').click();
  const english = page.locator('.cj-lang-toggle a[hreflang=\"en\"]');
  const notice = english.locator('.cj-lang-toggle__notice');
  await expect(english).toHaveAttribute('data-position-state', 'page-start');
  await expect(notice).toBeVisible();
  await expect(english).toHaveAttribute('title', '该语言没有对应章节，打开同一页面的开头');

  const mappedSourceHash = new URL(base + mappedSource.href).hash;
  const mappedTargetUrl = base + mappedTarget.href;
  await page.evaluate(hash => { location.hash = hash; }, mappedSourceHash);
  await expect(english).toHaveAttribute('data-position-state', 'mapped');
  await expect(english).toHaveAttribute('href', mappedTargetUrl);
  await expect(notice).toBeHidden();
  await expect(english).not.toHaveAttribute('title');

  await page.evaluate(() => { location.hash = ''; });
  await expect(english).toHaveAttribute('data-position-state', 'mapped');
  await expect(english).toHaveAttribute('href', base + targetPage.href);
  await expect(notice).toBeHidden();
  await expect(english).not.toHaveAttribute('title');

  await page.goBack();
  await expect(page).toHaveURL(base + mappedSource.href);
  await expect(english).toHaveAttribute('data-position-state', 'mapped');
  await expect(english).toHaveAttribute('href', mappedTargetUrl);
  await expect(notice).toBeHidden();
  await page.goBack();
  await expect(page).toHaveURL(base + source.href);
  await expect(english).toHaveAttribute('data-position-state', 'page-start');
  await expect(notice).toBeVisible();
  await expect(english).toHaveAttribute('title', '该语言没有对应章节，打开同一页面的开头');
});

test('a language-home fallback is visible in server-rendered main-page navigation', async ({ browser }) => {
  const context = await browser.newContext({ javaScriptEnabled: false, viewport: { width: 390, height: 844 } });
  const page = await context.newPage();
  await page.goto(versionsBase + 'v1/html/en/concepts/guides/legacy.html');
  const switcher = page.locator('details.cj-lang-toggle');
  await switcher.evaluate(element => { element.open = true; });
  const fallback = switcher.locator('a[hreflang=\"zh-CN\"]');
  await expect(fallback).toHaveAttribute('data-switch-state', 'language-home');
  await expect(fallback).toHaveAttribute('data-position-state', 'language-home');
  await expect(fallback).toHaveAttribute('title', 'This page is unavailable; open the language home');
  const notice = fallback.locator('.cj-lang-toggle__notice');
  await expect(notice).toBeVisible();
  await expect(notice).toHaveText('This page is unavailable; open the language home');
  const noticeBox = await notice.boundingBox();
  expect(noticeBox.height).toBeGreaterThan(15);
  expect(noticeBox.width).toBeLessThanOrEqual(390);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1)).toBe(true);
  expect(new URL(await fallback.getAttribute('href'), page.url()).pathname)
    .toBe(new URL(versionsBase + 'v1/html/zh-CN/index.html').pathname);
  await context.close();
});

test('hash updates preserve a page-level language-home fallback', async ({ page }) => {
  await page.goto(versionsBase + 'v1/html/en/concepts/guides/legacy.html');
  await page.locator('.cj-lang-toggle__current').click();
  const fallback = page.locator('.cj-lang-toggle a[hreflang=\"zh-CN\"]');
  const notice = fallback.locator('.cj-lang-toggle__notice');
  const home = new URL(await fallback.getAttribute('href'), page.url()).href;
  await expect(fallback).toHaveAttribute('data-position-state', 'language-home');
  await expect(notice).toBeVisible();
  await page.evaluate(() => { location.hash = '#missing-position'; });
  await expect(fallback).toHaveAttribute('data-position-state', 'language-home');
  await expect(fallback).toHaveAttribute('href', home);
  await expect(notice).toHaveText('This page is unavailable; open the language home');
  await expect(fallback).toHaveAttribute('title', 'This page is unavailable; open the language home');
  await page.evaluate(() => { location.hash = ''; });
  await expect(fallback).toHaveAttribute('data-position-state', 'language-home');
  await expect(fallback).toHaveAttribute('href', home);
  await expect(notice).toBeVisible();
  await expect(notice).toHaveText('This page is unavailable; open the language home');
  await expect(fallback).toHaveAttribute('title', 'This page is unavailable; open the language home');
});

test('real version switching exposes exact and fallback reasons, then navigates to their targets', async ({ page }) => {
  const exactMember = search.entries.find(x => x.name === 'increment' && x.parameterTypes?.[0] === 'Int64');
  const stringMember = search.entries.find(x => x.name === 'increment' && x.parameterTypes?.[0] === 'String');
  expect(exactMember).toBeTruthy();
  expect(stringMember).toBeTruthy();
  const cases = [
    ['exact', `v1/html/en/${exactMember.href}`],
    ['missing-language', 'v1/html/zh-CN/concepts/guides/start.html'],
    ['missing-section', 'v1/html/en/concepts/guides/reference.html#standalone--doc-details'],
    ['missing-symbol', `v1/html/en/${stringMember.href}`],
    ['missing-page', 'v1/html/en/concepts/guides/legacy.html'],
  ];
  for (const [state, sourcePath] of cases) {
    await page.goto(versionsBase + sourcePath);
    const target = page.locator('[data-cjdoc-version-link][href*=\"v2/html/\"]');
    await expect(target).toHaveCount(1);
    await expect(target).toHaveAttribute('data-cjdoc-version-state', state);
    if (state === 'exact') {
      await expect(target).toHaveText(await target.getAttribute('data-cjdoc-version-label'));
    }
    const targetUrl = new URL(await target.getAttribute('href'), page.url()).href;
    expect(new URL(targetUrl).pathname).toContain('/versions/v2/html/');
    await target.click();
    await expect(page).toHaveURL(targetUrl);
  }
});

test('Ctrl or Command click opens the exact overload and parameter in a new tab', async ({ page, context: browserContext }) => {
  await page.goto(base + parameter.href);
  await page.locator('.cj-lang-toggle__current').click();
  const english = page.locator('.cj-lang-toggle a[hreflang="en"]');
  await expect(english).toHaveAttribute('href', new RegExp(translated.href.split('#')[1] + '$'));
  const [opened] = await Promise.all([
    browserContext.waitForEvent('page'),
    english.click({ modifiers: ['ControlOrMeta'] }),
  ]);
  await expect(opened.locator('html')).toHaveAttribute('lang', 'en');
  await expect(opened).toHaveURL(declarationUrl(translated.href, base));
  await expect(opened.locator(`details[id="${context.href.split('#')[1]}"]`)).toHaveJSProperty('open', true);
  await expect(page.locator('html')).toHaveAttribute('lang', 'zh-CN');
  await opened.close();
});

test.describe('static offline reading', () => {
  test.use({ javaScriptEnabled: false });
  test('read authored text and switch language using a real file link', async ({ page }) => {
    await page.goto(destination('file', 'html/zh-CN/concepts/guides/start.html'));
    await expect(page.getByText('这份指南演示双语算术 API。')).toBeVisible();
    await page.locator('.cj-lang-toggle__current').click();
    await page.locator('.cj-lang-toggle a[hreflang="en"]').click();
    await expect(page.getByText('This guide demonstrates the bilingual arithmetic API.')).toBeVisible();
  });
});


for (const mode of ['file', 'http']) {
  for (const width of [1440, 390]) {
    test(`member TOC preserves position through language navigation in ${mode} at ${width}px`, async ({ page }) => {
      await page.setViewportSize({ width, height: 900 });
      const memberId = context.href.split('#')[1];
      const target = manifest.routes.find(route => route.language === 'en' &&
        route.symbolId === member.id && route.pageId === context.pageId && !route.sectionId);
      await page.goto(destination(mode, context.href.split('#')[0]));
      const directory = width === 390 ? page.locator('[data-cjdoc-mobile-toc]') : page.locator('.cj-toc');
      if (width === 390) await directory.locator('summary').click();
      const overload = directory.getByRole('link', {name: /^increment[（ (]/});
      const disclosure = overload.locator('xpath=..').getByRole('button');
      await expect(disclosure).toHaveAttribute('aria-expanded', 'false');
      await disclosure.press('Enter');
      const link = directory.locator(`a[data-toc-target="${memberId}"]`);
      await expect(link).toHaveAttribute('href', `#${memberId}`);
      await expect(link).toBeVisible();
      await link.click();
      await expect(page.locator(`details[id="${memberId}"]`)).toHaveJSProperty('open', true);
      await page.locator('.cj-lang-toggle__current').click();
      const english = page.locator('.cj-lang-toggle a[hreflang="en"]');
      await expect(english).toHaveAttribute('data-position-state', 'mapped');
      await english.click();
      await expect(page).toHaveURL(declarationUrl(destination(mode, target.href), page.url()));
      await expect(page.locator(`details[id="${target.href.split('#')[1]}"]`)).toHaveJSProperty('open', true);
    });
  }
}
