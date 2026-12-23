// Dec 23 walkthrough QA: the shared time clock says Lunch when the break is a lunch, at 390x844.
// "Your lunch started", "Back to work · End my lunch", "Go home · End my lunch and clock out",
// "Your lunch ended". Every name and company here is made up (kiosk-redesign-fixtures.ts).
//
// Set TKQA_EVIDENCE=1 to write screenshots to docs/evidence/timekeeping-walkthrough-qa-20261223/.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { collectErrors, NOW, openKiosk, screenIs, settle, signIn, step, TZ, useKioskContext } from './kiosk-redesign-fixtures';

const EVIDENCE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/timekeeping-walkthrough-qa-20261223');

async function shot(page: Page, name: string): Promise<void> {
  if (process.env.TKQA_EVIDENCE !== '1') return;
  await page.screenshot({ path: path.join(EVIDENCE_DIR, `390-kiosk-${name}.png`) });
}

const shift = {
  id: '201', status: 'working', timezone: TZ, clocked_in_at: '2026-12-07T05:00:00+10:00', clocked_out_at: null,
  clock_in_work_date: '2026-12-07', clock_out_work_date: null, workweek_started_on: '2026-12-06', crosses_midnight: false,
  worked_seconds: null, open_check: { state: 'ok' },
};
const lunchOnly = { status: 'working', active_shift: shift, break_types: ['unpaid_meal'], meal_relief_question: false, allowed_work_categories: [] };

test.describe('Kiosk lunch wording at 390x844 @kiosk-phone', () => {
  useKioskContext({ width: 390, height: 844 });

  test('starting lunch says "Your lunch started"', async ({ page }) => {
    const errors = collectErrors(page);
    const state = await openKiosk(page);
    state.worker = lunchOnly;
    await signIn(page);
    await screenIs(page, 'worker');
    await step(page, '[data-kiosk-action="startMealBreak"]', 'success');
    await expect(page.getByRole('heading', { name: 'Your lunch started' })).toBeVisible();
    await settle(page);
    await shot(page, 'lunch-started');
    expect(errors).toEqual([]);
  });

  test('on lunch: Back to work and Go home say "End my lunch"; ending it says "Your lunch ended"', async ({ page }) => {
    const errors = collectErrors(page);
    const state = await openKiosk(page);
    const started = '2026-12-07T08:26:00+10:00';
    state.worker = { ...lunchOnly, status: 'on_break', active_break: { id: '88', break_type: 'unpaid_meal', started_at: started, open_check: { state: 'ok' } } };
    await page.route('**/api/v1/kiosk/breaks/end', async (route) => {
      const body = route.request().postDataJSON() as Record<string, unknown>;
      state.calls.push({ method: 'POST', path: '/breaks/end', body, attended: true });
      await route.fulfill({
        status: 200, contentType: 'application/json', body: JSON.stringify({
          action: 'break_end', action_key: body.action_key, saved: true, status: 'working', timezone: TZ, site: { id: '5', name: 'Kitchen Main' },
          break: {
            id: '88', break_type: 'unpaid_meal', break_type_label: 'Lunch', started_at: started, ended_at: NOW, duration_seconds: 2_040,
            paid: false, qualifying_unpaid_meal: true, meal_relief_source: 'company_policy',
          },
          shift,
        }),
      });
    });
    await signIn(page);
    await screenIs(page, 'worker');
    await expect(page.locator('[data-kiosk-action="endBreak"]')).toContainText('End my lunch');
    await expect(page.locator('[data-kiosk-action="endBreakOut"]')).toContainText('End my lunch and clock out');
    await expect(page.locator('main')).not.toContainText('End my break');
    await settle(page);
    await shot(page, 'on-lunch');
    await step(page, '[data-kiosk-action="endBreak"]', 'success');
    await expect(page.getByRole('heading', { name: 'Your lunch ended' })).toBeVisible();
    await settle(page);
    await shot(page, 'lunch-ended');
    expect(errors).toEqual([]);
  });
});
