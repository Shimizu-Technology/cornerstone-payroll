// W-B2 breaks on the shared time clock, at 390x844, 1024x768, 1180x820 and 1280x720: one Lunch
// button by default (the after-lunch question is off), a company's own break types in a paged
// picker, Undo after a lunch ended within two minutes, and after an unpaid lunch the optional
// "Worked during lunch?" report. Every step checks no sideways scroll and 44 px or larger controls.
//
// Set WB2_EVIDENCE=1 to write the screenshots to docs/evidence/wb2-break-lunch-phone-kiosk-ui/.
// Every name and company here is made up (kiosk-redesign-fixtures.ts).
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { collectErrors, NOW, openKiosk, screenIs, settle, signIn, step, TZ, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/wb2-break-lunch-phone-kiosk-ui');
const SIZES = [
  { name: '390x844', width: 390, height: 844, tag: '@kiosk-phone' },
  { name: '1024x768', width: 1024, height: 768, tag: '@kiosk-tablet' },
  { name: '1180x820', width: 1180, height: 820, tag: '@kiosk-tablet @kiosk-ipad' },
  { name: '1280x720', width: 1280, height: 720, tag: '@kiosk-tablet' },
] as const;

async function checkLayout(page: Page): Promise<void> {
  const report = await page.evaluate(() => {
    const doc = document.documentElement;
    const main = document.querySelector('main[data-kiosk-screen]') as HTMLElement | null;
    const small = [...document.querySelectorAll<HTMLElement>('main button')]
      .filter((el) => el.getAttribute('aria-hidden') !== 'true' && el.offsetParent !== null)
      .map((el) => ({ label: (el.textContent ?? '').trim().slice(0, 40), ...el.getBoundingClientRect().toJSON() }))
      .filter((r) => r.height < 44 || r.width < 44)
      .map((r) => `${r.label} ${Math.round(r.width)}x${Math.round(r.height)}`);
    return { overflow: doc.scrollWidth - doc.clientWidth, mainOverflow: main ? main.scrollWidth - main.clientWidth : 0, small };
  });
  expect(report.overflow, 'page scrolls sideways').toBe(0);
  expect(report.mainOverflow, 'screen scrolls sideways').toBeLessThanOrEqual(0);
  expect(report.small, 'controls under 44 px').toEqual([]);
}

async function shot(page: Page, size: string, name: string, { wait = true } = {}): Promise<void> {
  if (wait) await settle(page);
  await checkLayout(page);
  if (process.env.WB2_EVIDENCE !== '1') return;
  await page.screenshot({ path: path.join(EVIDENCE_DIR, `kiosk-${size}-${name}.png`) });
}

const shift = {
  id: '201', status: 'working', timezone: TZ, clocked_in_at: '2026-12-07T05:00:00+10:00', clocked_out_at: null,
  clock_in_work_date: '2026-12-07', clock_out_work_date: null, workweek_started_on: '2026-12-06', crosses_midnight: false,
  worked_seconds: null, open_check: { state: 'ok' },
};
const lunchOnly = { status: 'working', active_shift: shift, break_types: ['unpaid_meal'], meal_relief_question: false, allowed_work_categories: [] };
const option = (id: string, name: string, kind: string, minutes: number) => ({
  id, company_break_type_id: id, built_in_key: null, name, kind, paid: kind !== 'unpaid_meal',
  expected_minutes: kind === 'unpaid_meal' ? null : minutes,
});

/** Answers the lunch's end as the server would: its length and whether it ended up paid. */
async function endLunchWith(page: Page, state: Awaited<ReturnType<typeof openKiosk>>, lunch: { started: string; seconds: number; paid: boolean }): Promise<void> {
  await page.route('**/api/v1/kiosk/breaks/end', async (route) => {
    const body = route.request().postDataJSON() as Record<string, unknown>;
    state.calls.push({ method: 'POST', path: '/breaks/end', body, attended: true });
    await route.fulfill({
      status: 200, contentType: 'application/json', body: JSON.stringify({
        action: 'break_end', action_key: body.action_key, saved: true, status: 'working', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
        break: {
          id: '88', break_type: 'unpaid_meal', break_type_label: 'Lunch', started_at: lunch.started, ended_at: NOW, duration_seconds: lunch.seconds,
          paid: lunch.paid, qualifying_unpaid_meal: !lunch.paid, meal_relief_source: 'company_policy',
        },
        shift,
      }),
    });
  });
}

for (const size of SIZES) {
  test.describe(`W-B2 kiosk breaks at ${size.name} ${size.tag}`, () => {
    useKioskContext(size);

    test('one Lunch button starts lunch straight away', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page);
      state.worker = lunchOnly;
      await signIn(page);
      await screenIs(page, 'worker');
      const lunch = page.locator('[data-kiosk-action="startMealBreak"]');
      await expect(lunch).toContainText('Lunch');
      await expect(lunch).toContainText('Unpaid');
      await expect(lunch).not.toContainText('min');
      await expect(page.locator('[data-kiosk-break-option]')).toHaveCount(1);
      await shot(page, size.name, '01-default-lunch');
      await step(page, '[data-kiosk-action="startMealBreak"]', 'success');
      const start = state.calls.find((call) => call.path === '/breaks/start');
      expect(start?.body).toMatchObject({ break_type: 'unpaid_meal' });
      await expect(page.locator('main')).toContainText("Lunch · unpaid. Sign in again when you're back.");
      await shot(page, size.name, '02-lunch-started');
      expect(errors).toEqual([]);
    });

    test('a company with many break types gets a paged picker', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page);
      state.worker = {
        ...lunchOnly,
        break_types: ['paid_rest', 'unpaid_meal'],
        break_options: [
          option('7', 'Coffee break', 'paid_rest', 10), option('8', 'Lunch', 'unpaid_meal', 30), option('9', 'Prayer break', 'paid_rest', 15),
          option('10', 'Rest stop', 'paid_rest', 5), option('11', 'Stretch break', 'paid_rest', 5), option('12', 'Smoke break', 'paid_rest', 10),
        ],
      };
      await signIn(page);
      await screenIs(page, 'worker');
      await expect(page.locator('[data-kiosk-action="startBreak"]')).toContainText('Take a break');
      await step(page, '[data-kiosk-action="startBreak"]', 'breakType');
      await expect(page.locator('[data-kiosk-break-pager]')).toBeVisible();
      await shot(page, size.name, '03-break-picker');
      await step(page, '[data-kiosk-answer="type-9"]', 'success');
      const start = state.calls.find((call) => call.path === '/breaks/start');
      expect(start?.body).toMatchObject({ break_type: 'paid_rest', company_break_type_id: '9' });
      expect(errors).toEqual([]);
    });

    test('a lunch ended within two minutes: Undo puts the worker back on lunch', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page);
      const started = '2026-12-07T08:59:10+10:00';
      state.worker = { ...lunchOnly, status: 'on_break', active_break: { id: '88', break_type: 'unpaid_meal', started_at: started, open_check: { state: 'ok' } } };
      // Under 30 minutes a lunch counts as paid, so no worked-lunch report is offered.
      await endLunchWith(page, state, { started, seconds: 50, paid: true });
      await signIn(page);
      await screenIs(page, 'worker');
      await step(page, '[data-kiosk-action="endBreak"]', 'success');
      await expect(page.locator('[data-kiosk-undo-hint="short-lunch"]')).toContainText('Tap Undo to stay on lunch');
      await expect(page.locator('[data-kiosk-action="workedLunch"]')).toHaveCount(0);
      await shot(page, size.name, '04-short-lunch-undo', { wait: false });
      expect(errors).toEqual([]);
    });

    test('after an unpaid lunch: the optional worked-during-lunch report, which then hides Undo', async ({ page }) => {
      const errors = collectErrors(page);
      const state = await openKiosk(page);
      const started = '2026-12-07T08:26:00+10:00';
      state.worker = { ...lunchOnly, status: 'on_break', active_break: { id: '88', break_type: 'unpaid_meal', started_at: started, open_check: { state: 'ok' } } };
      await endLunchWith(page, state, { started, seconds: 2_047, paid: false });
      await page.route('**/api/v1/kiosk/breaks/worked_lunch_reports', async (route) => {
        const body = route.request().postDataJSON() as Record<string, unknown>;
        state.calls.push({ method: 'POST', path: '/breaks/worked_lunch_reports', body, attended: true });
        await route.fulfill({
          status: 201, contentType: 'application/json',
          body: JSON.stringify({ lunch_report: { id: '3', shift_id: '201', break_id: '88', recorded_at: NOW, capture_channel: 'kiosk', status: 'waiting_for_manager' } }),
        });
      });
      await signIn(page);
      await screenIs(page, 'worker');
      await step(page, '[data-kiosk-action="endBreak"]', 'success');
      const end = state.calls.find((call) => call.path === '/breaks/end');
      expect(end?.body).not.toHaveProperty('fully_relieved');
      await expect(page.locator('[data-kiosk-action="workedLunch"]')).toBeVisible();
      await shot(page, size.name, '05-after-lunch-report', { wait: false });
      await page.locator('[data-kiosk-action="workedLunch"]').click();
      await expect(page.locator('[data-kiosk-worked-lunch="sent"]')).toBeVisible();
      await expect(page.getByRole('button', { name: 'Undo' })).toHaveCount(0);
      expect(state.calls.find((call) => call.path === '/breaks/worked_lunch_reports')?.body).toMatchObject({ break_id: '88' });
      await shot(page, size.name, '06-lunch-report-sent', { wait: false });
      expect(errors).toEqual([]);
    });
  });
}
