import { expect, test, type Locator, type Page } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// On a phone no staff page or dialog may scroll sideways or run off the screen.
// The app shell clips sideways overflow (html, body, the shell and <main> use
// overflow-x: clip), so the document never reports it: these checks measure <main>
// and every visible box instead. Every API call is mocked.
//
// iOS Safari draws date inputs natively, wider than a phone column; WebKit emulation
// can't draw that control, so the iOS rule in src/ios-date-inputs.css is checked by its
// result on a real device. These checks catch every other overflow.

const VIEWPORTS = [{ width: 390, height: 844 }, { width: 320, height: 700 }];

/** Waits for web fonts and every finite animation (dialog open, toasts) to finish. */
async function settle(page: Page): Promise<void> {
  await page.evaluate(() => document.fonts.ready);
  await expect.poll(() => page.evaluate(() => document.getAnimations()
    .filter((animation) => animation.playState === 'running' && animation.effect?.getComputedTiming().endTime !== Infinity).length)).toBe(0);
}

/**
 * Nothing scrolls sideways or sits outside the screen: the document and <main> fit,
 * every visible box lies within the window (rows that scroll sideways on purpose may
 * hold wider content), and each open dialog, and every box inside it that scrolls,
 * fits. Lists what sticks out when it fails.
 */
async function expectNoSidewaysScroll(page: Page, where: string): Promise<void> {
  await settle(page);
  const problems = await page.evaluate(() => {
    const width = window.innerWidth;
    const describe = (el: Element): string => `${el.tagName.toLowerCase()}${el.id ? `#${el.id}` : ''} "${(el.textContent ?? '').trim().replace(/\s+/g, ' ').slice(0, 40)}"`;
    // Only rows built to scroll sideways may hold wider content: a [data-scroll-row], or a
    // wrapper that scrolls a table. (overflow-y: auto also computes overflow-x to auto, so
    // the computed value alone can't tell a sideways row from a box that scrolls down.)
    const sideways = (el: Element): boolean => el.hasAttribute('data-scroll-row')
      || (['auto', 'scroll'].includes(getComputedStyle(el).overflowX) && el.querySelector(':scope > table') !== null);
    const inSidewaysRow = (el: Element): boolean => {
      for (let parent = el.parentElement; parent; parent = parent.parentElement) if (sideways(parent)) return true;
      return false;
    };
    const visible = (el: Element): boolean => {
      const box = el.getBoundingClientRect();
      return box.width > 1 && box.height > 1 && getComputedStyle(el).visibility !== 'hidden' && !el.closest('[inert], [aria-hidden="true"]');
    };
    const problems: string[] = [];
    if (document.documentElement.scrollWidth > width) problems.push(`page is ${document.documentElement.scrollWidth}px wide in a ${width}px window`);
    const main = document.querySelector('main');
    if (main && main.scrollWidth > main.clientWidth) problems.push(`<main> holds ${main.scrollWidth}px of content in ${main.clientWidth}px`);

    // A box that scrolls up and down must not also hide content off to the side.
    for (const box of document.body.querySelectorAll<HTMLElement>('*')) {
      if (box.closest('[role="dialog"]') || sideways(box) || inSidewaysRow(box) || !visible(box)) continue;
      if (['auto', 'scroll'].includes(getComputedStyle(box).overflowY) && box.scrollWidth > box.clientWidth) {
        problems.push(`${describe(box)} scrolls down but holds ${box.scrollWidth}px of content in ${box.clientWidth}px`);
      }
    }

    const outside = [...document.body.querySelectorAll('*')]
      .filter((el) => visible(el) && !inSidewaysRow(el))
      .filter((el) => { const box = el.getBoundingClientRect(); return box.left < -0.5 || box.right > width + 0.5; });
    // Report the outermost box that sticks out, not each of its children.
    outside.filter((el) => !outside.some((other) => other !== el && other.contains(el)))
      .slice(0, 5)
      .forEach((el) => { const box = el.getBoundingClientRect(); problems.push(`${describe(el)} spans ${Math.round(box.left)}–${Math.round(box.right)}px of ${width}px`); });

    for (const dialog of document.querySelectorAll<HTMLElement>('[role="dialog"]')) {
      if (!visible(dialog)) continue;
      const name = dialog.getAttribute('aria-label') || document.getElementById(dialog.getAttribute('aria-labelledby') ?? '')?.textContent || 'dialog';
      const box = dialog.getBoundingClientRect();
      if (box.left < -0.5 || box.right > width + 0.5) problems.push(`dialog "${name}" spans ${Math.round(box.left)}–${Math.round(box.right)}px of ${width}px`);
      for (const scroller of [dialog, ...dialog.querySelectorAll<HTMLElement>('*')]) {
        if (scroller !== dialog && !['auto', 'scroll'].includes(getComputedStyle(scroller).overflowY)) continue;
        if (scroller.scrollWidth > scroller.clientWidth) {
          problems.push(`dialog "${name}": ${describe(scroller).split(' ')[0]} holds ${scroller.scrollWidth}px of content in ${scroller.clientWidth}px`);
        }
      }
    }
    return problems;
  });
  expect(problems, where).toEqual([]);
}

