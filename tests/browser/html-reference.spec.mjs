import { test, expect } from '@playwright/test';
import { createServer } from 'node:http';
import { readFile, stat } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import path from 'node:path';
import { declarationUrl } from './generated-route.mjs';

const fixtureRoot = process.env.CJDOC_HTML_FIXTURE;
if (!fixtureRoot) throw new Error('CJDOC_HTML_FIXTURE is required');
const indexUrl = pathToFileURL(path.resolve(fixtureRoot, 'index.html')).href;
const zhFixtureRoot = process.env.CJDOC_HTML_FIXTURE_ZH;
const zhIndexUrl = zhFixtureRoot
  ? pathToFileURL(path.resolve(zhFixtureRoot, 'index.html')).href
  : null;
const versionFixtureRoot = process.env.CJDOC_VERSION_FIXTURE;
const versionIndexUrl = versionFixtureRoot
  ? pathToFileURL(path.resolve(versionFixtureRoot, 'index.html')).href
  : null;

function requiredFixtureParent(name) {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is required`);
  return path.resolve(value);
}

const declarationFixtureParents = {
  groups: requiredFixtureParent('CJDOC_DECLARATION_GROUPS_FIXTURE'),
  tags: requiredFixtureParent('CJDOC_DECLARATION_TAGS_FIXTURE'),
};
const declarationLocales = ['en', 'zh-CN'];
const pageRequests = new WeakMap();

function declarationIndexUrl(kind, locale, transport) {
  if (transport === 'file') {
    return pathToFileURL(path.join(declarationFixtureParents[kind], locale, 'index.html')).href;
  }
  if (!httpOrigin) throw new Error('HTTP fixture server is not ready');
  return `${httpOrigin}/docs/${kind}/${locale}/index.html`;
}

function observePage(page) {
  let state = pageRequests.get(page);
  if (!state) {
    state = { urls: [], errors: [], allowedOrigin: null, allowFile: false };
    pageRequests.set(page, state);
    pageErrors.set(page, state.errors);
    page.on('request', request => state.urls.push(request.url()));
    page.on('pageerror', error => state.errors.push(String(error)));
  }
  return state;
}

function assertDeclarationPageRequests(page) {
  const state = pageRequests.get(page);
  const unexpected = state.urls.filter(value => {
    if (/\/docs\.json(?:[?#]|$)/i.test(value)) return true;
    if (value.startsWith('data:')) return false;
    if (state.allowFile && value.startsWith('file:')) return false;
    return !state.allowedOrigin || new URL(value).origin !== state.allowedOrigin;
  });
  expect(unexpected).toEqual([]);
}

async function openDeclarationPage(page, url, transport) {
  const state = observePage(page);
  state.allowedOrigin = transport === 'file' ? null : new URL(url).origin;
  state.allowFile = transport === 'file';
  await page.goto(url);
  await expectStable(page);
  assertDeclarationPageRequests(page);
}

async function setTheme(page, theme) {
  await page.evaluate(() => window.scrollTo(0, 0));
  await page.locator('[data-cjdoc-theme-toggle]').click();
  await page.locator(`[data-cjdoc-theme-value="${theme}"]`).click();
  await expect(page.locator('html')).toHaveAttribute('data-theme', theme);
  // The settings dialog is modal; leaving it open would put an inert backdrop
  // between the pointer and every later hit-area measurement.
  await page.keyboard.press('Escape');
  await expect(page.locator('[data-cjdoc-theme-popover]')).toBeHidden();
}

async function expectBadgeOwnsHitPoint(page, badge) {
  await badge.scrollIntoViewIfNeeded();
  const hit = await badge.evaluate(element => {
    const rect = element.getBoundingClientRect();
    const target = document.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
    return {
      badge: Boolean(target && target.closest('.cj-badge--tag[data-cjdoc-tag-link]') === element),
      primaryLink: Boolean(target && target.closest('.cj-decl-table__link')),
      detailOrActions: Boolean(target && target.closest('details, .cj-member-actions')),
      bounds: { left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom },
    };
  });
  expect(hit.bounds.right).toBeGreaterThan(hit.bounds.left);
  expect(hit.bounds.bottom).toBeGreaterThan(hit.bounds.top);
  expect(hit.badge).toBe(true);
  expect(hit.primaryLink).toBe(false);
  expect(hit.detailOrActions).toBe(false);
  return hit.bounds;
}

function queryTags(url) {
  return new URL(url).searchParams.getAll('tag');
}

function numericCount(text) {
  return (text.match(/\d+/g) || []).map(Number);
}

async function expectSearchRows(page, expectedCount) {
  const rows = page.locator('[data-cjdoc-results] [role="option"]');
  await expect(rows).toHaveCount(expectedCount);
  return rows.evaluateAll(elements => elements.map(element => ({
    name: element.querySelector('.cj-search__hit-name')?.textContent.trim() || '',
    context: element.querySelector('.cj-search__hit-context')?.textContent.trim() || '',
    signature: element.querySelector('.cj-search__hit-signature')?.textContent.trim() || '',
    href: element.querySelector('a')?.getAttribute('href') || '',
  })));
}
const pageErrors = new WeakMap();

async function openIndex(page) {
  const requests = [];
  const errors = [];
  pageErrors.set(page, errors);
  page.on('request', request => requests.push(request.url()));
  page.on('pageerror', error => errors.push(String(error)));
  await page.goto(indexUrl);
  expect(requests.filter(url => !url.startsWith('file:') && !url.startsWith('data:'))).toEqual([]);
  await expectStable(page);
  return requests;
}

async function expectStable(page) {
  await page.waitForTimeout(30);
  expect(pageErrors.get(page)).toEqual([]);
  const navigation = await page.locator('#cjdoc-sidebar').evaluateAll(sidebars =>
    sidebars.flatMap(sidebar => [...sidebar.querySelectorAll('[aria-current="page"]')]
      .map(link => ({href: link.href, fragment: new URL(link.href).hash}))));
  const documentUrl = new URL(page.url());
  documentUrl.hash = '';
  documentUrl.search = '';
  expect(navigation.length).toBeLessThanOrEqual(1);
  for (const current of navigation) {
    const currentUrl = new URL(current.href);
    currentUrl.search = '';
    expect(current.fragment).toBe('');
    const directoryPage = await page.locator('body:is([data-cjdoc-page="symbol"], [data-cjdoc-page="package"])').count();
    const href = directoryPage ? declarationUrl : value => value;
    expect(href(currentUrl.href)).toBe(href(documentUrl.href));
  }
}

async function gotoFile(page, url) {
  await page.goto(url);
  await expectStable(page);
}
// The palette is created on first request: the served page has no dialog at
// all, so this asserts the real creation instead of tolerating a missing node.
async function openSearchDialog(page) {
  const dialog = page.locator('[data-cjdoc-search-dialog]');
  await page.locator('[data-cjdoc-search-trigger]').waitFor({ state: 'visible' });
  if (await dialog.count() && await dialog.isVisible()) return dialog;
  await page.locator('[data-cjdoc-search-trigger]').click();
  await expect(dialog).toHaveCount(1);
  await expect(dialog).toBeVisible();
  return dialog;
}

async function clickOutside(page) {
  const viewport = page.viewportSize();
  await page.mouse.click(5, (viewport?.height || 720) - 5);
}

function referenceBoxClassLink(page) {
  return page.locator(
    'tr.cj-decl-table__row[data-member-name="ReferenceBox"][data-member-kind="class"] .cj-decl-table__link'
  );
}

async function referenceBoxClassHref(page) {
  const link = referenceBoxClassLink(page);
  await expect(link).toHaveCount(1);
  return link.getAttribute('href');
}

// The member controls are siblings of native <details>, never children
// of its hidden body or its interactive <summary>.
function memberActions(member) {
  return member.locator('xpath=..').locator(':scope > .cj-member-actions');
}

async function openReferenceBox(page) {
  await openIndex(page);
  const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
  const packageUrl = new URL(packageHref, indexUrl).href;
  await gotoFile(page, packageUrl);
  const classHref = await referenceBoxClassHref(page);
  const classUrl = new URL(classHref, packageUrl).href;
  await gotoFile(page, classUrl);
  return classUrl;
}

async function expectMemberSectionCounts(page, chinese) {
  const groups = await page.locator('[data-cjdoc-member-group]').evaluateAll(nodes => nodes.map(group => {
    const rows = [...group.querySelectorAll('[data-cjdoc-member]')];
    return {
      total: rows.length,
      matches: rows.filter(row => !row.hidden).length,
      hidden: group.hidden,
      text: group.querySelector('.cj-member-group__count').textContent,
    };
  }));
  expect(groups.length).toBeGreaterThan(0);
  for (const group of groups) {
    const count = group.matches === group.total ? String(group.total) : `${group.matches} / ${group.total}`;
    expect(group.text).toBe(count + (chinese ? ' 个成员' : group.total === 1 ? ' member' : ' members'));
    expect(group.hidden).toBe(group.matches === 0);
  }
  return groups;
}

let httpServer;
let httpBaseUrl;
let httpOrigin;

test.beforeAll(async () => {
  const mounts = [{ prefix: '/docs/', root: path.resolve(fixtureRoot) }];
  for (const [kind, parent] of Object.entries(declarationFixtureParents)) {
    for (const locale of declarationLocales) {
      const root = path.join(parent, locale);
      const rootInfo = await stat(root);
      const indexInfo = await stat(path.join(root, 'index.html'));
      if (!rootInfo.isDirectory() || !indexInfo.isFile()) {
        throw new Error(`${kind}/${locale} must contain an HTML index.html`);
      }
    }
    mounts.push({ prefix: `/docs/${kind}/`, root: parent });
  }
  mounts.sort((left, right) => right.prefix.length - left.prefix.length);
  httpServer = createServer(async (request, response) => {
    try {
      const requestUrl = new URL(request.url || '/', 'http://127.0.0.1');
      const pathname = decodeURIComponent(requestUrl.pathname);
      if (!pathname.startsWith('/docs/')) {
        response.writeHead(404).end();
        return;
      }
      const mount = mounts.find(candidate => pathname.startsWith(candidate.prefix));
      if (!mount) {
        response.writeHead(404).end();
        return;
      }
      let relative = pathname.slice(mount.prefix.length);
      if (!relative || relative.endsWith('/')) relative += 'index.html';
      if (relative.split('/').some(segment => segment === '..')) {
        response.writeHead(400).end();
        return;
      }
      const target = path.resolve(mount.root, relative);
      if (target !== mount.root && !target.startsWith(mount.root + path.sep)) {
        response.writeHead(403).end();
        return;
      }
      const data = await readFile(target);
      const contentType = new Map([
        ['.html', 'text/html; charset=utf-8'],
        ['.css', 'text/css; charset=utf-8'],
        ['.js', 'text/javascript; charset=utf-8'],
        ['.json', 'application/json; charset=utf-8'],
      ]).get(path.extname(target)) || 'application/octet-stream';
      response.writeHead(200, {'Content-Type': contentType});
      response.end(data);
    } catch {
      response.writeHead(404).end();
    }
  });
  await new Promise((resolve, reject) => {
    httpServer.once('error', reject);
    httpServer.listen(0, '127.0.0.1', resolve);
  });
  const address = httpServer.address();
  httpOrigin = `http://127.0.0.1:${address.port}`;
  httpBaseUrl = `${httpOrigin}/docs/`;
});

