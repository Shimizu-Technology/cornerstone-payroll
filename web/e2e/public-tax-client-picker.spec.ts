import { expect, test, type Locator, type Page } from '@playwright/test';
import { INTAKE_ID, TaxPages } from './helpers/tax-pages-mock';

// Finding a client in every Tax form that asks for one: the names can always be
// reached, whole, without covering the box or what is wrong with it, and
// nothing else in the form moves. Every person here is made up.
// E2E_EVIDENCE_DIR saves pictures.

const LONG_LABEL = 'The client this is for, whose name, business or phone number you can type to find them, even when only part of it is known to you at the moment';

interface Form { title: string; path: string; label: string | RegExp; open?: (page: Page) => Promise<void>; refuse?: string; dialog?: boolean }
const FORMS: Form[] = [
  { title: 'several daily tasks', path: '/tax/daily-tasks', label: 'Client (optional)', open: async (page) => {
    await page.getByRole('button', { name: 'More', exact: true }).click();
    await page.getByRole('menuitem', { name: 'Add several' }).click();
  } },
  { title: 'one daily task', path: '/tax/daily-tasks', label: 'Client (optional)', open: (page) => page.getByRole('button', { name: 'Add a task' }).first().click() },
  { title: 'merge a submission', path: `/tax/intake/${INTAKE_ID}`, label: 'Client to merge into', refuse: 'Merge', open: (page) => page.getByRole('button', { name: 'Merge into a client' }).click() },
  { title: 'assign a checklist', path: '/tax/operations?view=assignments', label: 'Client', open: (page) => page.getByRole('button', { name: 'Assign a template' }).first().click() },
  { title: 'a transmittal', path: '/tax/transmittals', label: 'Client', refuse: 'Create draft', open: (page) => page.getByRole('button', { name: 'New transmittal' }).first().click() },
  { title: 'a letter', path: '/tax/letters?new=1', label: 'Client', refuse: 'Log the letter' },
  { title: 'a return', path: '/tax/returns?new=return', label: 'Client', refuse: 'Start the return', open: (page) => page.getByRole('radio', { name: 'A client we have' }).click() },
  { title: 'the daily board’s filter', path: '/tax/daily-tasks', label: 'Client', dialog: false, open: async (page) => {
    await page.getByRole('button', { name: /^More filters/ }).click();
  } },
];

const VIEWPORTS = [
  { name: 'phone', viewport: { width: 390, height: 844 }, mobile: true },
  // What is left of a phone's screen with its keyboard up.
  { name: 'phone with its keyboard up', viewport: { width: 390, height: 480 }, mobile: true },
  { name: 'laptop', viewport: { width: 1280, height: 800 }, mobile: false },
] as const;

const bounds = async (part: Locator) => {
  const box = await part.boundingBox();
  if (!box) throw new Error('It isn’t on the page');
  return { top: box.y, bottom: box.y + box.height };
};

/** Whether what somebody would press in the middle of it is really it, and not something lying over it. */
const canBePressed = (part: Locator) => part.evaluate((element) => {
  const box = element.getBoundingClientRect();
  return element.contains(document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2));
});

/** Escape puts the names away and leaves the form. With no names open it would close the form itself. */
async function putNamesAway(page: Page): Promise<void> {
  const names = page.getByRole('listbox', { name: 'Matching clients' });
  if (await names.isVisible()) await page.keyboard.press('Escape');
  await expect(names).toBeHidden();
}

/** Where every field and button of the form is. */
const places = (box: Locator) => box.evaluate((input) => Array.from(input.closest('[role="dialog"], main')!.querySelectorAll<HTMLElement>('input, select, textarea, button'))
  .filter((field) => field.offsetParent).map((field) => `${field.getAttribute('aria-label') ?? field.id ?? field.textContent}: ${Math.round(field.getBoundingClientRect().top)}`));

async function checkNames(page: Page, form: Form, height: number): Promise<void> {
  const area = form.dialog === false ? page.getByRole('main') : page.getByRole('dialog');
  const box = area.getByRole('combobox', { name: form.label });
  const list = page.getByRole('listbox', { name: 'Matching clients' });
  // The first press brings the box into view and lets the form settle; the second one is measured.
  await box.click();
  await expect(list).toBeVisible();
  await putNamesAway(page);
  let before = await places(box);
  await expect.poll(async () => { const now = await places(box); const still = now.join() === before.join(); before = now; return still; }).toBe(true);
  await box.click();
  await expect(list).toBeVisible();
  await expect(list.getByRole('option').first()).toBeVisible();
  expect(await places(box), 'nothing in the form moved').toEqual(before);

  const shown = await bounds(list.locator('xpath=../..'));
  expect(shown.top).toBeGreaterThanOrEqual(0);
  expect(shown.bottom).toBeLessThanOrEqual(height);
  const field = await bounds(box);
  expect(shown.top >= field.bottom || shown.bottom <= field.top, 'the names don’t cover the box').toBe(true);
  const error = await box.getAttribute('aria-describedby');
  if (error && await box.getAttribute('aria-invalid') === 'true') {
    const line = page.locator(`[id="${error}"]`);
    const wrong = await bounds(line);
    expect(shown.top >= wrong.bottom || shown.bottom <= wrong.top, 'the names don’t cover what is wrong').toBe(true);
    expect(await canBePressed(line)).toBe(true);
  }

  // The first two can be pressed without scrolling anything, and when there are more the list says so.
  const options = list.getByRole('option');
  for (const option of [options.nth(0), options.nth(1)]) expect(await canBePressed(option)).toBe(true);
  const cut = await list.evaluate((names) => names.parentElement!.scrollHeight - names.parentElement!.clientHeight > 1);
  await expect(page.getByText('More names below')).toHaveCount(cut ? 1 : 0);
  const last = options.last();
  await last.scrollIntoViewIfNeeded();
  expect(await canBePressed(last)).toBe(true);
  await expect(page.getByText('More names below')).toHaveCount(0);
}