/** The day arrows and the date field are one row of equal-height controls that don't overlap and fit the screen. */
async function expectStepperRow(page: Page, width: number): Promise<void> {
  const boxes = await Promise.all(['Previous day', 'Next day'].map((name) => page.getByRole('button', { name }).boundingBox())
    .concat(page.getByLabel('Board date (Guam, ChST)').boundingBox()));
  const [before, after, input] = boxes.map((box) => box!);
  const where = `stepper at ${width}px`;
  for (const arrow of [before, after]) {
    expect(Math.abs(arrow.height - input.height), where).toBeLessThanOrEqual(0.5);
    expect(Math.abs(arrow.y - input.y), where).toBeLessThanOrEqual(0.5);
  }
  expect(before.x + before.width, where).toBeLessThan(input.x);
  expect(input.x + input.width, where).toBeLessThan(after.x);
  expect(input.width, where).toBeGreaterThanOrEqual(150);
  expect(after.x + after.width, where).toBeLessThanOrEqual(width - 16);
}

async function openDialog(page: Page, opener: Locator, name: string | RegExp): Promise<Locator> {
  await opener.click();
  const dialog = page.getByRole('dialog', { name });
  await expect(dialog).toBeVisible();
  return dialog;
}

for (const viewport of VIEWPORTS) {
  test.describe(`nothing scrolls sideways at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
      await mockPhoneLayoutApi(page);
    });

    test('Payroll, HR and time pages', async ({ page }) => {
      const pages: Array<[string, RegExp, string?]> = [
        ['/app', /^Client overview$/],
        ['/companies/1/employees', /^Employees$/, 'Alexandrina Featherstonehaugh-Montgomery'],
        ['/companies/1/employees/new', /Employee|Contractor/],
        ['/companies/1/employees/31/edit', /Demo Worker|Edit/],
        ['/companies/1/pay-runs', /^Pay periods$/],
        ['/companies/1/timekeeping-review', /^Review shifts$/, 'Ana Cruz'],
        ['/companies/1/timekeeping-workforce-exports', /^Hours exports$/, 'Ana Cruz'],
        ['/reports', /Reports/],
        ['/settings/users', /^Users & access$/],
        ['/app/notifications', /^Notifications$/],
      ];
      for (const [path, heading, row] of pages) {
        await page.goto(path);
        await expect(page.getByRole('heading', { level: 1, name: heading }).first(), path).toBeVisible();
        if (row) await expect(page.getByText(row).filter({ visible: true }).first(), `${path} rows`).toBeVisible();
        await expectNoSidewaysScroll(page, path);
      }
    });

    test('pay period status filters stay on one row and scroll sideways', async ({ page }) => {
      await page.goto('/companies/1/pay-runs');
      const row = page.getByRole('group', { name: 'Filter pay periods by status' });
      await expect(row).toBeVisible();
      const tops = await row.getByRole('button').evaluateAll((buttons) => buttons.map((button) => Math.round(button.getBoundingClientRect().top)));
      expect(new Set(tops).size, 'one row').toBe(1);
      expect(await row.evaluate((el) => el.scrollWidth > el.clientWidth), 'row scrolls').toBe(true);
      const last = row.getByRole('button').last();
      await last.focus();
      await expect(last).toBeInViewport();
      await expectNoSidewaysScroll(page, 'pay period status filters');
    });

    test('custom report dates', async ({ page }) => {
      await page.goto('/reports?report=tax-withholding-summary');
      await page.locator('#ts-period-mode').selectOption('custom');
      await expect(page.getByLabel('Tax summary start date')).toBeVisible();
      await expectNoSidewaysScroll(page, 'Tax summary custom dates');
    });

    test('pay period dialogs', async ({ page }) => {
      await page.goto('/companies/1/pay-runs');
      await expect(page.getByRole('heading', { level: 1, name: 'Pay periods' })).toBeVisible();
      const create = await openDialog(page, page.getByRole('button', { name: 'New Pay Period' }), 'New Pay Period');
      await expectNoSidewaysScroll(page, 'New Pay Period');
      await create.getByRole('button', { name: 'Cancel' }).click();
      await expect(create).toBeHidden();

      await openDialog(page, page.getByRole('button', { name: 'Edit', exact: true }).filter({ visible: true }).first(), /Edit Pay Period/i);
      await expectNoSidewaysScroll(page, 'Edit Pay Period');
    });

    test('inviting a user', async ({ page }) => {
      await page.goto('/settings/users');
      await page.getByRole('button', { name: 'Invite User' }).click();
      await expect(page.getByRole('button', { name: 'Send Invitation' })).toBeVisible();
      await expectNoSidewaysScroll(page, 'Invite User form');
    });

    test('a legacy tax year modal', async ({ page }) => {
      await page.goto('/settings/tax-config');
      await openDialog(page, page.getByRole('button', { name: 'Add tax year' }).first(), 'Create New Tax year');
      await expectNoSidewaysScroll(page, 'Create New Tax year');
    });

    test('the Tax Practice Daily board and its task dialogs', async ({ page }) => {
      await page.goto('/tax/daily-tasks?date=2026-12-09');
      await expect(page.getByText('Call back about the amended return').filter({ visible: true }).first()).toBeVisible();
      await expectNoSidewaysScroll(page, 'Daily board');

      await expectStepperRow(page, viewport.width);
      // Other common phone widths, where "Today" may share the row or wrap below it.
      if (viewport.width === 390) {
        for (const width of [360, 384, 393, 412]) {
          await page.setViewportSize({ width, height: viewport.height });
          await expectNoSidewaysScroll(page, `Daily board at ${width}px`);
          await expectStepperRow(page, width);
        }
        await page.setViewportSize(viewport);
      }

      const add = await openDialog(page, page.getByRole('button', { name: 'Add a task' }).first(), 'Add a task');
      await expectNoSidewaysScroll(page, 'Add a task');
      await add.getByRole('button', { name: 'Cancel' }).click();
      await expect(add).toBeHidden();

      const task = 'Collect signed engagement letter and W-2s for the household return before Friday';
      await openDialog(page, page.getByRole('button', { name: `Edit ${task}` }).filter({ visible: true }).first(), `Edit ${task}`);
      await expect(page.getByRole('dialog').getByLabel('Board date (Guam, ChST)')).toBeVisible();
      await expectNoSidewaysScroll(page, 'Edit task');
    });
  });
}