test.afterAll(async () => {
  if (httpServer) await new Promise(resolve => httpServer.close(resolve));
});
test.describe('generated HTML reference', () => {
  test('server-rendered member link preserves the current document and filter', async ({ page }) => {
    await page.goto(httpBaseUrl);
    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    await page.goto(new URL(packageHref, httpBaseUrl).href);
    const typeUrl = new URL(declarationUrl(await referenceBoxClassHref(page), page.url()));
    typeUrl.searchParams.set('keep', 'query');
    await page.goto(typeUrl.href);

    const filter = page.locator('[data-cjdoc-member-filter]');
    await filter.fill('member02');
    const member = page.locator('details[data-cjdoc-member][data-member-name="member02"]');
    const anchor = await member.getAttribute('id');
    const initialDocument = await page.evaluate(() => performance.timeOrigin);
    await page.locator('[data-cjdoc-tree-item="member"] a').filter({ hasText: /^member02\(\)$/ }).click();
    typeUrl.hash = anchor;
    await expect(page).toHaveURL(typeUrl.href);
    await expect(member).toHaveAttribute('open', '');
    await expect(filter).toHaveValue('member02');
    expect(await page.evaluate(() => performance.timeOrigin)).toBe(initialDocument);
  });

  for (const width of [1440, 390]) {
    test(`eight theme choices persist and keep keyboard controls usable at ${width}px`, async ({ page }) => {
      await page.setViewportSize({ width, height: 900 });
      await openIndex(page);
      const trigger = page.locator('[data-cjdoc-theme-toggle]');
      const popover = page.locator('[data-cjdoc-theme-popover]');
      // Both surfaces are created on request: the served page has neither.
      expect(await page.evaluate(() => document.querySelectorAll('dialog').length)).toBe(0);
      await expect(popover).toHaveCount(0);
      await expect(page.locator('[data-cjdoc-search-dialog]')).toHaveCount(0);
      await expect(trigger).toHaveAttribute('aria-haspopup', 'dialog');
      await expect(trigger).toHaveAttribute('aria-expanded', 'false');
      expect(await trigger.getAttribute('aria-controls')).toBeNull();
      for (const theme of ['system', 'light', 'dark', 'paper', 'ocean', 'forest', 'terminal', 'violet']) {
        await trigger.click();
        await expect(popover).toHaveCount(1);
        await expect(popover).toBeVisible();
        await expect(trigger).toHaveAttribute('aria-controls', 'cjdoc-theme-popover');
        await expect(popover.locator('[data-cjdoc-theme-value]')).toHaveCount(8);
        await popover.locator(`[data-cjdoc-theme-value="${theme}"]`).click();
        // The settings dialog stays open while the reader tries options.
        await expect(popover).toBeVisible();
        await expect(popover.locator(`[data-cjdoc-theme-value="${theme}"]`))
          .toHaveAttribute('aria-pressed', 'true');
        expect(await page.evaluate(() => localStorage.getItem('cjdoc-theme'))).toBe(theme);
        await page.keyboard.press('Escape');
        await expect(popover).toBeHidden();
        await expect(trigger).toBeFocused();
        await page.reload();
        if (theme === 'system') await expect(page.locator('html')).not.toHaveAttribute('data-theme');
        else await expect(page.locator('html')).toHaveAttribute('data-theme', theme);
        expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width + 1);
        if (process.env.CJDOC_THEME_SCREENSHOTS) {
          await page.screenshot({path: path.join(process.env.CJDOC_THEME_SCREENSHOTS, `${width}-${theme}.png`)});
        }
      }
      await trigger.click();
      await expect(popover.locator('[data-cjdoc-theme-value="violet"]')).toHaveAttribute('aria-pressed', 'true');
      await page.keyboard.press('Escape');
      await expect(popover).toBeHidden();
      await expect(trigger).toBeFocused();
      await trigger.click();
      await expect(popover).toBeVisible();
      await page.mouse.click(3, 3);
      await expect(popover).toBeHidden();
      await expect(trigger).toBeFocused();
      if (width === 390) {
        // On a phone viewport the settings dialog is a modal bottom sheet, so
        // the page behind it is inert for keyboard and pointer input.
        await trigger.click();
        expect(await popover.evaluate(element => element.matches(':modal'))).toBe(true);
        const buttons = popover.locator('button');
        await buttons.last().focus();
        await expect(buttons.last()).toBeFocused();
        await page.keyboard.press('Shift+Tab');
        expect(await page.evaluate(() => {
          const active = document.activeElement;
          return active !== document.body && active !== document.documentElement;
        })).toBe(true);
        await page.keyboard.press('Escape');
        await expect(popover).toBeHidden();
      }
      for (const shortcut of ['Control+k', 'Meta+k']) {
        await trigger.click();
        await page.keyboard.press(shortcut);
        await expect(page.locator('[data-cjdoc-search]')).toBeFocused();
        await expect(page.locator('[data-cjdoc-search-dialog]'))
          .not.toHaveAttribute('inert', '');
        await page.keyboard.press('Escape');
        await expect(page.locator('[data-cjdoc-search-dialog]')).toBeHidden();
        if (await popover.isVisible()) await page.keyboard.press('Escape');
        await expect(popover).toBeHidden();
        await expect(trigger).toBeFocused();
      }
      await expectStable(page);
    });
  }

  test.beforeEach(async ({ page }) => {
    const errors = [];
    pageErrors.set(page, errors);
    page.on('pageerror', error => errors.push(String(error)));
  });
  for (const surface of ['search', 'settings']) {
    test(`${surface} dismissal cannot steal later focus or close a reopened session`, async ({ page }) => {
      await openIndex(page);
      const selectors = surface === 'search'
        ? { trigger: '[data-cjdoc-search-trigger]', dialog: '[data-cjdoc-search-dialog]', close: '[data-cjdoc-search-close]' }
        : { trigger: '[data-cjdoc-theme-toggle]', dialog: '[data-cjdoc-theme-popover]', close: '[data-cjdoc-theme-close]' };
      const trigger = page.locator(selectors.trigger);
      const dialog = page.locator(selectors.dialog);
      const next = page.locator('[data-cjdoc-sidebar-filter]');
      await expect(next).toBeVisible();
      await trigger.click();
      await page.evaluate(async ({ dialog, close }) => {
        const popup = document.querySelector(dialog);
        const closed = new Promise(resolve => popup.addEventListener('close', resolve, { once: true }));
        document.querySelector(close).click();
        document.querySelector('[data-cjdoc-sidebar-filter]').focus();
        await closed;
      }, selectors);
      await expect(next).toBeFocused();
      await trigger.click();
      await page.evaluate(async ({ trigger, dialog, close }) => {
        const popup = document.querySelector(dialog);
        const closed = new Promise(resolve => popup.addEventListener('close', resolve, { once: true }));
        document.querySelector(close).click();
        document.querySelector(trigger).click();
        await closed;
      }, selectors);
      await expect(dialog).toBeVisible();
      await expect(trigger).toHaveAttribute('aria-expanded', 'true');
      if (surface === 'search') await page.locator('[data-cjdoc-kind]').focus();
      else await page.locator('[data-cjdoc-theme-value]').first().focus();
      await page.keyboard.press('Escape');
      await expect(dialog).toBeHidden();
      await expect(trigger).toBeFocused();
      await expectStable(page);
    });
  }

  test('static API reference covers the publisher inventory without JavaScript', async ({ browser }) => {
    const context = await browser.newContext({ javaScriptEnabled: false });
    try {
      const tab = await context.newPage();
      const manifest = JSON.parse(await readFile(path.join(fixtureRoot, 'agent', 'manifest.json'), 'utf8'));
      const expected = manifest.representations.filter(row => row.kind === 'symbol')
        .map(row => [row.id, row.html]).sort();
      await tab.goto(indexUrl);
      await expect(tab.locator('#packages')).toHaveText('API reference');
      await expect(tab.locator('#api-overview')).toHaveCount(1);
      const actual = await tab.locator('main [data-cjdoc-reference-symbol]').evaluateAll(links =>
        links.map(link => [link.dataset.cjdocReferenceSymbol, decodeURI(link.getAttribute('href'))]).sort());
      expect(actual).toEqual(expected);
      const firstPackage = tab.locator('.cj-reference-package').first();
      await expect(firstPackage).toHaveAttribute('open', '');
      const branch = firstPackage.locator('.cj-reference-branch').filter({ has: tab.locator('a[data-cjdoc-reference-symbol] > code', { hasText: 'member15()' }) }).first();
      const tail = branch.getByRole('link', { name: 'member15()', exact: true });
      await expect(tail).toHaveCount(0);
      await branch.locator(':scope > summary').press('Enter');
      const id = await tail.getAttribute('data-cjdoc-reference-symbol');
      await tail.press('Enter');
      await expect(tab.locator('body')).toHaveAttribute('data-cjdoc-symbol-id', id);
    } finally {
      await context.close();
    }
  });

  test('sidebar can reveal a current package and its longest member branch directly', async ({ page }) => {
    await openIndex(page);
    await page.locator('ul.cj-package-index > li > a').first().click();
    const pkg = page.locator('[data-cjdoc-tree-item=package]').filter({
      has: page.locator('a[aria-current=page]'),
    });
    const revealPackage = pkg.getByRole('button', { name: /^Show all \d+ items$/ });
    await expect(revealPackage).toBeVisible();
    await revealPackage.press('Enter');
    await expect(pkg.locator(':scope > ul > [data-cjdoc-tree-item=type]')).not.toHaveCount(5);
    await referenceBoxClassLink(page).click();
    const ownerUrl = new URL(page.url());
    ownerUrl.searchParams.set('keep', '1');
    await page.goto(ownerUrl.href);
    const sidebar = page.locator('#cjdoc-sidebar');
    const revealMembers = sidebar.locator('[data-cjdoc-tree-item=type]').filter({
      has: page.locator('a[aria-current=page]'),
    }).getByRole('button', { name: /^Show all \d+ items$/ });
    await expect(revealMembers).toBeVisible();
    await revealMembers.press('Enter');
    const tail = sidebar.getByRole('link', { name: 'veryLongOperation(String, String, Int64, Int64, Bool)', exact: true });
    const href = await tail.getAttribute('href');
    expect(href).toMatch(/^#symbol-/);
    const filter = sidebar.locator('[data-cjdoc-sidebar-filter]');
    await filter.fill('normalize');
    await expect(tail).toHaveCount(0);
    await filter.fill('');
    await expect(tail).toBeVisible();
    await tail.press('Enter');
    await expect(page).toHaveURL(ownerUrl.href + href);
    await expect(page.locator('main [id=' + JSON.stringify(href.slice(1)) + ']')).toBeVisible();
    await page.goBack();
    await expect(tail).toBeVisible();
  });

  test('published packages preserve old authored groups and stable declaration deep links', async ({ browser }) => {
    const legacy = 'packages/package-32303a636a646f633a6d6f64756c653a76313a726f6f746465636c61726174696f6e5f67726f757073.html';
    const canonical = 'packages/declaration_groups/index.html';
    const groupAnchor = '#api-group-10-application';
    for (const javaScriptEnabled of [true, false]) {
      const context = await browser.newContext({ javaScriptEnabled });
      try {
        const page = await context.newPage();
        for (const transport of ['http', 'file']) {
          for (const locale of declarationLocales) {
            const home = declarationIndexUrl('groups', locale, transport);
            const packageLink = declarationUrl(canonical, home);
            if (javaScriptEnabled) {
              await page.goto(home);
              const link = page.locator('main ul.cj-package-index')
                .getByRole('link', { name: 'declaration_groups', exact: true });
              await link.focus();
              expect(new URL(await link.getAttribute('href'), home).href).toBe(packageLink);
              await link.press('Enter');
              await expect(page).toHaveURL(packageLink);
            } else {
              await page.goto(packageLink);
            }
            const packageId = await page.locator('body').getAttribute('data-cjdoc-page-id');
            expect(packageId).toMatch(/^package:.*:declaration_groups$/);
            const row = page.locator('main tr[data-member-name="applicationFunction"]');
            const rowId = await row.getAttribute('id');
            expect(rowId).toMatch(/^symbol-/);
            const detail = row.locator('.cj-decl-table__link');
            const publishedTarget = declarationUrl(await detail.getAttribute('href'), page.url());
            for (const hash of [groupAnchor, '#' + rowId]) {
              const old = new URL(legacy + '?ref=shared' + hash, home).href;
              await page.goto(old);
              if (javaScriptEnabled) {
                await expect(page).toHaveURL(packageLink + '?ref=shared' + hash);
                await expect(page.locator('body')).toHaveAttribute('data-cjdoc-page-id', packageId);
              } else {
                await expect(page).toHaveURL(old);
                await expect(page.locator('body')).toHaveAttribute('data-cjdoc-package-alias-for', packageId);
                const declared = page.locator('link[rel="canonical"]');
                expect(new URL(await declared.getAttribute('href'), page.url()).pathname)
                  .toBe(new URL(packageLink).pathname.replace(/index\.html$/, ''));
              }
              await expect(page.locator(hash)).toBeVisible();
              await expect(row).toBeVisible();
              expect(declarationUrl(await detail.getAttribute('href'), page.url())).toBe(publishedTarget);
            }
          }
        }
      } finally {
        await context.close();
      }
    }
  });

  test('overview, search state, typography, theme, and API routes are observable', async ({ page }) => {
    await openIndex(page);
    await expect(page.locator('body')).toHaveAttribute('data-cjdoc-route', 'overview');
    await expect(page.locator('main h1')).toHaveText('html_reference');
    await expect(page.locator('.cj-home-intro')).toContainText('This guide is the starting point');
    await expect(page.locator('.cj-reading-paths')).toContainText('Getting started');
    await expect(page.locator('ul.cj-package-index > li > a')).toHaveCount(2);
    await expect(page.locator('.cj-sidebar__link[aria-current="page"]')).toContainText('Overview');
    await gotoFile(page, indexUrl + '#packages');
    await expect(page.locator('.cj-sidebar__link[href*="#packages"]')).not.toHaveAttribute('aria-current');
    await expect(page.locator('.cj-sidebar__link[href$="index.html"]')).toHaveAttribute('aria-current', 'page');
    await gotoFile(page, indexUrl);

    const fontMetrics = await page.evaluate(() => {
      const body = getComputedStyle(document.body);
      const button = getComputedStyle(document.querySelector('[data-cjdoc-theme-toggle]'));
      const heading = getComputedStyle(document.querySelector('main h1'));
      const code = getComputedStyle(document.querySelector('code'));
      return {body: body.fontFamily, button: button.fontFamily, heading: heading.fontFamily, code: code.fontFamily};
    });
    expect(fontMetrics.button).toBe(fontMetrics.body);
    // One system sans stack for prose and headings, one monospace stack for code.
    expect(fontMetrics.heading).toBe(fontMetrics.body);
    expect(fontMetrics.code).not.toBe(fontMetrics.body);

    const mutedContrast = await page.evaluate(() => {
      const channels = value => (value.match(/[\d.]+/g) || []).slice(0, 3).map(Number);
      const luminance = color => {
        const rgb = channels(color).map(channel => channel / 255).map(channel => channel <= .03928 ? channel / 12.92 : ((channel + .055) / 1.055) ** 2.4);
        return .2126 * rgb[0] + .7152 * rgb[1] + .0722 * rgb[2];
      };
      const text = getComputedStyle(document.querySelector('.cj-tree__module-label')).color;
      const background = getComputedStyle(document.body).backgroundColor;
      const foregroundLuminance = luminance(text);
      const backgroundLuminance = luminance(background);
      return (Math.max(foregroundLuminance, backgroundLuminance) + .05) / (Math.min(foregroundLuminance, backgroundLuminance) + .05);
    });
    expect(mutedContrast).toBeGreaterThanOrEqual(4.5);

    // Search lives in a modal dialog that the page creates on first request.
    const search = page.locator('[data-cjdoc-search]');
    const searchDialog = page.locator('[data-cjdoc-search-dialog]');
    const searchTrigger = page.locator('[data-cjdoc-search-trigger]');
    const results = page.locator('[data-cjdoc-results] [role="option"]');
    // Nothing is served for the dialogs themselves, and the trigger only gains
    // aria-controls once its dialog really exists.
    expect(await page.evaluate(() => document.querySelectorAll('dialog').length)).toBe(0);
    await expect(searchDialog).toHaveCount(0);
    await expect(search).toHaveCount(0);
    await expect(searchTrigger).toHaveAttribute('aria-haspopup', 'dialog');
    await expect(searchTrigger).toHaveAttribute('aria-expanded', 'false');
    expect(await searchTrigger.getAttribute('aria-controls')).toBeNull();
    await searchTrigger.click();
    await expect(searchDialog).toHaveCount(1);
    await expect(searchDialog).toBeVisible();
    await expect(searchTrigger).toHaveAttribute('aria-controls', 'cjdoc-search-dialog');
    await expect(searchTrigger).toHaveAttribute('aria-expanded', 'true');
    await expect(searchDialog).toHaveAttribute('id', 'cjdoc-search-dialog');
    await expect(searchDialog).toHaveAttribute('data-cjdoc-search-dialog', '');
    await expect(page.locator('#cjdoc-search-filters')).toHaveCount(1);
    await expect(page.locator('#cjdoc-search-results')).toHaveCount(1);
    await expect(page.locator('#cjdoc-search-input')).toHaveCount(1);
    // The created field inherits the root prefix from its trigger.
    expect(await search.evaluate(node => node.dataset.root)).toBe(
      await searchTrigger.evaluate(node => node.dataset.cjdocRootPrefix));
    const searchFont = await search.evaluate(node => getComputedStyle(node).fontFamily);
    expect(searchFont).toBe(fontMetrics.body);
    await expect(search).toBeFocused();
    await expect(search).toHaveAttribute('aria-expanded', 'false');
    await search.fill('ReferenceBox');
    await expect(results).not.toHaveCount(0);
    const referenceBoxResultCount = await results.count();
    expect(referenceBoxResultCount).toBeGreaterThanOrEqual(2);
    await expect(results.first()).toContainText('ReferenceBox');
    await expect(results.first().locator('.cj-search__hit-signature')).toBeVisible();
    await expect(results.first()).not.toContainText('cjdoc:v2');
    await search.press('ArrowDown');
    await expect(search).toHaveAttribute('aria-activedescendant', /cjdoc-search-result-/);
    await search.fill('no-such-declaration');
    await expect(results).toHaveCount(0);
    await expect(search).not.toHaveAttribute('aria-activedescendant');
    await search.fill('param:Int64');
    await expect(results).not.toHaveCount(0);
    await expect(results.filter({ hasText: 'normalize' })).not.toHaveCount(0);
    await search.fill('wat:foo');
    await expect(results).toHaveCount(0);
    await expect(search).toHaveAttribute('aria-expanded', 'false');
    await expect(page.locator('[data-cjdoc-search-status]')).toBeVisible();
    await search.fill('ReferenceBox');
    await clickOutside(page);
    await expect(searchDialog).toBeHidden();
    await expect(results).toHaveCount(0);
    await expect(search).toHaveAttribute('aria-expanded', 'false');
    await searchTrigger.click();
    await expect(results).toHaveCount(referenceBoxResultCount);
    // Reopening reuses the one created dialog instead of building another.
    expect(await page.evaluate(() => document.querySelectorAll('dialog').length)).toBe(1);
    await page.keyboard.press('Escape');
    await expect(searchDialog).toBeHidden();
    await expect(results).toHaveCount(0);
    await expect(searchTrigger).toBeFocused();
    // A dismissed dialog keeps the typed query but drops the result list.
    await searchTrigger.click();
    await expect(search).toHaveValue('ReferenceBox');
    await clickOutside(page);
    await expect(searchDialog).toBeHidden();
    await page.keyboard.press('Control+k');
    await expect(searchDialog).toBeVisible();
    await expect(search).toBeFocused();
    await expect(results).toHaveCount(referenceBoxResultCount);
    await page.keyboard.press('Escape');
    await expect(searchDialog).toBeHidden();

    await page.emulateMedia({ colorScheme: 'dark' });
    await page.evaluate(() => localStorage.removeItem('cjdoc-theme'));
    await page.reload();
    await expectStable(page);
    await expect(page.locator('html')).not.toHaveAttribute('data-theme');
    const systemDarkTokens = await page.evaluate(() => {
      const style = getComputedStyle(document.documentElement);
      return ['--cj-bg', '--cj-surface', '--cj-fg', '--cj-muted', '--cj-accent', '--cj-accent-soft']
        .map(name => style.getPropertyValue(name));
    });
    await page.locator('[data-cjdoc-theme-toggle]').click();
    await page.locator('[data-cjdoc-theme-value="dark"]').click();
    const explicitDarkTokens = await page.evaluate(() => {
      const style = getComputedStyle(document.documentElement);
      return ['--cj-bg', '--cj-surface', '--cj-fg', '--cj-muted', '--cj-accent', '--cj-accent-soft']
        .map(name => style.getPropertyValue(name));
    });
    expect(explicitDarkTokens).toEqual(systemDarkTokens);
    await page.keyboard.press('Escape');

    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    const packageUrl = new URL(packageHref, indexUrl).href;
    await gotoFile(page, packageUrl);
    await expect(page.locator('body')).toHaveAttribute('data-cjdoc-route', 'api');
    await expect(page.locator('.cj-sidebar__link[href*="#packages"][aria-current="page"]')).toHaveCount(0);
    await expect(page.locator('.cj-tree__link[aria-current="page"]')).toHaveCount(1);
    await expect(page.locator('.cj-decl-table__link')).not.toHaveCount(0);
    const classHref = await referenceBoxClassHref(page);
    const classUrl = new URL(classHref, packageUrl).href;
    await gotoFile(page, classUrl);
    await expect(page.locator('.cj-breadcrumbs')).toContainText('Package');
    // Select the owner-level guide section by its reader-facing heading, not a layout parent.
    const classUsages = page.locator('main .cj-usages').filter({
      has: page.getByRole('heading', { level: 2 }),
    });
    const classExternalDocs = page.locator('.cj-external');
    await expect(classUsages).toContainText('Getting started');
    await expect(classUsages).toHaveCount(1);
    const classGuide = classUsages.getByRole('link', { name: 'Getting started', exact: true });
    await expect(classGuide).toHaveCount(1);
    const guideUrl = new URL('concepts/guides/getting-started.html', indexUrl).href;
    expect(new URL(await classGuide.getAttribute('href'), classUrl).href).toBe(guideUrl);
    await classGuide.click();
    await expect(page).toHaveURL(guideUrl);
    await expect(page.locator('.cj-page-header h1')).toHaveText('Getting started');
    await page.goBack();
    await expect(page).toHaveURL(classUrl);
    await expect(classExternalDocs.locator('a')).toHaveAttribute('href', 'https://docs.example.test/1.1.3/libs/std/core/reference-box.html#referencebox');
    await expect(classExternalDocs).toContainText('version: 1.1.3');
    await expect(classExternalDocs).toContainText('format: cjdoc.symbol-index/1');
    await expect(classExternalDocs).toContainText('index: docs/std-symbol-index.json');
    await gotoFile(page, packageUrl);
    const stateHref = await page.locator('.cj-decl-table__link').filter({ hasText: 'ReferenceState' }).getAttribute('href');
    expect(stateHref).toBeTruthy();
    const stateUrl = new URL(stateHref, packageUrl).href;
    await gotoFile(page, stateUrl);
    await expect(page.locator('.cj-external')).toHaveCount(0);
    const bundleRoot = path.resolve(fixtureRoot, '..', 'doc-ir');
    const bundleManifest = JSON.parse(await readFile(path.resolve(bundleRoot, 'manifest.json'), 'utf8'));
    const diagnostics = [];
    const declarations = [];
    for (const shard of bundleManifest.shards) {
      if (shard.role === 'diagnostics') {
        diagnostics.push(...(JSON.parse(await readFile(path.resolve(bundleRoot, shard.path), 'utf8')).diagnostics ?? []));
      } else if (shard.role === 'declarations') {
        declarations.push(...(JSON.parse(await readFile(path.resolve(bundleRoot, shard.path), 'utf8')).declarations ?? []));
      }
    }
    const externalDocumentation = JSON.parse(await readFile(path.resolve(bundleRoot, 'modules/modules.json'), 'utf8')).externalDocumentation ?? [];
    const docIR = { diagnostics, declarations, externalDocumentation };
    const invalidHref = docIR.diagnostics.filter(item => item.code === 'CJDOC2313');
    expect(invalidHref).toHaveLength(1);
    expect(invalidHref[0]).toMatchObject({
      severity: 'warning',
      message: "external documentation index 'docs/std-symbol-index.json': invalid href for record 'html_reference_core.ReferenceState'",
    });
    const rejectedDeclaration = docIR.declarations.find(
      item => item.qualifiedName === 'html_reference_core.ReferenceState'
    );
    expect(rejectedDeclaration).toBeDefined();
    expect(docIR.externalDocumentation).not.toContainEqual(
      expect.objectContaining({ symbolId: rejectedDeclaration.id })
    );
    await gotoFile(page, classUrl);
    await expect(page.locator('.cj-tree__link[aria-current="page"]')).toContainText('ReferenceBox');
    await expect(page.locator('.cj-toc .cj-toc__link').filter({hasText:'normalize'})).toHaveCount(1);
    const memberFilter = page.locator('[data-cjdoc-member-filter]');
    const originFilter = page.locator('[data-cjdoc-member-origin]');
    // The member toolbar collapses behind one disclosure on narrow layouts.
    if (!(await memberFilter.isVisible())) {
      await page.locator('[data-cjdoc-member-filter-toggle]').click();
    }
    await expect(memberFilter).toBeVisible();
    await expect(originFilter).toHaveCount(1);
    await expect(originFilter.locator('option[value="declared"]')).toHaveCount(1);
    await expect(originFilter.locator('option[value="extension"]')).toHaveCount(1);
    await originFilter.selectOption('extension');
    const extensionMember = page.locator('[data-cjdoc-member][data-member-origin="extension"]');
    await expect(extensionMember).not.toHaveCount(0);
    await expect(extensionMember.first()).toContainText('extensionMarker');
    await extensionMember.first().locator('summary').click({position:{x:6,y:12}});
    await expect(extensionMember.first().locator('.cj-member__conditions')).toContainText('extension target');
    await originFilter.selectOption('');
    await memberFilter.fill('normalize');
    await expect(page.locator('[data-cjdoc-member][data-member-name="normalize"]')).toBeVisible();
    await expect(page.locator('[data-cjdoc-member][data-member-name="label"]')).toBeHidden();
    await expect(page.locator('[data-cjdoc-member-filter-status]')).toContainText('matching member');
    const normalizeForRestore = page.locator('details[data-cjdoc-member][data-member-name="normalize"]');
    await normalizeForRestore.locator(':scope > summary').click({position:{x:6,y:12}});
    const restoreHref = await memberActions(normalizeForRestore).locator('.cj-member-actions__item--standalone').getAttribute('href');
    expect(restoreHref).toBeTruthy();
    await page.evaluate(() => window.scrollTo(0, Math.min(520, document.documentElement.scrollHeight - innerHeight)));
    const readingY = await page.evaluate(() => window.scrollY);
    await memberActions(normalizeForRestore).locator('.cj-member-actions__item--standalone').click();
    await expect(page.locator('main h1')).toContainText('normalize');
    await page.goBack();
    await page.waitForTimeout(50);
    await expect(page.locator('[data-cjdoc-member-filter]')).toHaveValue('normalize');
    await expect(page.locator('details[data-cjdoc-member][data-member-name="normalize"]')).toHaveAttribute('open', '');
    expect(Math.abs((await page.evaluate(() => window.scrollY)) - readingY)).toBeLessThan(180);
    await memberFilter.fill('');
    const allMemberDetails = page.locator('details[data-cjdoc-member]');
    await expect(allMemberDetails).not.toHaveCount(0);
    expect(await allMemberDetails.count()).toBeGreaterThanOrEqual(20);
    const normalizeDetail = page.locator('details[data-cjdoc-member][data-member-name="normalize"]');
    const labelDetail = page.locator('details[data-cjdoc-member][data-member-name="label"]');
    // History restoration intentionally keeps the member open. Close it explicitly
    // before exercising the fresh one-action expansion path.
    await expect(normalizeDetail).toHaveAttribute('open', '');
    await normalizeDetail.locator(':scope > summary').click({position:{x:6,y:12}});
    await expect(normalizeDetail).not.toHaveAttribute('open', '');
    const typePageUrl = page.url();
    await normalizeDetail.locator(':scope > summary').click({position:{x:6,y:12}});
    await expect(normalizeDetail).toHaveAttribute('open', '');
    await expect(normalizeDetail.locator('.cj-member__body')).toContainText('Parameters');
    await expect(normalizeDetail.locator('.cj-member__body')).toContainText('Returns');
    await expect(normalizeDetail.locator('.cj-member__body')).toContainText('Requirements');
    expect(page.url()).toBe(typePageUrl);
    await labelDetail.locator('summary').click({position:{x:6,y:12}});
    await expect(labelDetail).toHaveAttribute('open', '');
    await expect(labelDetail.locator('.cj-usages')).toContainText('Getting started');
    const actions = memberActions(labelDetail);
    await expect(actions).toHaveAttribute('role', 'group');
    await expect(actions).toHaveAttribute('aria-label', 'Member actions');
    const labelSummaryId = await labelDetail.locator('.cj-member__summary').getAttribute('id');
    expect(labelSummaryId).toMatch(/-summary$/);
    await expect(actions).toHaveAttribute('aria-labelledby', new RegExp(labelSummaryId + '$'));
    await expect(actions).toHaveAccessibleName(/Member actions for.*label/);
    for (const selector of [
      '.cj-member-actions__toggle', '.cj-member-actions__item--standalone', '.cj-member-actions__item--source', '.cj-member-actions__item--copy',
    ]) {
      await expect(actions.locator(selector)).toHaveAttribute(
        'aria-labelledby', new RegExp(labelSummaryId + '$')
      );
    }
    await expect(actions.locator('.cj-member-actions__item--standalone'))
      .toHaveAccessibleName(/Open standalone API page.*label/);
    await expect(actions.locator('.cj-member-actions__item--source'))
      .toHaveAccessibleName(/View source code.*label/);
    await expect(actions.locator('.cj-member-actions__item')).toHaveCount(3);
    // The touch disclosure contributes one extra decorative glyph.
    await expect(actions.locator('.cj-icon[aria-hidden="true"]')).toHaveCount(4);
    await expect(actions.locator('.cj-member-actions__item--standalone')).toHaveAttribute('aria-label', 'Open standalone API page');
    await expect(actions.locator('.cj-member-actions__item--standalone')).toHaveAttribute('title', 'Open standalone API page');
    await expect(actions.locator('.cj-member-actions__item--source')).toHaveAttribute('aria-label', 'View source code');
    await expect(actions.locator('.cj-member-actions__item--source')).toHaveAttribute('title', 'View source code');
    await expect(actions.locator('.cj-member-actions__item--source')).toHaveAttribute('href', /github.com\/example\/reference\/blob\//);
    await expect(actions.locator('.cj-member-actions__item--copy')).toHaveAttribute('aria-label', 'Copy link');
    await expect(actions.locator('.cj-member-actions__item--copy')).toHaveAttribute('title', 'Copy link');
    const minActionSize = await actions.locator('.cj-member-actions__item').evaluateAll(
      (elements) => Math.min(...elements.map(element => Math.min(
        element.getBoundingClientRect().height, element.getBoundingClientRect().width)))
    );
    expect(minActionSize).toBeGreaterThanOrEqual(24);
    await actions.locator('.cj-member-actions__item--copy').focus();
    await expect(actions.locator('.cj-member-actions__item--copy')).toBeFocused();
    await actions.locator('.cj-member-actions__item--copy').click();
    await expect(actions.locator('.cj-member-actions__item--copy'))
      .toHaveAttribute('data-cjdoc-copy-state', 'copied');
    await expect(actions.locator('[data-cjdoc-copy-status]')).toHaveText('Link copied');
    await expect(actions.locator('.cj-member-actions__item--copy'))
      .toHaveAccessibleName(/Link copied.*label/);
    // Copy feedback must not replace the copy icon with a text button.
    await expect(actions.locator('.cj-member-actions__item--copy .cj-icon')).toHaveCount(1);
    await expect(normalizeDetail).toHaveAttribute('open', '');
    await expect(page.locator('.cj-overloads__title')).toHaveCount(2);
    const overloadGroups = page.locator('[data-cjdoc-overload-group]');
    await expect(overloadGroups).toHaveCount(2);
    const pingDetails = page.locator('details[data-cjdoc-member][data-member-name="ping"]');
    const pingGroup = overloadGroups.filter({ has: pingDetails.first() });
    await expect(pingGroup).toHaveCount(1);
    await expect(pingGroup).toHaveAttribute('data-overload-total', '2');
    await expect(pingGroup.locator('details[data-cjdoc-member][data-member-name="ping"]')).toHaveCount(2);
    const pingSummaryIds = await pingDetails.locator(':scope > .cj-member__summary').evaluateAll(nodes => nodes.map(node => node.id));
    expect(pingSummaryIds).toHaveLength(2);
    expect(new Set(pingSummaryIds).size).toBe(2);
    for (let index = 0; index < 2; index += 1) {
      const group = memberActions(pingDetails.nth(index));
      await expect(group).toHaveAttribute('aria-labelledby', new RegExp(pingSummaryIds[index] + '$'));
    }
    await expect(pingGroup.locator('[data-cjdoc-overload-count]')).toHaveText('2 overloads');
    await expect(page.locator('details[data-cjdoc-member][data-member-name="convert"]')).toHaveCount(2);
    // Filtering does not leave empty groups or falsely report that both match.
    await memberFilter.fill('ping Int64');
    await expect(pingGroup.locator('[data-cjdoc-overload-count]')).toHaveText('1 of 2 overloads');
    await expect(pingGroup.locator('details[data-cjdoc-member][data-member-name="ping"]:not([hidden])')).toHaveCount(1);
    await memberFilter.fill('doesNotExist');
    await expect(pingGroup).toBeHidden();
    await memberFilter.fill('');
    await expect(pingGroup.locator('[data-cjdoc-overload-count]')).toHaveText('2 overloads');
    await expect(pingGroup).toBeVisible();
    await pingDetails.nth(0).locator('summary').click({position:{x:6,y:12}});
    await pingDetails.nth(1).locator('summary').click({position:{x:6,y:12}});
    await expect(pingDetails.nth(0)).toHaveAttribute('open', '');
    await expect(pingDetails.nth(1)).toHaveAttribute('open', '');
    const normalizeAnchor = await normalizeDetail.getAttribute('id');
    expect(normalizeAnchor).toBeTruthy();
    await memberFilter.fill('label');
    await page.evaluate(anchor => { location.hash = anchor; }, normalizeAnchor);
    await expect(page.locator('#' + normalizeAnchor)).toHaveAttribute('open', '');
    await expect(page.locator('[data-cjdoc-member-filter-status]')).toContainText('Filters cleared');
    await page.reload();
    await expectStable(page);
    await expect(page.locator('#' + normalizeAnchor)).toHaveAttribute('open', '');
    const deepLinkTab = await page.context().newPage();
    const deepLinkErrors = [];
    pageErrors.set(deepLinkTab, deepLinkErrors);
    deepLinkTab.on('pageerror', error => deepLinkErrors.push(String(error)));
    await gotoFile(deepLinkTab, typePageUrl + '#' + normalizeAnchor);
    await expect(deepLinkTab.locator('#' + normalizeAnchor)).toHaveAttribute('open', '');
    await deepLinkTab.close();

    const longDetail = page.locator('details[data-cjdoc-member][data-member-name="veryLongOperation"]');
    await expect(longDetail).toHaveCount(1);
    const longSummary = longDetail.locator('summary .cj-signature-inline');
    await expect(longSummary).toContainText('destination!: String');
    const longStyle = await longSummary.evaluate(element => ({
      whiteSpace: getComputedStyle(element).whiteSpace,
      text: element.textContent,
    }));
    expect(longStyle.whiteSpace).not.toBe('nowrap');
    expect(longStyle.text).toContain('enabled!: Bool = true');
    await longDetail.locator('.cj-member__summary').focus();
    await page.keyboard.press('Enter');
    await expect(longDetail).toHaveAttribute('open', '');
    await expect(longDetail.locator('summary .cj-signature-inline')).toContainText('timeoutMs!: Int64 = 1000');

    const useDetail = page.locator('details[data-cjdoc-member][data-member-name="use"]');
    const useSummary = useDetail.locator('summary .cj-signature-inline');
    await expect(useSummary).toHaveText('public func use(label!: String = "Token", item!: Token): Unit');
    const localTypeLink = useSummary.getByRole('link', { name: 'Token', exact: true });
    await expect(localTypeLink).toHaveCount(1);
    await expect(useDetail).not.toHaveAttribute('open', '');
    const beforeTypeNavigation = page.url();
    await localTypeLink.focus();
    await expect(localTypeLink).toBeFocused();
    await page.keyboard.press('Enter');
    await expect(page.locator('.cj-page-header h1')).toHaveText('Token');
    const tokenPage = page.locator('main');
    await expect(tokenPage.locator('strong').filter({ hasText: /^bold$/ })).toBeVisible();
    await expect(tokenPage.locator('code').filter({ hasText: /^inline code$/ })).toBeVisible();
    await expect(tokenPage.getByRole('link', { name: 'safe link', exact: true }))
      .toHaveAttribute('href', 'https://example.test/reference');
    await expect(tokenPage.getByRole('heading', { name: 'Details', exact: true })).toBeVisible();
    const documentedList = tokenPage.locator('ul').filter({
      has: page.getByText('A documented item.', { exact: true }),
    });
    await expect(documentedList).toBeVisible();
    await expect(documentedList.locator(':scope > li')).toHaveText([
      'A documented item.', 'Another documented item.',
    ]);
    await expect(tokenPage.locator('pre code[data-language="cangjie"]')).toContainText('let answer = 42');
    await page.goBack();
    await expect(page).toHaveURL(beforeTypeNavigation);
    await expect(useDetail).not.toHaveAttribute('open', '');
    await useDetail.locator('summary').click({position:{x:6,y:12}});
    await expect(useDetail.locator('summary .cj-signature-inline'))
      .toContainText('label!: String = "Token", item!: Token');
    const useHref = await memberActions(useDetail).locator('.cj-member-actions__item--standalone').getAttribute('href');
    await gotoFile(page, new URL(useHref, classUrl).href);
    const useSignature = page.locator('.cj-signature code');
    await expect(useSignature).toContainText('label!: String = "Token", item!: Token');
    await page.goBack();
    await expectStable(page);

    await expect(page.locator('main header.cj-page-header').getByRole('link', {name: 'View source', exact: true}))
      .toHaveAttribute('href', /github\.com\/example\/reference\/blob\//);
    const memberHref = await memberActions(normalizeDetail).locator('.cj-member-actions__item--standalone').getAttribute('href');
    const memberUrl = new URL(memberHref, classUrl).href;
    await gotoFile(page, memberUrl);
    await expect(page.locator('.cj-breadcrumbs')).toContainText('ReferenceBox');
    await expect(page.locator('#cjdoc-sidebar [aria-current="page"]')).toHaveCount(0);
    // Both the package row and the type row mark themselves as ancestors; the
    // type row nests inside the package row, so match each row's own link.
    await expect(page.locator('[data-cjdoc-tree-item="package"] > .cj-tree__row > .cj-tree__link--ancestor')).toHaveCount(1);
    await expect(page.locator('[data-cjdoc-tree-item="type"] > .cj-tree__row > .cj-tree__link--ancestor')).toContainText('ReferenceBox');
    await expect(page.locator('.cj-breadcrumbs')).toContainText('ReferenceBox');
    await expect(page.locator('main h1')).toContainText('normalize');
    await expect(page.locator('.cj-contracts h2')).toHaveText('Behavior');
    await expect(page.locator('.cj-contracts')).toContainText('Requirements');
    await expect(page.locator('.cj-contracts')).toContainText('Performance');
    const hiddenTarget = page.locator('dt').filter({ hasText: 'HiddenGuideTarget' });
    await expect(hiddenTarget).toHaveText('HiddenGuideTarget');
    await expect(hiddenTarget.locator('a')).toHaveCount(0);
    await expect(page.locator('.cj-toc')).toContainText('Parameters');
    await expect(page.locator('.cj-toc')).toContainText('Returns');
    const copyButton = page.locator('.cj-code__copy').first();
    await expect(copyButton).toHaveCount(1);
    await copyButton.click();
    await expect(copyButton).toHaveAttribute('data-cjdoc-copy-state', 'copied');

    await gotoFile(page, classUrl);
    const labelHref = await memberActions(page.locator('details[data-cjdoc-member][data-member-name="label"]')).locator('.cj-member-actions__item--standalone').getAttribute('href');
    expect(labelHref).toBeTruthy();
    await gotoFile(page, new URL(labelHref, classUrl).href);
    await expect(page.locator('.cj-usages:not(.cj-bindings)')).toContainText('Getting started');
    await expectStable(page);
  });

  test('package filter never creates an empty selectable option for conceptual entries', async ({ page }) => {
    await openIndex(page);

    await page.locator('[data-cjdoc-search-trigger]').click();
    const packageFilter = page.locator('[data-cjdoc-package]');
    const kindFilter = page.locator('[data-cjdoc-kind]');
    await expect(packageFilter).toBeVisible();
    await expect(packageFilter).toHaveAttribute('aria-label', 'Filter by package');
    await expect(packageFilter.locator('option').first()).toHaveText('All packages');
    await expect(packageFilter.locator('option[value=""]')).toHaveCount(1);
    await expect(kindFilter.locator('option[value=""]')).toHaveCount(1);

    const options = await packageFilter.locator('option').evaluateAll(elements =>
      elements.map(option => ({value: option.value, label: option.textContent.trim()})));
    expect(options.length).toBeGreaterThan(1);
    expect(options.slice(1).every(option => option.value.trim() && option.label)).toBe(true);

    // The first ArrowDown/select action must not choose the formerly injected
    // empty option, which appeared as a blank control with the focus ring.
    await packageFilter.selectOption({index: 1});
    await expect(packageFilter).not.toHaveValue('');
    await expect(packageFilter).toHaveValue(options[1].value);
    await packageFilter.selectOption('');
    await expect(packageFilter).toHaveValue('');

    // Omitting a package is legitimate for conceptual search hits.
    await page.locator('[data-cjdoc-search]').fill('Getting started');
    await expect(page.locator('[data-cjdoc-results] [role="option"]')).not.toHaveCount(0);
  });

  for (const [locale, rootUrl, visibleLabel] of [
    ['en', indexUrl, 'constructor'], ['zh-CN', zhIndexUrl, '构造器'],
  ]) {
    test(`${locale}: visible constructor category selects real constructor results`, async ({page}) => {
      test.skip(!rootUrl, 'the locale reference fixture is not configured');
      await gotoFile(page, rootUrl);
      await openSearchDialog(page);
      const kindFilter = page.locator('[data-cjdoc-kind]');
      await kindFilter.selectOption({label: visibleLabel});
      await expect(kindFilter).toHaveValue('constructor');
      const rows = await expectSearchRows(page, 2);
      expect(rows.map(row => row.name)).toEqual(['init', 'init']);
      await expect(page.locator('[data-cjdoc-results] .cj-kind[data-kind="constructor"]'))
        .toHaveCount(2);
      await expectStable(page);
    });
  }

  test('Chinese package filter retains a readable default and nonblank choices', async ({ page }) => {
    test.skip(!zhIndexUrl, 'CJDOC_HTML_FIXTURE_ZH is not configured');
    pageErrors.set(page, []);
    page.on('pageerror', error => pageErrors.get(page).push(String(error)));
    await page.goto(zhIndexUrl);
    await expectStable(page);
    await page.locator('[data-cjdoc-search-trigger]').click();
    const packageFilter = page.locator('[data-cjdoc-package]');
    await expect(packageFilter.locator('option').first()).toHaveText('全部包');
    await expect(packageFilter.locator('option[value=""]')).toHaveCount(1);
    const labels = await packageFilter.locator('option').evaluateAll(elements =>
      elements.slice(1).map(option => option.textContent.trim()));
    expect(labels.length).toBeGreaterThan(0);
    expect(labels.every(Boolean)).toBe(true);
    await packageFilter.selectOption({index: 1});
    await expect(packageFilter).not.toHaveValue('');
  });

  test('package rows expose generic identity and projected counts', async ({ page }) => {
    await openIndex(page);
    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    const packageUrl = new URL(packageHref, indexUrl).href;
    await gotoFile(page, packageUrl);
    const row = page.locator('tr.cj-decl-table__row[data-member-name="ReferenceBox"][data-member-kind="class"]');
    await expect(row).toHaveCount(1);
    // Package rows carry the navigation label, the kind and a one-line summary.
    await expect(row.locator('.cj-decl-table__link code')).toHaveText('ReferenceBox<T>');
    // The visible kind heading already names the kind; the row does not
    // repeat it in a third column.
    await expect(row.locator('.cj-decl-table__kind')).toHaveCount(0);
    // No signature, badges or nested links survive on package rows.
    await expect(row.locator('.cj-signature-inline')).toHaveCount(0);
    await expect(row.locator('a a')).toHaveCount(0);
    await expect(page.locator('#classes')).toHaveText('Classes (2)');
    const overloads = page.locator('tr.cj-decl-table__row[data-member-name="packageOperation"]');
    await expect(overloads).toHaveCount(2);
    const labels = await overloads.locator('.cj-decl-table__link code').allTextContents();
    expect(labels[0]).not.toBe(labels[1]);
    await expect(overloads.filter({hasText: 'SourceValue'}).locator('.cj-decl-table__link code')).toHaveText(
      'packageOperation<SourceValue, DestinationValue>(ReferenceBox<SourceValue>, ReferenceBox<DestinationValue>, String)');
    expect(await overloads.filter({hasText: 'value!: Int64'}).count()).toBe(0);
    const href = await row.locator('.cj-decl-table__link').getAttribute('href');
    await row.locator('.cj-decl-table__link').focus();
    await page.keyboard.press('Tab');
    await page.keyboard.press('Shift+Tab');
    await expect(row.locator('.cj-decl-table__link')).toBeFocused();
    await page.keyboard.press('Enter');
    await expect(page).toHaveURL(new URL(href, packageUrl).href);
    for (const viewport of [{width: 1440, height: 900}, {width: 1024, height: 768}, {width: 390, height: 844}]) {
      await page.setViewportSize(viewport);
      await gotoFile(page, packageUrl);
      const metrics = await page.evaluate(() => ({
        width: document.documentElement.clientWidth, scroll: document.documentElement.scrollWidth,
        names: [...document.querySelectorAll('.cj-decl-table__link code')].every(node => {
          const style = getComputedStyle(node);
          return style.overflow !== 'hidden' && node.scrollWidth <= node.clientWidth + 1;
        }),
        summariesFull: [...document.querySelectorAll('.cj-decl-table__summary')].every(node =>
          node.scrollHeight <= node.clientHeight + 1),
      }));
      expect(metrics.scroll).toBeLessThanOrEqual(metrics.width + 1);
      expect(metrics.names).toBe(true);
      // Summaries are never clamped: the complete authored text stays readable.
      expect(metrics.summariesFull).toBe(true);
    }
    await expectStable(page);
  });

  test('conceptual pages share the shell and work without search', async ({ page }) => {
    await openIndex(page);
    const conceptUrl = new URL('concepts/index.html', indexUrl).href;
    await gotoFile(page, conceptUrl);
    await expect(page.locator('body')).toHaveAttribute('data-cjdoc-route', 'concept');
    await expect(page.locator('.cj-page-header h1')).toContainText('Project guide');
    // Conceptual pages keep the same lazy shell: no search DOM until asked.
    await expect(page.locator('[data-cjdoc-search]')).toHaveCount(0);
    await expect(page.locator('[data-cjdoc-search-dialog]')).toHaveCount(0);
    await expect(page.locator('.cj-code__copy')).toHaveCount(1);
    await page.locator('[data-cjdoc-search-trigger]').click();
    await expect(page.locator('[data-cjdoc-search-dialog]')).toHaveCount(1);
    await page.locator('[data-cjdoc-search]').fill('ReferenceBox');
    await expect(page.locator('[data-cjdoc-results] [role="option"]')).not.toHaveCount(0);
    await page.locator('[data-cjdoc-search-dialog]').press('body', {key: 'Escape'});
    await page.locator('[data-cjdoc-theme-toggle]').click();
    await expect(page.locator('[data-cjdoc-theme-popover]')).toBeVisible();
    await page.keyboard.press('Escape');
    const guideUrl = new URL('concepts/guides/getting-started.html', indexUrl).href;
    await gotoFile(page, guideUrl);
    await expect(page.locator('.cj-page-header h1')).toContainText('Getting started');
    await expect(page.locator('.cj-breadcrumbs')).toContainText('Concepts');
    await expect(page.locator('.cj-bindings')).toContainText('Linked');
    const boundApiLinks = page.locator('.cj-bindings a[href$="/index.html"]');
    await expect(boundApiLinks).toHaveCount(2);
    expect(await boundApiLinks.nth(0).getAttribute('href')).not.toBe(
      await boundApiLinks.nth(1).getAttribute('href')
    );
    // Captured binding languages are machine metadata; the reader exposes the version.
    await expect(page.locator('.cj-bindings')).toContainText('fixture-v1');
    await expect(page.locator('.cj-bindings a[href="phish"]')).toHaveCount(0);
    await expect(page.locator('.cj-bindings')).toContainText('Not available in this audience');
    await expect(page.locator('pre').filter({ hasText: 'cjdoc-bind target="html_reference_extra.ExtraBox"' })).toHaveCount(1);
    const placement = await page.evaluate(() => {
      const index = document.querySelector('main .cj-bindings');
      const chips = [...document.querySelectorAll('main .cj-binding')].filter(chip => !index.contains(chip));
      const paragraph = [...document.querySelectorAll('main p')].find(node => node.textContent.includes('Choose a package from the API index'));
      const fenced = [...document.querySelectorAll('main pre')].find(node => node.textContent.includes('cjdoc-bind target="html_reference_extra.ExtraBox"'));
      const follows = (first, second) => !!(first && second && (first.compareDocumentPosition(second) & Node.DOCUMENT_POSITION_FOLLOWING));
      return { chips: chips.length, paragraphBeforeFirstChip: follows(paragraph, chips[0]),
        chipsBeforeFencedCode: chips.every(chip => follows(chip, fenced)),
        indexAfterBodyCode: follows(fenced, index) };
    });
    expect(placement).toEqual({ chips: 3, paragraphBeforeFirstChip: true, chipsBeforeFencedCode: true, indexAfterBodyCode: true });
    await expectStable(page);
  });

  test('reader preferences: Example output folds without losing whitespace, escaping, or the clipboard payload', async ({page, context, browser}) => {
    const guide = 'concepts/guides/getting-started.html';
    const expected = '  <script>globalThis.exampleOutputRan = true</script>\tvalue\n\n' +
      Array.from({length: 11}, (_, index) => `${index + 3}\n`).join('');
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {origin: httpOrigin});
    await page.setViewportSize({width: 320, height: 650});
    await page.goto(new URL(guide, httpBaseUrl).href);
    const pair = page.locator('.cj-example-pair--prose');
    const output = pair.locator('.cj-example-pair__output');
    const code = pair.locator('.cj-example-pair__code pre code');
    const transcript = output.locator('pre code');
    const disclosure = output.locator('summary');
    const codeBlock = pair.locator('.cj-example-pair__code pre');
    const ordinary = page.locator('pre').filter({hasText: 'cjdoc-bind target="html_reference_extra.ExtraBox"'});
    const standalone = page.locator('pre').filter({hasText: 'id:' + '\t\t' + '0123456789abcdef'.repeat(4)});
    const overflowsX = block => block.evaluate(node => node.scrollWidth > node.clientWidth);
    const source = await code.textContent();
    expect(await overflowsX(codeBlock)).toBe(true);
    expect(await overflowsX(ordinary)).toBe(true);
    await page.locator('[data-cjdoc-theme-toggle]').click();
    await page.getByRole('group', {name: 'Long code lines'})
      .getByRole('button', {name: 'Wrap', exact: true}).click();
    await page.keyboard.press('Escape');
    await expect(codeBlock).toHaveCSS('white-space', 'pre-wrap');
    await expect(ordinary).toHaveCSS('white-space', 'pre-wrap');
    expect(await overflowsX(codeBlock)).toBe(false);
    expect(await overflowsX(ordinary)).toBe(false);
    await expect(standalone).toHaveCSS('white-space', 'pre');
    expect(await overflowsX(standalone)).toBe(true);
    expect(await standalone.locator('code').textContent()).toBe('id:\t\t' + '0123456789abcdef'.repeat(4) + '\n');
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(320);
    await expect(output.getByText('Expected output', {exact: true})).toBeVisible();
    await expect(transcript).toBeHidden();
    await pair.getByRole('button', {name: 'Copy code', exact: true}).click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toBe(source);
    expect(await code.textContent()).toBe(source);
    await output.getByRole('button', {name: 'Copy output', exact: true}).click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toBe(expected);
    await expect(transcript).toBeHidden();
    await expect(disclosure.getByText('Show all 13 lines', {exact: true})).toBeVisible();
    await disclosure.press('Enter');
    await expect(transcript).toBeVisible();
    await expect(output.locator('pre')).toHaveCSS('white-space', 'pre');
    expect(await overflowsX(output.locator('pre'))).toBe(true);
    expect(await transcript.textContent()).toBe(expected);
    await expect(output.locator('script')).toHaveCount(0);
    await expect(disclosure.getByText('Hide output', {exact: true})).toBeVisible();
    await disclosure.press('Enter');
    await expect(transcript).toBeHidden();

    const offline = await browser.newContext({javaScriptEnabled: false, viewport: {width: 390, height: 844}});
    try {
      const file = await offline.newPage();
      await file.goto(new URL(guide, indexUrl).href);
      const localCase = file.locator('.cj-example-pair--prose');
      const localSummary = localCase.locator('.cj-example__summary');
      const localCode = localCase.locator('.cj-example-pair__code pre code');
      await expect(localCode).toBeVisible();
      await localSummary.press('Enter');
      await expect(localCode).toBeHidden();
      await localSummary.press('Enter');
      await expect(localCode).toBeVisible();
      await file.getByText('Show all 13 lines', {exact: true}).click();
      const localOutput = file.locator('.cj-example-pair__output pre code');
      await expect(localOutput).toBeVisible();
      expect(await localOutput.textContent()).toBe(expected);
      await localCase.locator('.cj-example-pair__disclosure summary').press('Enter');
      await localSummary.press('Enter');
      await expect(localOutput).toBeHidden();
      await file.emulateMedia({media: 'print'});
      await expect(localOutput).toBeVisible();
      await expect(localOutput.locator('..')).toHaveCSS('white-space', 'pre-wrap');
    } finally {
      await offline.close();
    }
  });

  test('reader preferences: whole examples and long outputs restore independently', async ({page}) => {
    await page.goto(new URL('concepts/guides/getting-started.html', httpBaseUrl).href);
    const trigger = page.locator('[data-cjdoc-theme-toggle]');
    const option = (name, choice) => page.getByRole('group', {name, exact: true})
      .getByRole('button', {name: choice, exact: true});
    const pair = page.locator('.cj-example-pair--prose');
    const summary = pair.locator('.cj-example__summary');
    const input = pair.locator('.cj-example-pair__code pre');
    const output = pair.locator('.cj-example-pair__output pre');
    const disclosure = pair.locator('.cj-example-pair__disclosure summary');

    await trigger.click();
    await option('Examples by default', 'Collapsed').click();
    await option('Long output by default', 'Expanded').click();
    await page.reload();
    await expect(summary).toBeVisible();
    await expect(input).toBeHidden();
    await expect(output).toBeHidden();
    await summary.press('Enter');
    await expect(output).toBeVisible();
    await expect(output.getByText('13', {exact: false})).toBeVisible();

    await disclosure.press('Enter');
    await trigger.click();
    await option('Long code lines', 'Wrap').click();
    await option('Font', 'Serif').click();
    await page.keyboard.press('Escape');
    await expect(input).toBeVisible();
    await expect(output).toBeHidden();
    await page.reload();
    await expect(input).toBeHidden();
    await summary.press('Enter');
    await expect(output).toBeVisible();

    await trigger.click();
    await option('Long output by default', 'Collapsed').click();
    await option('Examples by default', 'Expanded').click();
    await page.reload();
    await expect(input).toBeVisible();
    await expect(output).toBeHidden();
  });

  test('reader preferences: display controls still work when local storage is denied', async ({page, context}) => {
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await context.addInitScript(() => {
      Object.defineProperty(window, 'localStorage', {
        get() { throw new DOMException('Storage denied', 'SecurityError'); },
      });
    });
    await page.goto(new URL('concepts/guides/getting-started.html', httpBaseUrl).href);
    const trigger = page.locator('[data-cjdoc-theme-toggle]');
    const dialog = page.getByRole('dialog', {name: 'Display'});
    const option = (name, choice) => dialog.getByRole('group', {name, exact: true})
      .getByRole('button', {name: choice, exact: true});
    const pair = page.locator('.cj-example-pair--prose');
    const input = pair.locator('.cj-example-pair__code pre');
    const output = pair.locator('.cj-example-pair__output pre');
    await trigger.click();
    await option('Theme', 'Dark').click();
    await option('Long code lines', 'Wrap').click();
    await option('Examples by default', 'Collapsed').click();
    await option('Long output by default', 'Expanded').click();
    await page.keyboard.press('Escape');
    await expect(page).toHaveURL(/theme=dark/);
    await expect(input).toBeHidden();
    await pair.locator('.cj-example__summary').press('Enter');
    await expect(input).toHaveCSS('white-space', 'pre-wrap');
    await expect(output).toBeVisible();
    await pair.locator('.cj-example-pair__disclosure summary').press('Enter');
    await expect(output).toBeHidden();

    await trigger.click();
    await dialog.getByRole('button', {name: 'Reset display settings'}).click();
    await expect(dialog.getByRole('status')).toHaveText('Display settings reset.');
    await page.keyboard.press('Escape');
    await expect(page).toHaveURL(/theme=system/);
    await expect(input).toBeVisible();
    await expect(input).toHaveCSS('white-space', 'pre');
    await expect(output).toBeHidden();
    expect(errors).toEqual([]);
  });



  for (const hiddenBy of ['collapse', 'filter']) {
    test(`mobile drawer wraps focus after ${hiddenBy} hides a lazy branch`, async ({ page }) => {
      await page.setViewportSize({ width: 390, height: 844 });
      await openIndex(page);
      await page.locator('[data-cjdoc-menu]').click();
      const sidebar = page.locator('#cjdoc-sidebar');
      const tailLabel = await sidebar.locator('button[aria-expanded]').last().getAttribute('aria-label');
      const tailToggle = sidebar.getByRole('button', { name: tailLabel, exact: true });
      if (await tailToggle.getAttribute('aria-expanded') !== 'true') await tailToggle.click();
      const branch = page.locator(`[id=${JSON.stringify(await tailToggle.getAttribute('aria-controls'))}]`);
      const retainedLink = branch.locator('a[href]').last();
      await expect(retainedLink).toBeVisible();
      if (hiddenBy === 'collapse') await tailToggle.click();
      else await sidebar.locator('[data-cjdoc-sidebar-filter]').fill('ReferenceBox');
      await expect(retainedLink).toBeHidden();
      const first = sidebar.locator('[data-cjdoc-sidebar-close]');
      const last = sidebar.locator('a[href], button, input, [tabindex]')
        .filter({ visible: true }).last();
      await first.focus();
      await page.keyboard.press('Shift+Tab');
      await expect(last).toBeFocused();
      await page.keyboard.press('Tab');
      await expect(first).toBeFocused();
      await expectStable(page);
    });
  }

  test('mobile drawer, narrow TOC, filters, and CSS zoom remain usable', async ({ page }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await openIndex(page);
    const menu = page.locator('[data-cjdoc-menu]');
    await menu.click();
    const sidebar = page.locator('#cjdoc-sidebar');
    await expect(sidebar).toHaveAttribute('role', 'dialog');
    await expect(sidebar).toHaveAttribute('aria-modal', 'true');
    await expect(page.locator('.cj-main')).toHaveAttribute('inert', '');
    await expect(page.locator('[data-cjdoc-sidebar-close]')).toBeFocused();
    await page.keyboard.press('Escape');
    await expect(menu).toBeFocused();
    await expect(page.locator('.cj-main')).not.toHaveAttribute('inert', '');

    await page.setViewportSize({ width: 1180, height: 1000 });
    await openIndex(page);
    await expect(page.locator('.cj-toc')).toBeHidden();
    await expect(page.locator('[data-cjdoc-mobile-toc]')).toBeVisible();
    // Kind and package filters live inside the search dialog at every width.
    await page.locator('[data-cjdoc-search-trigger]').click();
    await expect(page.locator('#cjdoc-search-filters')).toBeVisible();
    await expect(page.locator('[data-cjdoc-kind]')).toBeVisible();
    await expect(page.locator('[data-cjdoc-package]')).toBeVisible();
    await page.keyboard.press('Escape');
    await expect(page.locator('[data-cjdoc-search-dialog]')).toBeHidden();

    await page.setViewportSize({ width: 390, height: 844 });
    await openIndex(page);
    await expect(page.locator('[data-cjdoc-mobile-toc]')).toBeVisible();
    await page.evaluate(() => { document.documentElement.style.zoom = '2'; });
    const zoomMetrics = await page.evaluate(() => {
      const toggle = document.querySelector('[data-cjdoc-theme-toggle]');
      return {scrollWidth: document.documentElement.scrollWidth, clientWidth: document.documentElement.clientWidth,
        buttonWidth: toggle.getBoundingClientRect().width, buttonScrollWidth: toggle.scrollWidth};
    });
    expect(zoomMetrics.scrollWidth).toBeLessThanOrEqual(zoomMetrics.clientWidth + 1);
    expect(zoomMetrics.buttonWidth).toBeGreaterThanOrEqual(zoomMetrics.buttonScrollWidth);
    await expectStable(page);
  });

  test('declaration header keeps source and copy link together on desktop and mobile', async ({page, context}) => {
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], {origin: httpOrigin});
    await page.goto(httpBaseUrl + 'index.html');
    await page.locator('ul.cj-package-index > li > a').first().click();
    await referenceBoxClassLink(page).click();

    const header = page.locator('main header.cj-page-header');
    const source = header.getByRole('link', {name: 'View source', exact: true});
    const copy = header.getByRole('button', {name: 'Copy link', exact: true});
    await expect(source).toHaveAttribute('href', /^https:\/\/github\.com\/example\/reference\/blob\/[0-9a-f]{40}\/.*\/src\/reference\.cj#L\d+/);
    await expect(source).toHaveAttribute('rel', 'noreferrer');
    for (const width of [1440, 320]) {
      await page.setViewportSize({width, height: 800});
      await expect(source).toBeInViewport();
      await expect(copy).toBeInViewport();
      const [sourceBox, copyBox, signatureBox] = await Promise.all([
        source.boundingBox(), copy.boundingBox(), header.locator('.cj-signature').boundingBox(),
      ]);
      expect(copyBox.x).toBeGreaterThanOrEqual(sourceBox.x + sourceBox.width);
      expect(copyBox.y).toBeCloseTo(sourceBox.y, 0);
      expect(copyBox.y + copyBox.height).toBeLessThan(signatureBox.y);
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
    }
    const route = await copy.getAttribute('data-cjdoc-copy-link');
    await copy.click();
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText()))
      .toBe(declarationUrl(route, page.url()));

    await page.emulateMedia({media: 'print'});
    await expect(header.locator('[data-cjdoc-copy-link]')).toBeHidden();
    await expect(source).toBeVisible();
  });

  test('dense type member cards retain complete signatures and bounded height', async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    await openIndex(page);
    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    const packageUrl = new URL(packageHref, indexUrl).href;
    await gotoFile(page, packageUrl);
    const classHref = await referenceBoxClassHref(page);
    const classUrl = new URL(classHref, packageUrl).href;
    await gotoFile(page, classUrl);
    const browser = page.locator('[data-cjdoc-member-browser]');
    await browser.scrollIntoViewIfNeeded();
    const metrics = await page.locator('details[data-cjdoc-member] > summary').evaluateAll(nodes => {
      const heights = nodes.map(node => node.getBoundingClientRect().height);
      return { count: heights.length, max: Math.max(...heights), average: heights.reduce((a, b) => a + b, 0) / heights.length };
    });
    expect(metrics.count).toBeGreaterThanOrEqual(20);
    // The redesigned cards show name, complete signature and summary on separate rows.
    expect(metrics.max).toBeLessThan(145);
    expect(metrics.average).toBeLessThan(132);
    await expect(page.locator('details[data-cjdoc-member] > summary .cj-signature-inline'))
      .toHaveCount(metrics.count);
  });

  test('implementors are keyboard navigable and print while collapsed without scripts', async ({ browser }) => {
    const context = await browser.newContext({ javaScriptEnabled: false, viewport: { width: 320, height: 640 } });
    try {
      const page = await context.newPage();
      await page.goto(indexUrl);
      await page.locator('.cj-package-index a').filter({ hasText: 'html_reference_extra' }).click();
      await page.locator('tr[data-member-name="ExtraReader"] .cj-decl-table__link').click();
      const section = page.locator('main .cj-reverse-types');
      const summary = section.locator('summary');
      await expect(summary).toHaveText('Implementors · 2');
      const links = section.getByRole('link');
      await summary.press('Enter');
      await expect(links).toHaveText(['html_reference_extra.EmptyReader', 'html_reference_extra.ExtraBox']);
      await expect(section.locator('li span')).toHaveText(Array(2).fill('Module: html_reference_extra · resolved'));
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(320);
      await summary.press('Space');
      await expect(section).not.toHaveAttribute('open');
      await page.emulateMedia({ media: 'print' });
      await expect(section.locator('li a').last()).toBeVisible();
      await page.emulateMedia({ media: 'screen' });
      await summary.press('Enter');
      await page.keyboard.press('Tab');
      await expect(links.first()).toBeFocused();
      await page.keyboard.press('Enter');
      await expect(page.locator('main h1')).toContainText('EmptyReader');
    } finally {
      await context.close();
    }
  });

  test('extension page exposes owned members and accurate navigation in file and HTTP modes', async ({ page, browser }) => {
    let offlineExtensionUrl;
    for (const start of [indexUrl, httpBaseUrl + 'index.html']) {
      await page.goto(start);
      await expectStable(page);
      await page.locator('ul.cj-package-index > li > a').first().click();
      await referenceBoxClassLink(page).click();
      const typeUrl = page.url();
      const extensionLink = page.locator('main .cj-reverse-types a');
      await expect(extensionLink).toHaveText('html_reference_core.ReferenceBox<T>');
      const listedUrl = declarationUrl(await extensionLink.getAttribute('href'), typeUrl);
      const extensionMember = page.locator(
        'details[data-cjdoc-member][data-member-origin="extension"][data-member-name="extensionMarker"]'
      );
      await expect(extensionMember).toHaveCount(1);
      await extensionMember.locator('summary').click({position:{x:6,y:12}});
      await extensionMember.locator('.cj-member__origin a').click();
      const extensionUrl = page.url();
      expect(declarationUrl(extensionUrl)).toBe(listedUrl);
      if (start === indexUrl) offlineExtensionUrl = extensionUrl;
      await expect(page.locator('main h1')).toContainText('Extension ReferenceBox<T>');
      await expect(page.locator('.cj-breadcrumbs li[aria-current="page"]')).toContainText('Extension');
      const ownMember = page.locator('details[data-cjdoc-member][data-member-name="extensionMarker"]');
      await expect(ownMember).toHaveCount(1);
      await expect(page.locator('.cj-toc .cj-toc__link').filter({hasText:'extensionMarker'})).toHaveCount(1);
      await ownMember.locator('summary').click({position:{x:6,y:12}});
      await expect(ownMember.locator('.cj-member__body')).toBeVisible();
      await expect(ownMember).toContainText('Member supplied by an extension.');
      const standalone = memberActions(ownMember).locator('.cj-member-actions__item--standalone');
      await expect(standalone).toHaveAttribute('href', /\/ReferenceBox\/extensionMarker-case-9\/signature-[^/]+\/index\.html$/);
      const standaloneUrl = declarationUrl(await standalone.getAttribute('href'), extensionUrl);
      const target = page.locator('.cj-relations a.cj-relations__target');
      await expect(target).toHaveCount(1);
      await target.click();
      await expect(page).toHaveURL(declarationUrl(typeUrl));
      await page.goBack();
      await expect(page).toHaveURL(declarationUrl(extensionUrl));
      if (!(await ownMember.evaluate(node => node.open))) {
        await ownMember.locator('summary').click({position:{x:6,y:12}});
      }
      // Row actions stay pointer-reachable when the pointer enters the row.
      await ownMember.hover();
      await expect(memberActions(ownMember)).toHaveCSS('pointer-events', 'auto');
      await expect(memberActions(ownMember).locator('.cj-member-actions__list'))
        .toHaveCSS('opacity', '1');
      await standalone.click();
      await expect(page).toHaveURL(standaloneUrl);
      await expect(page.locator('main h1')).toContainText('extensionMarker');
      const extensionCrumb = page.locator('.cj-breadcrumbs a').filter({ hasText: 'Extension ReferenceBox<T>' });
      await expect(extensionCrumb).toHaveCount(1);
      expect(declarationUrl(await extensionCrumb.getAttribute('href'), page.url()))
        .toBe(declarationUrl(extensionUrl));
      await page.goBack();
      await expectStable(page);
    }
    const context = await browser.newContext({ javaScriptEnabled: false });
    try {
      const offlinePage = await context.newPage();
      await offlinePage.goto(offlineExtensionUrl);
      const member = offlinePage.locator('details[data-cjdoc-member][data-member-name="extensionMarker"]');
      await expect(member).toHaveCount(1);
      await member.locator('summary').click({position:{x:6,y:12}});
      await expect(member.locator('.cj-member__body')).toBeVisible();
      await expect(offlinePage.locator('.cj-relations a.cj-relations__target')).toHaveCount(1);
    } finally {
      await context.close();
    }
  });

  test('tablet reference content is visible without a viewport-sized blank row', async ({ page }) => {
    await page.setViewportSize({ width: 1024, height: 768 });
    await openIndex(page);
    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    const packageUrl = new URL(packageHref, indexUrl).href;
    await gotoFile(page, packageUrl);
    const classHref = await referenceBoxClassHref(page);
    const classUrl = new URL(classHref, packageUrl).href;
    await gotoFile(page, classUrl);
    const top = await page.locator('.cj-main .cj-breadcrumbs').evaluate(element => element.getBoundingClientRect().top);
    expect(top).toBeLessThan(768);
    await expect(page.locator('.cj-main h1')).toBeVisible();
  });

  test('breakpoint layouts stay inside the viewport', async ({ page }) => {
    for (const width of [760, 761, 1180, 1181, 1440]) {
      await page.setViewportSize({ width, height: 1000 });
      await openIndex(page);
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
    }
  });
  test('Chinese API reference keeps compact member semantics', async ({ page }) => {
    test.skip(!zhIndexUrl, 'CJDOC_HTML_FIXTURE_ZH is not configured');
    pageErrors.set(page, []);
    page.on('pageerror', error => pageErrors.get(page).push(String(error)));
    await page.goto(zhIndexUrl);
    await expectStable(page);
    await expect(page.locator('html')).toHaveAttribute('lang', 'zh-CN');
    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    const packageUrl = new URL(packageHref, zhIndexUrl).href;
    await gotoFile(page, packageUrl);
    const classHref = await referenceBoxClassHref(page);
    const classUrl = new URL(classHref, packageUrl).href;
    await gotoFile(page, classUrl);
    await expect(page.locator('[data-cjdoc-member-filter]')).toHaveAttribute('placeholder', '筛选成员');
    await expect(page.locator('[data-cjdoc-member-origin] option[value="declared"]')).toContainText('直接声明');
    const convert = page.locator('[data-cjdoc-member][data-member-name="convert"]').first();
    await expect(convert).toContainText('将整数转换为文本');
    await convert.locator('summary').click({position:{x:6,y:12}});
    await expect(convert.locator('.cj-member__body')).toContainText('返回值');
  });

  test('HTTP subpath preserves assets, contextual navigation, and member deep links', async ({ page }) => {
    pageErrors.set(page, []);
    page.on('pageerror', error => pageErrors.get(page).push(String(error)));
    await page.goto(httpBaseUrl + 'index.html');
    await expectStable(page);
    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    await page.goto(new URL(packageHref, page.url()).href);
    const classHref = await referenceBoxClassHref(page);
    await page.goto(new URL(classHref, page.url()).href);
    const normalize = page.locator('[data-cjdoc-member][data-member-name="normalize"]');
    const anchor = await normalize.getAttribute('id');
    await page.goto(page.url().split('#')[0] + '#' + anchor);
    await expect(normalize).toHaveAttribute('open', '');
    await expect(page.locator('.cj-tree__link[aria-current="page"]')).toContainText('ReferenceBox');
    const stylesheet = await page.locator('link[rel="stylesheet"]').getAttribute('href');
    expect(new URL(stylesheet, page.url()).href).toBe(httpBaseUrl + 'style.css');
    await expectStable(page);
  });

  test('reference routes remain usable around responsive breakpoints', async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    await openIndex(page);
    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    const packageUrl = new URL(packageHref, indexUrl).href;
    await gotoFile(page, packageUrl);
    const classHref = await referenceBoxClassHref(page);
    const classUrl = new URL(classHref, packageUrl).href;
    await gotoFile(page, classUrl);
    const memberHref = await memberActions(page.locator('[data-cjdoc-member][data-member-name="normalize"]')).locator('.cj-member-actions__item--standalone').getAttribute('href');
    const memberUrl = new URL(memberHref, classUrl).href;
    const urls = [
      packageUrl,
      classUrl,
      memberUrl,
      new URL('concepts/guides/getting-started.html', indexUrl).href,
      new URL('validation.html', indexUrl).href,
    ];
    for (const width of [390, 760, 761, 1180, 1181, 1440]) {
      await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
      for (const url of urls) {
        await gotoFile(page, url);
        expect(await page.evaluate(() => document.documentElement.scrollWidth))
          .toBeLessThanOrEqual(width + 1);
        const mainTop = await page.locator('.cj-main').evaluate(element => element.getBoundingClientRect().top);
        expect(mainTop).toBeLessThan(page.viewportSize().height);
      }
    }
  });

  test('member header actions work when collapsed and remain stable on hover and focus', async ({ page }) => {
    const classUrl = await openReferenceBox(page);
    const member = page.locator('details[data-cjdoc-member][data-member-name="label"]');
    const summary = member.locator('summary');
    const actions = memberActions(member);
    await expect(member).not.toHaveAttribute('open', '');
    await expect(actions).toHaveCount(1);
    await expect(actions.locator('.cj-member-actions__item')).toHaveCount(3);
    const before = await summary.boundingBox();
    await summary.hover();
    const after = await summary.boundingBox();
    expect(Math.abs(after.width - before.width)).toBeLessThan(1);
    expect(Math.abs(after.height - before.height)).toBeLessThan(1);
    await actions.locator('.cj-member-actions__item--copy').click();
    await expect(actions.locator('.cj-member-actions__item--copy'))
      .toHaveAttribute('data-cjdoc-copy-state', 'copied');
    await expect(member).not.toHaveAttribute('open', '');
    expect(page.url()).toBe(classUrl);

    await summary.focus();
    await page.keyboard.press('Tab');
    const signatureTypeLink = summary.getByRole('link', { name: 'String', exact: true });
    await expect(signatureTypeLink).toBeFocused();
    await page.keyboard.press('Tab');
    await expect(actions.locator('.cj-member-actions__item--standalone')).toBeFocused();
    await page.keyboard.press('Tab');
    await expect(actions.locator('.cj-member-actions__item--source')).toBeFocused();
    await page.keyboard.press('Tab');
    await expect(actions.locator('.cj-member-actions__item--copy')).toBeFocused();

    await summary.click({position:{x:6,y:12}});
    await expect(member).toHaveAttribute('open', '');
    await expect(member.locator('.cj-member__body')).toBeVisible();
    // The action menu is a sibling of the disclosure and never moves into it.
    await expect(member.locator('.cj-member-actions')).toHaveCount(0);
    await expect(actions).toHaveCount(1);
    await actions.locator('.cj-member-actions__item--copy').focus();
    await expect(member).toHaveAttribute('open', '');

    // Each overload must retain its own permanent and copy target.
    const ping = page.locator('details[data-cjdoc-member][data-member-name="ping"]');
    const first = memberActions(ping.nth(0));
    const second = memberActions(ping.nth(1));
    expect(await first.locator('.cj-member-actions__item--standalone').getAttribute('href'))
      .not.toBe(await second.locator('.cj-member-actions__item--standalone').getAttribute('href'));
    expect(await first.locator('.cj-member-actions__item--copy').getAttribute('data-cjdoc-copy-link'))
      .not.toBe(await second.locator('.cj-member-actions__item--copy').getAttribute('data-cjdoc-copy-link'));
    await expectStable(page);
  });

  test('touch can open a member without navigating away', async ({ browser }) => {
    const context = await browser.newContext({ viewport: { width: 390, height: 844 }, hasTouch: true });
    const page = await context.newPage();
    pageErrors.set(page, []);
    page.on('pageerror', error => pageErrors.get(page).push(String(error)));
    await page.goto(indexUrl);
    const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
    await page.goto(new URL(packageHref, indexUrl).href);
    const classHref = await referenceBoxClassHref(page);
    await page.goto(new URL(classHref, page.url()).href);
    const before = page.url();
    const detail = page.locator('[data-cjdoc-member][data-member-name="normalize"]');
    const actions = memberActions(detail);
    const toggle = actions.locator('[data-cjdoc-member-actions-toggle]');
    await expect(toggle).toBeVisible();
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await toggle.tap();
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await expect(actions.locator('.cj-member-actions__item--standalone')).toBeVisible();
    await expect(actions.locator('.cj-member-actions__item--source')).toBeVisible();
    await expect(actions.locator('.cj-member-actions__item--copy')).toBeVisible();
    await actions.locator('.cj-member-actions__item--copy').tap();
    await expect(detail).not.toHaveAttribute('open', '');
    await toggle.focus();
    await page.keyboard.press('Escape');
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await expect(toggle).toBeFocused();
    await toggle.tap();
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await page.touchscreen.tap(5, 830);
    await expect(toggle).toHaveAttribute('aria-expanded', 'false');
    await detail.locator('.cj-member__summary .cj-signature-inline').tap();
    await expect(detail).toHaveAttribute('open', '');
    expect(page.url()).toBe(before);
    const last = page.locator('details[data-cjdoc-member]').last();
    const lastActions = memberActions(last);
    await lastActions.locator('[data-cjdoc-member-actions-toggle]').tap();
    const lastMenu = lastActions.locator('.cj-member-actions__list');
    await expect(lastMenu).toBeVisible();
    const edges = await lastMenu.evaluate(node => ({
      menuBottom: node.getBoundingClientRect().bottom,
      columnBottom: node.closest('.cj-content').getBoundingClientRect().bottom,
    }));
    expect(edges.menuBottom).toBeLessThanOrEqual(edges.columnBottom + 1);
    await lastActions.locator('[data-cjdoc-member-actions-toggle]').tap();
    // At a 200% equivalent CSS viewport, the overlay must also remain inside
    // the clipped content column horizontally, not just vertically.
    await page.setViewportSize({ width: 195, height: 844 });
    await lastActions.locator('[data-cjdoc-member-actions-toggle]').tap();
    const narrow = await lastMenu.evaluate(node => {
      const popup = node.getBoundingClientRect();
      const column = node.closest('.cj-content').getBoundingClientRect();
      return {
        left: popup.left, right: popup.right, bottom: popup.bottom,
        columnLeft: column.left, columnRight: column.right, columnBottom: column.bottom,
      };
    });
    expect(narrow.left).toBeGreaterThanOrEqual(narrow.columnLeft - 1);
    expect(narrow.right).toBeLessThanOrEqual(narrow.columnRight + 1);
    expect(narrow.bottom).toBeLessThanOrEqual(narrow.columnBottom + 1);
    await lastActions.locator('[data-cjdoc-member-actions-toggle]').tap();
    await expectStable(page);
    await context.close();
  });

  test('touch keeps member navigation links usable without JavaScript', async ({ browser }) => {
    const context = await browser.newContext({
      viewport: { width: 390, height: 844 }, hasTouch: true, javaScriptEnabled: false,
    });
    try {
      const page = await context.newPage();
      await page.goto(indexUrl);
      const packageHref = await page.locator('ul.cj-package-index > li > a').first().getAttribute('href');
      await page.goto(new URL(packageHref, indexUrl).href);
      const classHref = await referenceBoxClassHref(page);
      await page.goto(new URL(classHref, page.url()).href);
      const member = page.locator('details[data-cjdoc-member][data-member-name="normalize"]');
      const actions = memberActions(member);
      await expect(member).not.toHaveAttribute('open', '');
      await expect(actions.locator('.cj-member-actions__toggle')).toBeHidden();
      await expect(actions.locator('.cj-member-actions__list')).toBeVisible();
      await expect(actions.locator('.cj-member-actions__item--standalone')).toBeVisible();
      await expect(actions.locator('.cj-member-actions__item--source')).toBeVisible();
      await expect(actions.locator('.cj-member-actions__list')).toHaveCSS('position', 'static');
      expect(await page.evaluate(() => document.documentElement.scrollWidth))
        .toBeLessThanOrEqual(391);
      const origin = page.url();
      const href = await actions.locator('.cj-member-actions__item--standalone').getAttribute('href');
      await actions.locator('.cj-member-actions__item--standalone').tap();
      await expect(page).toHaveURL(new URL(href, origin).href);
      await expect(page.locator('.cj-breadcrumbs')).toContainText('ReferenceBox');
    } finally {
      await context.close();
    }
  });

  test('version root and selector preserve explicit document identity', async ({ page }) => {
    test.skip(!versionIndexUrl, 'CJDOC_VERSION_FIXTURE is not configured');
    pageErrors.set(page, []);
    page.on('pageerror', error => pageErrors.get(page).push(String(error)));
    await page.goto(versionIndexUrl);
    await expectStable(page);
    await expect(page.locator('body')).toHaveAttribute('data-cjdoc-route', 'version-root');
    await expect(page.locator('h1')).toContainText('Choose a version');
    await expect(page.locator('.cj-version-card')).toHaveCount(2);
    const latestHref = await page.locator('.cj-version-card').filter({ hasText: '1.3.0' }).getAttribute('href');
    await gotoFile(page, new URL(latestHref, versionIndexUrl).href);
    await expect(page.locator('body')).toHaveAttribute('data-cjdoc-route', 'overview');
    await expect(page.locator('body')).toHaveAttribute('data-cjdoc-doc-version', '1.3.0');
    await expect(page.locator('.cj-header__actions .cj-header__version')).toContainText('1.3.0');
    await expect(page.locator('.cj-version-select [aria-current="page"]')).toContainText('1.3.0');
  });
});