for (const { name, viewport, mobile } of VIEWPORTS) {
  test.describe(`Finding a client, ${name}`, () => {
    test.use({ viewport, hasTouch: mobile, isMobile: mobile, reducedMotion: 'reduce' });

    for (const form of FORMS) {
      test(form.title, async ({ page }) => {
        await new TaxPages().open(page, form.path);
        await expect(page.getByRole('heading', { level: 1 })).toBeVisible();
        await form.open?.(page);
        const area = form.dialog === false ? page.getByRole('main') : page.getByRole('dialog');
        const box = area.getByRole('combobox', { name: form.label });
        await expect(box).toBeVisible();
        await checkNames(page, form, viewport.height);
        if (process.env.E2E_EVIDENCE_DIR && viewport.height !== 480) {
          await page.screenshot({ path: `${process.env.E2E_EVIDENCE_DIR}/after-${viewport.width}-find-client-${form.title.replace(/[^a-z]+/g, '-')}.png`, animations: 'disabled' });
        }

        if (form.refuse) {
          await putNamesAway(page);
          await area.getByRole('button', { name: form.refuse, exact: true }).click();
          await expect(box).toHaveAttribute('aria-invalid', 'true');
          await checkNames(page, form, viewport.height);
        }

        await putNamesAway(page);
        const id = await box.getAttribute('id');
        await page.locator(`label[for="${id}"]`).evaluate((label, text) => { label.textContent = text; label.parentElement!.scrollIntoView({ block: 'nearest' }); }, LONG_LABEL);
        await checkNames(page, { ...form, label: LONG_LABEL }, viewport.height);

        // And one is chosen with the keys alone.
        await box.or(area.getByRole('combobox', { name: LONG_LABEL })).first().press('ArrowDown');
        const chosen = await page.getByRole('option', { selected: true }).locator('span span').first().innerText();
        await page.keyboard.press('Enter');
        await expect(area.getByText(chosen, { exact: true }).first()).toBeVisible();
        await expect(area.getByRole('button', { name: 'Change', exact: true }).first()).toBeFocused();
      });
    }

    test('the names leave with the box when the page itself scrolls', async ({ page }) => {
      test.skip(viewport.height !== 480, 'Only this screen is short enough to scroll the page past the box');
      await new TaxPages().open(page, '/tax/daily-tasks');
      await FORMS.find((form) => form.dialog === false)!.open?.(page);
      const box = page.getByRole('main').getByRole('combobox', { name: 'Client' });
      await box.click();
      const names = page.getByRole('listbox', { name: 'Matching clients', includeHidden: true });
      await expect(names).toBeVisible();
      await page.evaluate(() => { document.body.style.paddingBottom = '2000px'; });
      await page.evaluate(() => window.scrollBy(0, 1500));
      expect((await bounds(box)).bottom).toBeLessThan(0);
      await expect(names).toBeHidden();
      await box.evaluate((input) => input.scrollIntoView({ block: 'center' }));
      await expect(names).toBeVisible();
    });

    test('the names stay with the box when its form scrolls, and leave when it is out of sight', async ({ page }) => {
      test.skip(viewport.height !== 480, 'Only this screen is short enough to scroll the form');
      await new TaxPages().open(page, '/tax/daily-tasks');
      await page.getByRole('button', { name: 'Add a task' }).first().click();
      const box = page.getByRole('dialog').getByRole('combobox', { name: 'Client (optional)' });
      await box.click();
      const names = page.getByRole('listbox', { name: 'Matching clients', includeHidden: true });
      await expect(names).toBeVisible();
      const picker = box.locator('xpath=ancestor::*[@aria-owns][1]');
      const scroller = box.locator('xpath=ancestor::*[contains(@class, "overflow-y-auto")][1]');
      const room = await scroller.evaluate((part) => part.scrollHeight - part.clientHeight);
      expect(room).toBeGreaterThan(100);
      const seen = new Set<boolean>();
      for (const to of [0, room / 2, room]) {
        await scroller.evaluate((part, top) => { part.scrollTop = top; }, to);
        const [form, part] = [await bounds(scroller), await bounds(picker)];
        const inSight = part.bottom > form.top && part.top < form.bottom;
        seen.add(inSight);
        await expect(names).toBeVisible({ visible: inSight });
        if (!inSight) continue;
        await expect.poll(async () => {
          const list = await bounds(names.locator('xpath=../..'));
          return Math.min(Math.abs(list.top - part.bottom), Math.abs(part.top - list.bottom));
        }).toBeLessThan(6);
      }
      expect([...seen].sort()).toEqual([false, true]);
    });
  });
}
