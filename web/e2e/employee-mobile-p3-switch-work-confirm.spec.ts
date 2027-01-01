import nodePath from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test, type Page } from '@playwright/test';
import { context, employeeBaseUrl, json, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';

// Switch work on the employee phone clock: with one other job a tap asks "Switch to Front
// counter?" first; with more, the category picker stays. Every call is mocked with fictional data.
//
// Set P3R35_EVIDENCE=1 to write the screenshots to docs/evidence/p3-row35-switch-work-confirm/.
const EVIDENCE_DIR = nodePath.resolve(nodePath.dirname(fileURLToPath(import.meta.url)), '../../docs/evidence/p3-row35-switch-work-confirm');
const SIZES = [{ name: '390x844', width: 390, height: 844 }, { name: '1280x800', width: 1280, height: 800 }] as const;
const JOBS = [{ id: '201', name: 'Prep line', code: 'P' }, { id: '202', name: 'Front counter', code: 'F' }, { id: '203', name: 'Dish station', code: 'D' }];

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local employee dev server');
test.use({ baseURL: employeeBaseUrl, timezoneId: 'Pacific/Guam' });

async function shot(page: Page, size: string, name: string): Promise<void> {
  if (process.env.P3R35_EVIDENCE !== '1') return;
  await page.getByTestId('work-category-switch').evaluate((el) => el.scrollIntoView({ block: 'center' }));
  await page.screenshot({ path: nodePath.join(EVIDENCE_DIR, `phone-clock-${size}-${name}.png`) });
}

/** Clocked in on Prep line since 8:00 AM, at 3:42 PM Guam time. Returns the switches sent. */
async function openClock(page: Page, jobs: typeof JOBS): Promise<Record<string, unknown>[]> {
  const sent: Record<string, unknown>[] = [];
  let current = jobs[0];
  const entry = () => ({
    id: '9', sequence_number: 1, from_work_category_id: '201', from_work_category_name: 'Prep line', to_work_category_id: current.id,
    to_work_category_name: current.name, switched_at: '2026-12-10T15:42:00+10:00', capture_channel: 'phone', actor_name: null, reason: null,
  });
  const workCategory = () => ({
    current_work_category: { id: current.id, name: current.name }, switches: sent.length ? [entry()] : [], segments: [], by_category: [],
  });
  const shift = {
    id: '900', status: 'working', entry_source: 'phone', timezone: 'Pacific/Guam', workweek_started_on: '2026-12-06', crosses_midnight: false,
    clocked_in_at: '2026-12-10T08:00:00+10:00', clocked_out_at: null, clock_in_work_date: '2026-12-10', clock_out_work_date: null, worked_seconds: null,
    paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: null, punches: [], breaks: [], exceptions: [], recoveries: [],
  };
  await mockEmployeeApi(page, { context: { ...context, features: { ...context.features, phone_clock: true, clock_rules: true } } });
  await page.route('**/api/v1/employee/clock**', async (route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1\/employee/, '');
    if (path === '/clock') {
      return json(route, {
        status: 'working', can_clock: true, timezone: 'Pacific/Guam', server_now: '2026-12-10T15:42:00+10:00', local_date: '2026-12-10',
        active_shift: shift, recent_shifts: [shift], work_category: workCategory(),
        clock_rules: { early_clock_in_minutes: null, schedule_required: false }, hours_alerts: null,
        work_choices: {
          assignment_version: 3, allowed_work_categories: jobs,
          allowed_sites: [{ id: '101', name: 'Main Bakery', code: 'MB', timezone: 'Pacific/Guam', is_primary: true }],
        },
      });
    }
    if (path === '/clock/entry_changes') return json(route, { shifts: [], withdrawn_entries: [] });
    if (path === '/clock/category_switches') {
      const body = route.request().postDataJSON() as Record<string, unknown>;
      sent.push(body);
      current = jobs.find((job) => job.id === body.work_category_id)!;
      return json(route, { action: 'switch_work_category', switch: entry(), work_category: workCategory() }, 201);
    }
    return route.fulfill({ status: 404 });
  });
  await signIn(page);
  await page.goto(`/clock?${tenantQuery}`);
  return sent;
}

for (const size of SIZES) {
  test.describe(`Phone clock Switch work at ${size.name}`, () => {
    test.use({ viewport: { width: size.width, height: size.height } });

    test('one other job asks first: Cancel closes it, Switch saves', async ({ page }) => {
      const sent = await openClock(page, JOBS.slice(0, 2));
      const switcher = page.getByTestId('work-category-switch');
      const open = switcher.getByRole('button', { name: 'Switch to Front counter', exact: true });
      await expect(open).toBeEnabled();
      await expect(switcher.getByRole('combobox')).toHaveCount(0);
      await shot(page, size.name, '01-two-jobs-button');

      await open.click();
      await expect(switcher.getByRole('heading', { name: 'Switch to Front counter?' })).toBeFocused();
      await expect(switcher).toContainText(/Prep line ends at 3:4\d PM Guam time and Front counter starts now\./);
      for (const name of ['Switch', 'Cancel']) {
        const box = (await switcher.getByRole('button', { name, exact: true }).boundingBox())!;
        expect(box.height, `${name} height`).toBeGreaterThanOrEqual(44);
      }
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
      await shot(page, size.name, '02-two-jobs-confirm');

      await switcher.getByRole('button', { name: 'Cancel', exact: true }).click();
      await expect(open).toBeFocused();
      expect(sent).toEqual([]);

      await open.click();
      await switcher.getByRole('button', { name: 'Switch', exact: true }).click();
      await expect(switcher).toContainText('Switched to Front counter.');
      await expect(switcher.getByRole('button', { name: 'You can switch in a moment' })).toBeDisabled();
      expect(sent).toHaveLength(1);
      expect(sent[0]).toMatchObject({ work_category_id: '202' });
      await shot(page, size.name, '03-two-jobs-switched');
    });

    test('three jobs keep the picker', async ({ page }) => {
      const sent = await openClock(page, JOBS);
      const switcher = page.getByTestId('work-category-switch');
      const picker = switcher.getByRole('combobox', { name: 'Switch to work category' });
      await expect(picker.locator('option')).toHaveText(['Choose a category', 'Front counter', 'Dish station']);
      await expect(switcher.getByRole('button')).toHaveText(['Switch work']);
      await shot(page, size.name, '04-three-jobs-picker');
      await picker.selectOption('203');
      await switcher.getByRole('button', { name: 'Switch work' }).click();
      await expect(switcher).toContainText('Switched to Dish station.');
      expect(sent).toHaveLength(1);
    });
  });
}