for (const chinese of [false, true]) {
  test(`member section counts follow text, origin, reset and deep links (${chinese ? 'zh' : 'en'})`, async ({ page }) => {
    test.skip(chinese && !zhIndexUrl, 'CJDOC_HTML_FIXTURE_ZH is not configured');
    pageErrors.set(page, []);
    page.on('pageerror', error => pageErrors.get(page).push(String(error)));
    const rootUrl = chinese ? zhIndexUrl : indexUrl;
    await gotoFile(page, rootUrl);
    const packageUrl = new URL(await page.locator('ul.cj-package-index > li > a').first().getAttribute('href'), rootUrl).href;
    await gotoFile(page, packageUrl);
    const classUrl = new URL(await referenceBoxClassHref(page), packageUrl).href;
    await gotoFile(page, classUrl);
    await expectMemberSectionCounts(page, chinese);
    const filter = page.locator('[data-cjdoc-member-filter]');
    const origin = page.locator('[data-cjdoc-member-origin]');
    const ping = page.locator('[data-cjdoc-member][data-member-name="ping"]').first();
    const anchor = await ping.getAttribute('id');
    await filter.fill('ping Int64');
    const partial = await expectMemberSectionCounts(page, chinese);
    expect(partial.reduce((sum, group) => sum + group.matches, 0)).toBe(1);
    expect(partial.some(group => group.matches > 0 && group.matches < group.total)).toBe(true);
    await origin.selectOption('extension');
    const combined = await expectMemberSectionCounts(page, chinese);
    expect(combined.every(group => group.matches === 0)).toBe(true);
    await filter.fill('');
    const extension = await expectMemberSectionCounts(page, chinese);
    expect(extension.reduce((sum, group) => sum + group.matches, 0)).toBeGreaterThan(0);
    await origin.selectOption('');
    const reset = await expectMemberSectionCounts(page, chinese);
    expect(reset.every(group => group.matches === group.total)).toBe(true);
    await filter.fill('doesNotExist');
    const empty = await expectMemberSectionCounts(page, chinese);
    expect(empty.every(group => group.hidden)).toBe(true);
    await page.evaluate(id => { location.hash = id; }, anchor);
    await expect(filter).toHaveValue('');
    const cleared = await expectMemberSectionCounts(page, chinese);
    expect(cleared.every(group => group.matches === group.total)).toBe(true);
  });
}
test.describe('authored declaration groups', () => {
  for (const width of [1440, 390]) {
    test(`package outline disclosures and deep links at ${width}px`, async ({page}) => {
      await page.setViewportSize({width, height: 844});
      const mobile = width < 1180;
      const root = declarationIndexUrl('groups', 'zh-CN', 'subpath');
      await openDeclarationPage(page, root, 'subpath');
      const packageHref = new URL(
        await page.locator('ul.cj-package-index > li > a').first().getAttribute('href'), root).href;
      await openDeclarationPage(page, packageHref, 'subpath');
      const packageUrl = page.url();
      const toc = page.locator(mobile ? '[data-cjdoc-mobile-toc]' : '[data-cjdoc-toc]');
      const link = id => toc.locator(`[data-toc-target="${id}"]`);
      const toggle = id => link(id).locator('xpath=..').getByRole('button');
      const primary = 'api-group-10-application';
      const spi = 'api-group-20-generated-spi';
      const kind = 'api-kind-16-20-generated-spi-functions';
      const openMobile = async () => {
        if (mobile && await toc.getAttribute('open') === null) {
          await toc.locator(':scope > summary').press('Enter');
        }
      };
      await openMobile();
      await expect(toggle(primary)).toHaveAttribute('aria-expanded', 'true');
      await expect(toggle(spi)).toHaveAttribute('aria-expanded', 'false');
      await expect(link(kind)).toBeHidden();
      const controlled = await toggle(spi).getAttribute('aria-controls');
      expect(await link(kind).evaluate((node, id) => node.closest(`ol[id="${id}"]`) !== null, controlled))
        .toBe(true);

      await toggle(spi).press('Space');
      await expect(toggle(spi)).toHaveAttribute('aria-expanded', 'true');
      await expect(link(kind)).toBeVisible();
      expect((await link(kind).boundingBox()).x).toBeGreaterThan((await link(spi).boundingBox()).x);
      await expect(page).toHaveURL(packageUrl);
      await toggle(spi).press('Enter');
      await expect(link(kind)).toBeHidden();

      // Recreate the document to exercise initial fragment navigation as well as click/history.
      await page.goto(`${packageUrl}#${kind}`);
      await page.reload();
      await expect(link(kind)).toHaveAttribute('aria-current', 'location');
      const settleOutlineLayout = () => page.evaluate(
        () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      await openMobile();
      await expect(toggle(spi)).toHaveAttribute('aria-expanded', 'true');
      await settleOutlineLayout();
      await expect(link(kind)).toHaveAttribute('aria-current', 'location');
      await toggle(spi).press('Space');
      await settleOutlineLayout();
      await expect(link(spi)).toHaveAttribute('aria-current', 'location');
      await page.locator(`[id="${kind}"]`).scrollIntoViewIfNeeded();
      await expect(toggle(spi)).toHaveAttribute('aria-expanded', 'false');
      await expect(link(kind)).toBeHidden();
      await expect(page).toHaveURL(`${packageUrl}#${kind}`);

      // A body ID can coincide with the outline's usual control ID. It must
      // still be the sole owner of the old fragment after the tree is built.
      await page.route(packageUrl, async route => {
        const response = await route.fetch();
        const html = await response.text();
        await route.fulfill({status: response.status(), contentType: 'text/html',
          body: html.replace('</main>', `<span id="${controlled}">Existing anchor</span></main>`)});
      });
      await page.reload();
      await openMobile();
      await expect(page.locator(`[id="${controlled}"]`)).toHaveText('Existing anchor');
      await expect(toggle(spi)).not.toHaveAttribute('aria-controls', controlled);
      const reserved = await toggle(spi).getAttribute('aria-controls');
      await expect(toc.locator(`ol[id="${reserved}"] [data-toc-target="${kind}"]`)).toHaveCount(1);
    });
  }

  for (const locale of ['en', 'zh-CN']) {
    for (const transport of ['file', 'subpath']) {
      for (const [width, height] of [[1440, 900], [960, 900], [390, 844]]) {
        for (const theme of ['light', 'dark']) {
          test(`${locale} ${transport} ${width} ${theme}: real parents, anchors and filtering`,
            async ({page}, testInfo) => {
              await page.setViewportSize({width, height});
              const errors = [];
              page.on('pageerror', error => errors.push(String(error)));
              const root = declarationIndexUrl('groups', locale, transport);
              await openDeclarationPage(page, root, transport);
              await setTheme(page, theme);
              const packageUrl = new URL(
                await page.locator('ul.cj-package-index > li > a').first().getAttribute('href'), root).href;
              await openDeclarationPage(page, packageUrl, transport);
              await expect(page.locator('img[src="x"], [onerror]')).toHaveCount(0);
              const packageGroups = await page.locator('section.cj-api-group')
                .evaluateAll(nodes => nodes.map(node => ({
                  id: node.dataset.cjdocDeclarationGroup,
                  names: [...node.querySelectorAll('tr.cj-decl-table__row[data-cjdoc-member]')]
                    .map(row => row.dataset.memberName).sort(),
                  kindHeadings: [...node.querySelectorAll(
                    ':scope > .cj-decl-group > h3[data-cjdoc-toc-role="group"]')]
                    .map(heading => heading.id),
                  count: Number(node.querySelector('[data-cjdoc-group-count]')?.dataset.groupTotal),
                  groupHeading: node.querySelector(':scope > h2')?.id || null,
                })));
              expect(packageGroups.map(group => group.id))
                .toEqual(['10-application', '20-generated-spi', '30-first-party-internal',
                  '40-text', '']);
              expect(Object.fromEntries(packageGroups.map(group => [group.id, group.names])))
                .toEqual({
                  '10-application': ['Application', 'applicationFunction'],
                  '20-generated-spi': ['Generated', 'generatedFunction'],
                  '30-first-party-internal': ['InternalBridge'],
                  '40-text': ['escapedTitle'],
                  '': ['fenced', 'ungrouped'],
                });
              await expect(page.locator('tr.cj-decl-table__row[data-cjdoc-member]:visible')).toHaveCount(8);
              expect(packageGroups.map(group => group.kindHeadings.length))
                .toEqual([2, 2, 0, 0, 0]);
              expect(packageGroups.every(group => Boolean(group.groupHeading))).toBe(true);
              expect(packageGroups.map(group => group.count)).toEqual([2, 2, 1, 1, 2]);
              const packageIds = await page.locator('[id]').evaluateAll(nodes => nodes.map(node => node.id));
              expect(new Set(packageIds).size).toBe(packageIds.length);
              await expect(page.locator('[data-cjdoc-toc] [data-toc-target]')).not.toHaveCount(0);
              const packageTocTargets = await page.locator(
                '[data-cjdoc-toc] [data-toc-target]').evaluateAll(links =>
                links.map(link => link.dataset.tocTarget));
              for (const group of packageGroups) {
                expect(packageTocTargets).toContain(group.groupHeading);
                for (const kindHeading of group.kindHeadings) {
                  expect(packageTocTargets).toContain(kindHeading);
                }
              }
              for (const [groupId, kindId] of [
                ['10-application', 'classes'], ['10-application', 'functions'],
                ['20-generated-spi', 'classes'], ['20-generated-spi', 'functions'],
                ['30-first-party-internal', 'classes'], ['40-text', 'functions'],
                ['', 'functions'],
              ]) {
                const groupAnchor = groupId ? `api-group-${groupId}` : 'api-ungrouped';
                const kindAnchor = groupId
                  ? `api-kind-${groupId.length}-${groupId}-${kindId}`
                  : `api-kind-0--${kindId}`;
                await expect(page.locator(`[id="${groupAnchor}"]`)).toHaveCount(1);
                await expect(page.locator(`[id="${kindAnchor}"]`)).toHaveCount(1);
              }
              for (const group of packageGroups.filter(item => item.kindHeadings.length === 0)) {
                const groupId = group.id;
                const kindId = groupId === '30-first-party-internal' ? 'classes' : 'functions';
                const kindAnchor = groupId
                  ? `api-kind-${groupId.length}-${groupId}-${kindId}`
                  : `api-kind-0--${kindId}`;
                await expect(page.locator(`[id="${kindAnchor}"]`))
                  .toHaveClass(/cj-anchor-alias/);
                expect(packageTocTargets).not.toContain(kindAnchor);
              }
              expect(await page.evaluate(() => document.documentElement.scrollWidth))
                .toBeLessThanOrEqual(width + 1);
              if (width === 1440 && theme === 'light') {
                const packageGeometry = await page.evaluate(() => ({
                  viewport: {width: innerWidth, height: innerHeight},
                  documentWidth: document.documentElement.scrollWidth,
                  groups: [...document.querySelectorAll('section.cj-api-group')]
                    .map(group => ({
                      id: group.dataset.cjdocDeclarationGroup,
                      headings: [...group.querySelectorAll('h2, h3')]
                        .map(heading => heading.tagName),
                    })),
                }));
                expect(packageGeometry.documentWidth).toBeLessThanOrEqual(width + 1);
                await testInfo.attach('package-group-layout', {
                  body: JSON.stringify({locale, transport, theme, ...packageGeometry}),
                  contentType: 'application/json',
                });
                await testInfo.attach('package-group-layout-screen', {
                  body: await page.screenshot({fullPage: true}), contentType: 'image/png',
                });
              }
              const classLink = page.locator(
                '.cj-decl-table__row[data-member-name="Application"] .cj-decl-table__link');
              const classHref = new URL(await classLink.getAttribute('href'), packageUrl).href;
              await openDeclarationPage(page, classHref, transport);
              const classUrl = page.url();
              const single = page.locator('section[data-cjdoc-declaration-group="10-application"]');
              const mixed = page.locator('section[data-cjdoc-declaration-group="20-generated-spi"]');
              await expect(page.locator('[data-cjdoc-member]')).toHaveCount(6);
              await expect(single.locator('.cj-member-group__head')).toHaveCount(0);
              await expect(mixed.locator('.cj-member-group__head > h3')).toHaveCount(2);
              await expect(single.locator('h3[data-cjdoc-toc-role="overload"]')).toHaveCount(1);
              await expect(mixed.locator('h4[data-cjdoc-toc-role="overload"]')).toHaveCount(1);
              const support = mixed.locator('[data-cjdoc-overload-group]');
              await expect(support).toHaveCount(1);
              await expect(support.locator('h4[data-cjdoc-toc-role="overload"]')).toHaveText(/^support/);
              const signatures = support.locator('details[data-cjdoc-member][data-member-name="support"]');
              await expect(signatures).toHaveCount(2);
              const deprecatedSupport = signatures.filter({has: page.locator('summary').filter({hasText: /support\(\)/})});
              await expect(deprecatedSupport).toHaveCount(1);
              const migration = deprecatedSupport.locator('.cj-deprecation-note').filter({hasText: 'Migration'});
              await expect(migration.getByRole('heading', {
                level: 5, name: 'Migration', exact: true, includeHidden: true,
              })).toHaveCount(1);
              await expect(migration.getByRole('link', {name: 'Migration guide', includeHidden: true}))
                .toHaveAttribute('href', 'https://example.test/migration');
              await expect(migration).toContainText('Unsafe migration link');
              await expect(migration.getByRole('link', {
                name: 'Unsafe migration link', includeHidden: true,
              })).toHaveCount(0);
              const plain = page.locator('[data-cjdoc-member][data-member-name="zLast"]');
              const plainId = await plain.getAttribute('id');
              await expect(plain.locator('summary')).toHaveAttribute('data-cjdoc-toc-depth', '3');
              await expect(page.locator(`[data-cjdoc-toc] [data-toc-target="${plainId}"]`)
                .locator('xpath=..')).toHaveAttribute('data-depth', '3');
              const overloadId = await single.locator('[data-cjdoc-toc-role="overload"]').getAttribute('id');
              const overloadLink = page.locator(
                `[data-cjdoc-toc] [data-toc-target="${overloadId}"]`);
              await expect(overloadLink).toHaveText(/^\w+\s*[（(]2/);
              const levels = await single.evaluate(section => {
                const overloads = section.querySelector('[data-cjdoc-overload-group]');
                const ids = [overloads.querySelector('[data-cjdoc-toc-role="overload"]').id,
                  ...[...overloads.querySelectorAll('details[data-cjdoc-member]')].map(member => member.id),
                  section.querySelector('[data-member-name="zLast"]').id];
                const links = new Map([...document.querySelectorAll('[data-cjdoc-toc] [data-toc-target]')]
                  .map(link => [link.dataset.tocTarget, link.closest('li')]));
                return ids.map(id => {
                  const item = links.get(id);
                  const owner = item?.parentElement.closest('li');
                  return [owner?.querySelector(':scope > .cj-toc__row > a')?.dataset.tocTarget,
                    item?.dataset.depth];
                });
              });
              expect(levels.length).toBe(4);
              expect(levels[0]).toEqual(['api-group-10-application', '3']);
              expect(levels.slice(1, 3)).toEqual([[overloadId, '4'], [overloadId, '4']]);
              expect(levels[3]).toEqual(levels[0]);
              const overloadToggle = overloadLink.locator('xpath=..').getByRole('button', {includeHidden: true});
              await expect(overloadToggle).toHaveAttribute('aria-expanded', 'false');
              if (width === 1440 && theme === 'light') {
                const signature = single.locator('[data-cjdoc-overload-group] details').first();
                const signatureId = await signature.getAttribute('id');
                await page.goto(`${classUrl}#${signatureId}`);
                await expect(overloadToggle).toHaveAttribute('aria-expanded', 'true');
                await expect(page.locator(`[data-cjdoc-toc] [data-toc-target="${signatureId}"]`))
                  .toHaveAttribute('aria-current', 'location');
                await overloadToggle.press('Space');
                await expect(overloadLink).toHaveAttribute('aria-current', 'location');
                const sameLink = page.locator(`#cjdoc-sidebar a[href="#${signatureId}"]`);
                await sameLink.click();
                await expect(overloadToggle).toHaveAttribute('aria-expanded', 'true');
                await expect(page.locator(`[data-cjdoc-toc] [data-toc-target="${signatureId}"]`))
                  .toHaveAttribute('aria-current', 'location');
                await expect(page).toHaveURL(`${classUrl}#${signatureId}`);
                await openDeclarationPage(page, classUrl, transport);
                await page.goto(`${classUrl}#properties`);
                await expect(page.locator('[data-cjdoc-toc] [data-toc-target="api-kind-16-20-generated-spi-properties"]'))
                  .toHaveAttribute('aria-current', 'location');
                await expect(page.locator('[data-cjdoc-toc] [data-toc-target="api-kind-16-20-generated-spi-properties"]'))
                  .toBeVisible();
                await expect(page).toHaveURL(`${classUrl}#properties`);
                await openDeclarationPage(page, classUrl, transport);
              }
              for (const anchor of ['functions', 'properties',
                'api-kind-14-10-application-functions',
                'api-kind-16-20-generated-spi-functions']) {
                await expect(page.locator(`[id="${anchor}"]`)).toHaveCount(1);
              }
              await page.locator('[data-cjdoc-members-expand]').click();
              await expect(single.locator('.cj-member__body h4').first()).toBeVisible();
              const countedSupport = signatures.filter({has: page.locator('summary').filter({hasText: /support\(count:/})});
              await expect(countedSupport).toHaveCount(1);
              await expect(countedSupport.getByRole('heading', {
                level: 5, name: locale === 'en' ? 'Parameters' : '参数', exact: true,
              })).toBeVisible();
              const outline = await page.locator('[data-cjdoc-toc] [data-toc-target]')
                .evaluateAll(links => links.map(link => ({
                  target: link.dataset.tocTarget,
                  internal: !!document.getElementById(link.dataset.tocTarget)
                    ?.closest('.cj-member__body'),
                })));
              expect(outline.every(item => !item.internal)).toBe(true);
              const filter = page.locator('[data-cjdoc-member-filter]');
              if (!await filter.isVisible()) {
                await page.locator('[data-cjdoc-member-filter-toggle]').click();
              }
              await filter.fill('zLast');
              await expect(single).toBeVisible();
              await expect(mixed).toBeHidden();
              expect(numericCount(await single.locator('[data-cjdoc-group-count]').textContent()))
                .toEqual([1, 3]);
              const hiddenTargets = await mixed.locator(
                'h2, h3[data-cjdoc-toc-role="group"], [data-cjdoc-toc-role="overload"]')
                .evaluateAll(headings => headings.map(heading => heading.id));
              const expectFilteredOutline = async () => {
                const narrow = page.viewportSize().width <= 1180;
                const toc = page.locator(narrow
                  ? '[data-cjdoc-mobile-toc]' : '[data-cjdoc-toc]');
                if (narrow && await toc.getAttribute('open') === null) {
                  await toc.locator(':scope > summary').click();
                }
                await expect(toc.locator(`[data-toc-target="${plainId}"]`)).toBeVisible();
                for (const target of hiddenTargets) {
                  const link = toc.locator(`[data-toc-target="${target}"]`);
                  await expect(link).toHaveCount(1);
                  await expect(link).toBeHidden();
                }
              };
              await expectFilteredOutline();
              await page.setViewportSize({width: width > 1180 ? 960 : 1440, height});
              await expectFilteredOutline();
              await page.setViewportSize({width, height});
              await expectFilteredOutline();
              await filter.fill('');
              await page.locator('[data-cjdoc-members-collapse]').click();
              const geometry = await page.evaluate(() => {
                const rows = [...document.querySelectorAll('[data-cjdoc-member]')];
                const list = document.querySelector('.cj-members');
                const ids = [...document.querySelectorAll('[id]')].map(node => node.id);
                return {width: innerWidth, height: innerHeight, rows: rows.length,
                  firstY: rows[0].getBoundingClientRect().top,
                  listHeight: list.getBoundingClientRect().height,
                  overflow: document.documentElement.scrollWidth > innerWidth + 1,
                  uniqueAnchors: new Set(ids).size === ids.length};
              });
              expect(geometry.overflow).toBe(false);
              expect(geometry.uniqueAnchors).toBe(true);
              expect(errors).toEqual([]);
              await testInfo.attach('group-layout', {
                body: JSON.stringify({locale, transport, theme, ...geometry}),
                contentType: 'application/json',
              });
              await testInfo.attach('group-layout-screen', {
                body: await page.screenshot({fullPage: true}), contentType: 'image/png',
              });
              if (width === 1440 && theme === 'light') {
                const classHeader = page.locator('header.cj-page-header');
                const contracts = locale === 'en' ? 'Behavior' : '行为说明';
                const migration = locale === 'en' ? 'Application migration' : '应用迁移';
                await expect(classHeader.locator('.cj-contracts')
                  .getByRole('heading', {name: contracts, level: 2, exact: true})).toBeVisible();
                await expect(classHeader.locator('.cj-deprecation-note')
                  .getByRole('heading', {name: migration, level: 2, exact: true})).toBeVisible();
                const name = locale === 'en' ? 'Input units' : '输入单位';
                const inline = single.locator('details[data-cjdoc-member]').filter({
                  has: page.locator('.cj-params__description').getByRole('heading', {name, includeHidden: true}),
                });
                await expect(inline.locator('.cj-params__title')).toHaveJSProperty('tagName', 'H4');
                await expect(inline.getByRole('heading', {name, level: 5, includeHidden: true})).toHaveCount(1);
                const href = await memberActions(inline).locator('.cj-member-actions__item--standalone')
                  .getAttribute('href');
                await openDeclarationPage(page, new URL(href, classUrl).href, transport);
                await expect(page.locator('.cj-params__title')).toHaveJSProperty('tagName', 'H2');
                await expect(page.getByRole('heading', {name, level: 3, exact: true})).toHaveCount(1);
                expect(errors).toEqual([]);
              }
            });
        }
      }
    }
  }
});

test.describe('declaration tag navigation and filtering', () => {
  test('same-named modules expose distinct scopes for an identical facet', async ({page}) => {
    const fixture = process.env.CJDOC_FACET_SCOPES_FIXTURE;
    if (!fixture) throw new Error('CJDOC_FACET_SCOPES_FIXTURE is required');
    await openDeclarationPage(page, pathToFileURL(path.join(fixture, 'index.html')).href, 'file');
    await openSearchDialog(page);
    await page.locator('[data-cjdoc-search]').fill('Stream');
    const facets = page.locator('[data-cjdoc-search-facet][data-cjdoc-tag-id="stream"]');
    await expect(facets).toHaveCount(3);
    await expect(facets).toHaveText([
      'facet_demo · stream [tag:stream] (1)',
      'facet_demo · stream [tag:stream] · Option 2 (1)',
      'facet_demo · stream [tag:stream] · Option 3 (1)'
    ]);
    const ids = await facets.evaluateAll(nodes => nodes.map(node => node.dataset.cjdocFacetModuleId));
    expect(new Set(ids).size).toBe(3);
    await expect(page.locator('[data-cjdoc-search-facet][data-cjdoc-tag-id="reserved"]'))
      .toHaveText('facet_demo · stream [tag:stream] · Option 1 (1)');
    const variants = page.locator(
      '[data-cjdoc-search-facet]:is([data-cjdoc-tag-id="a"], [data-cjdoc-tag-id="b"], [data-cjdoc-tag-id="c"])');
    await expect(variants).toHaveCount(3);
    expect(new Set(await variants.allTextContents()).size).toBe(3);
    await expect(variants.filter({hasText: 'Stream [tag:a] · Option 1'})).toHaveCount(1);
    await expect(page.getByRole('button', {name: 'facet_demo · Read only [tag:compact] (1)', exact: true}))
      .toHaveCount(1);
    const spaced = page.getByRole('button', {name: 'facet_demo · Read only [tag:spaced] (1)', exact: true});
    await expect(spaced).toHaveCount(1);
    expect(await spaced.textContent()).toContain('Read  only');
    await facets.last().click();
    await expect(page).toHaveURL(url => url.searchParams.get('moduleId') === ids[2]);
    const results = await expectSearchRows(page, 1);
    expect(results[0].name).toBe('thirdStream');
  });

  for (const locale of declarationLocales) {
    for (const transport of ['file', 'subpath']) {
      test(`${locale} ${transport}: scoped tag links, facets and member actions`,
        async ({page, browser}, testInfo) => {
          // This scenario visits multiple generated pages and closes a separate touch context.
          testInfo.setTimeout(60_000);
          await page.setViewportSize({width: 1440, height: 900});
          const indexUrl = declarationIndexUrl('tags', locale, transport);
          await openDeclarationPage(page, indexUrl, transport);
          const packageUrl = new URL(
            await page.locator('ul.cj-package-index > li > a').first().getAttribute('href'), indexUrl).href;
          await openDeclarationPage(page, packageUrl, transport);

          const streamReader = page.locator(
            'tr.cj-decl-table__row[data-member-name="StreamReader"][data-member-kind="class"]');
          await expect(streamReader).toHaveCount(1);
          await expect(streamReader.locator('a a')).toHaveCount(0);
          const packageBadge = streamReader.locator(
            ':scope .cj-badges > a.cj-badge--tag[data-cjdoc-tag-link][data-cjdoc-tag-id="stream"]');
          await expect(packageBadge).toHaveCount(1);
          await expectBadgeOwnsHitPoint(page, packageBadge);
          await expect(packageBadge.locator('xpath=ancestor::a')).toHaveCount(0);
          const badgeUrl = new URL(await packageBadge.getAttribute('href'), packageUrl);
          const moduleId = badgeUrl.searchParams.get('moduleId');
          const snapshotId = badgeUrl.searchParams.get('snapshotId');
          expect(badgeUrl.pathname).toBe(new URL(indexUrl).pathname);
          expect(badgeUrl.searchParams.getAll('tag')).toEqual(['stream']);
          expect(moduleId).toBeTruthy();
          expect(snapshotId).toBeTruthy();

          // A real pointer activation restores the precise tag/module/snapshot
          // request on the locale's search index.
          await packageBadge.click();
          await expect(page).toHaveURL(badgeUrl.href);
          assertDeclarationPageRequests(page);
          // A tag URL seeds the search: the controller creates the palette and
          // opens it on load, so its results must already be complete.
          const resultRows = await expectSearchRows(page, 4);
          await expect(page.locator('[data-cjdoc-search-dialog]')).toBeVisible();
          expect(await page.evaluate(() => document.querySelectorAll('dialog').length)).toBe(1);
          // The palette is already open; activating its trigger again would hit
          // an inert button behind the modal, so only reuse is asserted.
          await openSearchDialog(page);
          await expectSearchRows(page, 4);
          await page.keyboard.press('Escape');
          await page.reload();
          await expect(page.locator('[data-cjdoc-search-dialog]')).toBeVisible();
          await expect(page).toHaveURL(badgeUrl.href);
          await expectSearchRows(page, 4);
          expect(await page.evaluate(() => document.querySelectorAll('dialog').length)).toBe(1);
          assertDeclarationPageRequests(page);
          expect(resultRows.some(row => row.name === 'StreamReader' &&
            /class\s+StreamReader/.test(row.signature))).toBe(true);
          const streamReaderReads = resultRows.filter(row =>
            row.name === 'read' && row.context.includes('StreamReader'));
          const otherReaderReads = resultRows.filter(row =>
            row.name === 'read' && row.context.includes('OtherReader'));
          expect(streamReaderReads).toHaveLength(2);
          expect(otherReaderReads).toHaveLength(1);
          expect(streamReaderReads.some(row => /count.*Int64/.test(row.signature))).toBe(true);
          expect(streamReaderReads.some(row => /text.*String/.test(row.signature))).toBe(true);
          expect(otherReaderReads[0].signature).toMatch(/count.*Int64/);
          expect(new Set(resultRows.map(row => row.href)).size).toBe(4);
          expect(resultRows.some(row => row.name === 'upperCaseOnly' || row.name === 'streamingOnly'))
            .toBe(false);

          const facets = page.locator('[data-cjdoc-search-facets]');
          await openSearchDialog(page);
          await expect(facets).toBeVisible();
          const streamFacet = facets.locator(
            'button[data-cjdoc-search-facet][data-cjdoc-tag-id="stream"]');
          const stableFacet = facets.locator(
            'button[data-cjdoc-search-facet][data-cjdoc-tag-id="stable"]');
          await expect(streamFacet).toHaveAttribute('aria-pressed', 'true');
          await expect(stableFacet).toHaveAttribute('aria-pressed', 'false');
          const caption = 'declaration_tags · Reader option <em>contract</em>';
          await expect(streamFacet).toHaveText(`${caption} [tag:stream] (4)`);
          await expect(stableFacet).toHaveText(`${caption} [tag:stable] (2)`);
          await expect(facets.locator('em')).toHaveCount(0);
          for (const facet of [streamFacet, stableFacet]) {
            await expect(facet).toHaveAttribute('data-cjdoc-facet-module-id', moduleId);
            await expect(facet).toHaveAttribute('data-cjdoc-facet-snapshot-id', snapshotId);
          }
          const facetCount = async facet => {
            const text = await facet.textContent();
            const match = text.match(/\((\d+)\)\s*$/);
            return match ? Number(match[1]) : NaN;
          };
          expect(await facetCount(streamFacet)).toBe(4);
          expect(await facetCount(stableFacet)).toBe(2);
          // Facet activation ANDs exact IDs; activating the selected link
          // removes only that ID, then reactivating restores the two-tag case.
          await stableFacet.click();
          await expect(page).toHaveURL(actual => {
            const current = new URL(actual);
            return current.pathname === new URL(indexUrl).pathname &&
              queryTags(current.href).slice().sort().join(',') === 'stable,stream' &&
              current.searchParams.get('moduleId') === moduleId &&
              current.searchParams.get('snapshotId') === snapshotId;
          });
          const bothRows = await expectSearchRows(page, 2);
          expect(bothRows.some(row => row.name === 'StreamReader' &&
            /class\s+StreamReader/.test(row.signature))).toBe(true);
          expect(bothRows.some(row => row.name === 'read' &&
            row.context.includes('StreamReader') && /count.*Int64/.test(row.signature))).toBe(true);
          expect(bothRows.some(row => row.context.includes('OtherReader'))).toBe(false);
          await expect(facets.locator(
            'button[data-cjdoc-search-facet][data-cjdoc-tag-id="stable"]'))
            .toHaveAttribute('aria-pressed', 'true');
          await facets.locator(
            'button[data-cjdoc-search-facet][data-cjdoc-tag-id="stable"]').click();
          await expect(page).toHaveURL(new RegExp('[?&]tag=stream(?:&|$)'));
          expect(queryTags(page.url())).toEqual(['stream']);
          await expectSearchRows(page, 4);
          await facets.locator(
            'button[data-cjdoc-search-facet][data-cjdoc-tag-id="stable"]').click();
          expect(queryTags(page.url())).toEqual(['stable', 'stream']);
          await expectSearchRows(page, 2);

          // Typed and URL-backed tags form one predicate set. A facet toggle
          // must update the visible input before another input event occurs.
          await openDeclarationPage(page, indexUrl, transport);
          await openSearchDialog(page);
          const searchInput = page.locator('[role="combobox"]');
          await searchInput.fill('kind:function name:read tag:stream TAG:stream');
          await expectSearchRows(page, 3);
          await streamFacet.click();
          await expect(searchInput).toHaveValue('kind:function name:read');
          expect(queryTags(page.url())).toEqual([]);
          const withoutTag = await expectSearchRows(page, 5);
          expect(withoutTag.some(row => /bytes.*Array/.test(row.signature))).toBe(true);
          await searchInput.fill('kind:function name:read ');
          await expectSearchRows(page, 5);
          await expect(streamFacet).toHaveAttribute('aria-pressed', 'false');
          await streamFacet.click();
          expect(queryTags(page.url())).toEqual(['stream']);
          await expectSearchRows(page, 3);
          await searchInput.fill('kind:function name:read  ');
          await expectSearchRows(page, 3);
          await openDeclarationPage(page, badgeUrl.href, transport);
          await openSearchDialog(page);
          await stableFacet.click();
          await expectSearchRows(page, 2);

          // Locale navigation retains every repeated tag and module identity,
          // but intentionally drops the source locale's snapshot binding.
          const otherLocale = locale === 'en' ? 'zh-CN' : 'en';
          await page.keyboard.press('Escape');
          const switcher = page.locator('.cj-lang-toggle');
          await switcher.locator('.cj-lang-toggle__summary').click();
          const languageLink = switcher.locator(`a[hreflang="${otherLocale}"]`);
          const languageUrl = new URL(await languageLink.getAttribute('href'), page.url());
          expect(queryTags(languageUrl.href)).toEqual(['stable', 'stream']);
          expect(languageUrl.searchParams.get('moduleId')).toBe(moduleId);
          expect(languageUrl.searchParams.has('snapshotId')).toBe(false);
          expect(languageUrl.pathname).toContain(`/${otherLocale}/`);
          await languageLink.click();
          await expect(page.locator('html')).toHaveAttribute('lang', otherLocale);
          await expect(page).toHaveURL(languageUrl.href);
          assertDeclarationPageRequests(page);
          await expectSearchRows(page, 2);
          const localizedFacet = page.locator(
            '[data-cjdoc-search-facets] [data-cjdoc-search-facet][data-cjdoc-tag-id="stream"]');
          await expect(localizedFacet).toHaveAttribute('aria-pressed', 'true');
          expect(await localizedFacet.getAttribute('data-cjdoc-facet-module-id')).toBe(moduleId);
          expect(await localizedFacet.getAttribute('data-cjdoc-facet-snapshot-id')).not.toBe(snapshotId);

          const invalidSnapshot = new URL(page.url());
          invalidSnapshot.searchParams.set('snapshotId', `${snapshotId}-invalid`);
          await openDeclarationPage(page, invalidSnapshot.href, transport);
          await expect(page.locator('[data-cjdoc-search-status]')).toContainText('snapshot_unavailable');
          await expect(page.locator('[data-cjdoc-results] [role="option"]')).toHaveCount(0);

          // Verify declaration-local AND filtering against the source fixture:
          // two of three read overloads have `stream`, only one also has
          // `stable`; uppercase `Stream` remains a distinct identity.
          const localizedIndexUrl = declarationIndexUrl('tags', otherLocale, transport);
          await openDeclarationPage(page, localizedIndexUrl, transport);
          const localizedPackageUrl = new URL(
            await page.locator('ul.cj-package-index > li > a').first().getAttribute('href'), localizedIndexUrl).href;
          await openDeclarationPage(page, localizedPackageUrl, transport);
          const readerHref = await page.locator(
            'tr.cj-decl-table__row[data-member-name="StreamReader"][data-member-kind="class"] .cj-decl-table__link')
            .getAttribute('href');
          const readerUrl = new URL(readerHref, localizedPackageUrl).href;
          await openDeclarationPage(page, readerUrl, transport);

          const readMembers = page.locator(
            'details[data-cjdoc-member][data-member-name="read"]');
          await expect(readMembers).toHaveCount(3);
          const originalIds = await page.locator('[id]').evaluateAll(nodes => nodes.map(node => node.id));
          expect(new Set(originalIds).size).toBe(originalIds.length);
          const originalReads = await readMembers.evaluateAll(nodes => nodes.map(node => {
            const signature = node.querySelector('.cj-signature-inline')?.textContent.trim() || '';
            const tags = [...node.parentElement.querySelectorAll(
              ':scope .cj-badges [data-cjdoc-tag-id]')]
              .map(tag => tag.getAttribute('data-cjdoc-tag-id')).sort();
            const overload = node.closest('[data-cjdoc-overload-group]');
            return { id: node.id, symbolId: node.dataset.memberSymbolId,
              signature, tags, overloadTotal: overload?.dataset.overloadTotal || null };
          }));
          expect(new Set(originalReads.map(row => row.signature)).size).toBe(3);
          const countReadIndex = originalReads.findIndex(row =>
            /count/.test(row.signature) && /Int64/.test(row.signature));
          const textReadIndex = originalReads.findIndex(row =>
            /text/.test(row.signature) && /String/.test(row.signature));
          const bytesReadIndex = originalReads.findIndex(row =>
            /bytes/.test(row.signature) && /Array/.test(row.signature));
          expect(countReadIndex).toBeGreaterThanOrEqual(0);
          expect(textReadIndex).toBeGreaterThanOrEqual(0);
          expect(bytesReadIndex).toBeGreaterThanOrEqual(0);
          expect(originalReads[countReadIndex].tags).toEqual(['stable', 'stream']);
          expect(originalReads[textReadIndex].tags).toEqual(['stream']);
          expect(originalReads[bytesReadIndex].tags).toEqual(['Stream']);
          expect(originalReads.every(row => row.overloadTotal === '3')).toBe(true);
          const untagged = page.locator('[data-cjdoc-member][data-member-name="untagged"]');
          await expect(untagged).toHaveCount(1);
          expect(await untagged.locator('xpath=..')
            .locator(':scope .cj-badges [data-cjdoc-tag-id]').count()).toBe(0);

          const queryGroup = page.locator(
            '[data-cjdoc-declaration-group="10-query"]');
          const stateGroup = page.locator(
            '[data-cjdoc-declaration-group="20-state"]');
          const ungroupedGroup = page.locator('[data-cjdoc-declaration-group=""]');
          await expect(ungroupedGroup).toHaveCount(1);
          await expect(queryGroup.locator('[data-cjdoc-group-count]'))
            .toHaveAttribute('data-group-total', '3');
          await expect(stateGroup.locator('[data-cjdoc-group-count]'))
            .toHaveAttribute('data-group-total', '1');
          const queryHeadingId = await queryGroup.locator(':scope > h2').getAttribute('id');
          const stateHeadingId = await stateGroup.locator(':scope > h2').getAttribute('id');
          const ungroupedHeadingId = await ungroupedGroup.locator(':scope > h2').getAttribute('id');
          const overload = page.locator('[data-cjdoc-overload-group]')
            .filter({has: readMembers.first()});
          await expect(overload).toHaveCount(1);
          await expect(overload).toHaveAttribute('data-overload-total', '3');
          const filter = page.locator('[data-cjdoc-member-filter]');
          if (!await filter.isVisible()) {
            await page.locator('[data-cjdoc-member-filter-toggle]').click();
          }
          await filter.fill('tag:stream');
          await expect(page.locator(
            'details[data-cjdoc-member][data-member-name="read"]:not([hidden])')).toHaveCount(2);
          expect(numericCount(await overload.locator('[data-cjdoc-overload-count]').textContent()))
            .toEqual([2, 3]);
          expect(numericCount(await queryGroup.locator('[data-cjdoc-group-count]').textContent()))
            .toEqual([2, 3]);
          await expect(stateGroup).toBeHidden();
          await expect(ungroupedGroup).toBeHidden();
          const readToc = await page.locator('[data-cjdoc-toc] [data-toc-target]')
            .evaluateAll(links => links.map(link => ({
              target: link.dataset.tocTarget,
              hidden: link.closest('li').hidden,
            })));
          expect(readToc.find(item => item.target === queryHeadingId)?.hidden).toBe(false);
          expect(readToc.find(item => item.target === stateHeadingId)?.hidden).toBe(true);
          expect(readToc.find(item => item.target === ungroupedHeadingId)?.hidden).toBe(true);
          for (const row of originalReads) {
            const item = readToc.find(link => link.target === row.id);
            expect(item).toBeTruthy();
            expect(item.hidden).toBe(!row.tags.includes('stream'));
          }
          await filter.fill('tag:stream tag:stable');
          await expect(page.locator(
            'details[data-cjdoc-member][data-member-name="read"]:not([hidden])')).toHaveCount(1);
          expect(numericCount(await overload.locator('[data-cjdoc-overload-count]').textContent()))
            .toEqual([1, 3]);
          expect(numericCount(await queryGroup.locator('[data-cjdoc-group-count]').textContent()))
            .toEqual([1, 3]);
          expect(await page.locator('[id]').evaluateAll(nodes => nodes.map(node => node.id)))
            .toEqual(originalIds);
          await filter.fill('');
          await expect(page.locator(
            'details[data-cjdoc-member][data-member-name="read"]:not([hidden])')).toHaveCount(3);
          await expect(overload).toHaveAttribute('data-overload-total', '3');
          expect(await page.locator('[id]').evaluateAll(nodes => nodes.map(node => node.id)))
            .toEqual(originalIds);

          // A separate tag link is not inside the interactive detail summary
          // or the overlaid actions block.
          const countMember = readMembers.nth(countReadIndex);
          const memberRow = countMember.locator('xpath=..');
          const memberBadge = memberRow.locator(
            ':scope .cj-badges > a.cj-badge--tag[data-cjdoc-tag-link][data-cjdoc-tag-id="stream"]');
          await expect(memberBadge).toHaveCount(1);
          await expect(memberBadge.locator('xpath=ancestor::details')).toHaveCount(0);
          await expectBadgeOwnsHitPoint(page, memberBadge);
          const memberStructure = await memberBadge.evaluate(element => ({
            row: element.closest('.cj-badges').parentElement.parentElement ===
              element.closest('.cj-member-row'),
            detailsSibling: Array.from(element.closest('.cj-member-row').children)
              .some(child => child.matches('details[data-cjdoc-member]')),
            actionsSibling: Array.from(element.closest('.cj-member-row').children)
              .some(child => child.matches('.cj-member-actions')),
          }));
          expect(memberStructure).toEqual({row: true, detailsSibling: true, actionsSibling: true});

          // Exercise the six requested viewport/theme combinations using the
          // real package-row badge and the real primary declaration link.
          for (const [width, height] of [[1440, 900], [960, 900], [390, 844]]) {
            for (const theme of ['light', 'dark']) {
              await page.setViewportSize({width, height});
              await openDeclarationPage(page, packageUrl, transport);
              await setTheme(page, theme);
              const row = page.locator(
                'tr.cj-decl-table__row[data-member-name="StreamReader"][data-member-kind="class"]');
              const badge = row.locator(
                ':scope .cj-badges > a.cj-badge--tag[data-cjdoc-tag-link][data-cjdoc-tag-id="stream"]');
              const bounds = await expectBadgeOwnsHitPoint(page, badge);
              const geometry = await page.evaluate(({width, height, bounds}) => ({
                viewport: {width, height},
                documentWidth: document.documentElement.scrollWidth,
                clientWidth: document.documentElement.clientWidth,
                badge: bounds,
              }), {width, height, bounds});
              expect(geometry.documentWidth).toBeLessThanOrEqual(width + 1);
              expect(geometry.badge.left).toBeGreaterThanOrEqual(0);
              expect(geometry.badge.right).toBeLessThanOrEqual(width + 1);
              await testInfo.attach(`tag-${transport}-${locale}-${width}-${theme}-geometry`, {
                body: JSON.stringify(geometry), contentType: 'application/json',
              });
              await testInfo.attach(`tag-${transport}-${locale}-${width}-${theme}-screen`, {
                body: await page.screenshot(), contentType: 'image/png',
              });
              const primaryLink = row.locator('.cj-decl-table__name > .cj-decl-table__link');
              await primaryLink.click();
              await expect(page.locator('body')).toHaveAttribute('data-cjdoc-route', 'api');
              await expect(page.locator('main h1')).toContainText('StreamReader');
              await openDeclarationPage(page, packageUrl, transport);
              await page.locator(
                'tr.cj-decl-table__row[data-member-name="StreamReader"] a.cj-badge--tag[data-cjdoc-tag-link][data-cjdoc-tag-id="stream"]')
                .click();
              const clickedUrl = new URL(page.url());
              expect(clickedUrl.pathname).toBe(new URL(indexUrl).pathname);
              expect(clickedUrl.searchParams.getAll('tag')).toEqual(['stream']);
              expect(clickedUrl.searchParams.get('moduleId')).toBe(moduleId);
              expect(clickedUrl.searchParams.get('snapshotId')).toBe(snapshotId);
              await expectSearchRows(page, 4);
              assertDeclarationPageRequests(page);
            }
          }

          // Keyboard activation remains a first-class badge hit area.
          await page.setViewportSize({width: 1440, height: 900});
          await openDeclarationPage(page, packageUrl, transport);
          const keyboardBadge = page.locator(
            'tr.cj-decl-table__row[data-member-name="StreamReader"] a.cj-badge--tag[data-cjdoc-tag-link][data-cjdoc-tag-id="stream"]');
          const keyboardTarget = new URL(await keyboardBadge.getAttribute('href'), packageUrl).href;
          await keyboardBadge.focus();
          await expect(keyboardBadge).toBeFocused();
          await page.keyboard.press('Enter');
          await expect(page).toHaveURL(keyboardTarget);
          await expectSearchRows(page, 4);
          assertDeclarationPageRequests(page);

          // Touch the tag independently, then prove the member disclosure and
          // its action controls still work as separate siblings.
          const touchContext = await browser.newContext({
            viewport: {width: 390, height: 844},
            isMobile: true,
            hasTouch: true,
            colorScheme: 'dark',
          });
          try {
            const touchPage = await touchContext.newPage();
            await openDeclarationPage(touchPage, readerUrl, transport);
            const touchReads = touchPage.locator(
              'details[data-cjdoc-member][data-member-name="read"]');
            const touchRead = touchReads.nth(countReadIndex);
            const touchRow = touchRead.locator('xpath=..');
            const touchBadge = touchRow.locator(
              ':scope .cj-badges > a.cj-badge--tag[data-cjdoc-tag-link][data-cjdoc-tag-id="stream"]');
            const touchTarget = new URL(await touchBadge.getAttribute('href'), readerUrl).href;
            await expectBadgeOwnsHitPoint(touchPage, touchBadge);
            await touchBadge.tap();
            await expect(touchPage).toHaveURL(touchTarget);
            expect(queryTags(touchPage.url())).toEqual(['stream']);
            await expectSearchRows(touchPage, 4);
            assertDeclarationPageRequests(touchPage);

            await openDeclarationPage(touchPage, readerUrl, transport);
            const actionMember = touchReads.nth(countReadIndex);
            const actionRow = actionMember.locator('xpath=..');
            const actions = memberActions(actionMember);
            await actionMember.locator('summary').tap({position: {x: 8, y: 12}});
            await expect(actionMember).toHaveAttribute('open', '');
            const actionToggle = actions.locator('[data-cjdoc-member-actions-toggle]');
            await actionToggle.tap();
            await expect(actionMember).toHaveAttribute('open', '');
            await expect(actions.locator('.cj-member-actions__list')).toBeVisible();
            const sourceLink = actions.locator('.cj-member-actions__item--source');
            await expect(sourceLink).toHaveCount(1);
            await expect(sourceLink).toBeVisible();
            await sourceLink.scrollIntoViewIfNeeded();
            const sourceHit = await sourceLink.evaluate(element => {
              const rect = element.getBoundingClientRect();
              const target = document.elementFromPoint(rect.left + rect.width / 2,
                rect.top + rect.height / 2);
              return {
                ownLink: Boolean(target && target.closest('.cj-member-actions__item--source') === element),
                inBadge: Boolean(target && target.closest('.cj-badge--tag[data-cjdoc-tag-link]')),
                inDetails: Boolean(element.closest('details')),
                inClassification: Boolean(element.closest('.cj-badges')),
              };
            });
            expect(sourceHit).toEqual({
              ownLink: true, inBadge: false, inDetails: false, inClassification: false,
            });
            const copy = actions.locator('.cj-member-actions__item--copy');
            await expect(copy).toBeVisible();
            const beforeCopyUrl = touchPage.url();
            await copy.tap();
            // The unified copy hook reports the transient outcome; a blocking
            // clipboard still leaves the button in one of the two states.
            await expect(copy).toHaveAttribute('data-cjdoc-copy-state', /^(copied|failed)$/);
            expect(touchPage.url()).toBe(beforeCopyUrl);
            await expect(actionMember).toHaveAttribute('open', '');
            expect(await actionRow.locator(':scope .cj-badges').count()).toBe(1);
            if (await actionToggle.getAttribute('aria-expanded') !== 'true') {
              await actionToggle.tap();
            }
            await expect(actions.locator('.cj-member-actions__list')).toBeVisible();
            const permalink = actions.locator('.cj-member-actions__item--standalone');
            const permalinkUrl = declarationUrl(await permalink.getAttribute('href'), readerUrl);
            await permalink.tap();
            await expect(touchPage).toHaveURL(permalinkUrl);
            await expect(touchPage.locator('body')).toHaveAttribute('data-cjdoc-route', 'api');
            assertDeclarationPageRequests(touchPage);
          } finally {
            await touchContext.close();
          }
        });
    }
  }
});

test.describe('project comment fields', () => {
  for (const locale of declarationLocales) {
    for (const transport of ['file', 'subpath']) {
      test(`${locale} ${transport}: browse, combine and restore field predicates`, async ({page}) => {
        const chinese = locale === 'zh-CN';
        const ownerTitle = chinese ? '负责人' : 'Owner';
        const tierTitle = '服务级别 <em>等级</em>';
        const indexUrl = declarationIndexUrl('tags', locale, transport);
        await page.setViewportSize({width: transport === 'file' ? 390 : 1400, height: 850});
        await openDeclarationPage(page, indexUrl, transport);
        await page.keyboard.press('Control+k');
        const dialog = page.getByRole('dialog');
        const keyword = dialog.getByRole('combobox', {name: chinese ? '搜索 API' : 'Search API'});
        const field = dialog.getByLabel(chinese ? '注释字段' : 'Comment field', {exact: true});
        const value = dialog.getByLabel(chinese ? '字段值' : 'Field value', {exact: true});
        const applied = dialog.getByRole('group', {
          name: chinese ? '已应用注释字段' : 'Applied comment fields',
        });
        const remove = (label) => applied.getByRole('button', {
          name: new RegExp((chinese ? '移除 ' : 'Remove ') + '.*' + label),
        });
        await expect(keyword).toBeFocused();
        await expect(value).toBeDisabled();
        await expect(dialog.getByRole('listbox').getByRole('option')).toHaveCount(0);
        await field.selectOption({label: `declaration_tags · ${ownerTitle}`});
        await expect(value.locator('option[value="platform"]')).toHaveText('platform (1)');
        await expect(value.locator('option[value="secret-maintainer"]')).toHaveCount(0);
        await value.selectOption('platform');
        await expect(dialog.getByRole('listbox').getByRole('option')).toHaveCount(1);
        await expect(remove('platform')).toBeVisible();
        await expect(dialog.getByRole('link', {name: /boundedBody/})).toBeVisible();
        await keyword.fill('platform');
        await expect(dialog.getByRole('listbox').getByRole('option')).toHaveCount(1);
        await field.selectOption({label: `declaration_tags · ${tierTitle}`});
        await value.selectOption('primary');
        await expect(remove('primary')).toBeVisible();
        await remove('platform').press('Enter');
        await expect(remove('platform')).toHaveCount(0);
        await expect(field).toBeFocused();
        await field.selectOption({label: `declaration_tags · ${ownerTitle}`});
        await value.selectOption('platform');
        await applied.getByRole('button', {
          name: chinese ? '清空注释字段' : 'Clear comment fields',
        }).click();
        await expect(dialog.getByRole('listbox').getByRole('option')).toHaveCount(2);
        await value.selectOption('platform');
        await dialog.getByRole('link', {name: /boundedBody/}).click();
        const details = page.locator('[data-cjdoc-doc-fields]');
        await expect(details.locator('[data-cjdoc-doc-field="owner"]')).toHaveText(ownerTitle);
        await expect(details.getByText('platform', {exact: true})).toHaveCount(2);
        await page.goBack();
        await openSearchDialog(page);
        await expect(remove('platform')).toBeVisible();
        await expect(dialog.getByRole('listbox').getByRole('option')).toHaveCount(1);
        await page.keyboard.press('Escape');
        assertDeclarationPageRequests(page);

        const packageUrl = new URL(
          await page.locator('ul.cj-package-index > li > a').first().getAttribute('href'), indexUrl);
        await openDeclarationPage(page, packageUrl.href, transport);
        const classLink = page.locator('tr[data-member-name="StreamReader"] .cj-decl-table__link');
        const classUrl = new URL(await classLink.getAttribute('href'), packageUrl);
        await openDeclarationPage(page, classUrl.href, transport);
        const member = page.locator('details[data-member-name="read"]').filter({hasText: 'count: Int64'});
        await member.locator('summary').click();
        const content = member.locator('[data-cjdoc-doc-fields]');
        await expect(content.locator('[data-cjdoc-doc-field="service-tier"]')).toHaveText(tierTitle);
        await expect(content.getByText('<em>tier & "quoted"</em>', {exact: true})).toBeVisible();
        await expect(content.locator('em')).toHaveCount(0);
        await expect(page.locator('details[data-member-name="read"]').filter({hasText: 'text: String'})
          .locator('[data-cjdoc-doc-fields]')).toHaveCount(0);
        expect(await page.evaluate(() => document.documentElement.scrollWidth))
          .toBeLessThanOrEqual(transport === 'file' ? 391 : 1401);
        assertDeclarationPageRequests(page);
      });
    }
  }
});
