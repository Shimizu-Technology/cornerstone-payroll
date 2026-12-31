import { mkdirSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import type { WhosWorkingBoardData, WhosWorkingShiftRow } from '../src/services/timekeeping-today';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// p2.49: a firm owner or admin in no review group sees who's clocked in, view
// only, and is told how approving hours works. Other staff in no group get a
// calm sentence saying who can add them. Every API call is mocked with made-up
// "Employee 01"-style workers.
//
// CAPTURE_EVIDENCE=1 writes screenshots to evidence/view-only-access/.
// CAPTURE_PREFIX=before- runs against main's screens, with main's answers, and
// only takes the pictures.
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/view-only-access';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const NO_GROUP = { error: 'You are not assigned to any timekeeping review group for this company.', code: 'reviewer_scope_required' };
const OWNER_SAYS = "You can see who's working. To approve hours, you need to be added as a reviewer.";
const OTHERS_SAY = "To see who's working and approve hours here, ask a firm owner or admin to add you as a reviewer.";

const worker = (id: number, over: Partial<WhosWorkingShiftRow> = {}): WhosWorkingShiftRow => ({
  employee_id: id, full_name: `Employee 0${id}`, shift_id: `50${id}`, status: 'working', clocked_in_at: '2026-12-17T08:00:00+10:00',
  elapsed_seconds: 7200, work_category_name: 'Line cook', view_only: true, ...over,
});

const board = (wholeTeam: boolean): WhosWorkingBoardData => ({
  company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-17T10:00:00+10:00', work_date: '2026-12-17', review_groups_assigned: false,
  ...(after ? { whole_team: wholeTeam } : {}),
  working: wholeTeam && after ? [
    worker(1), worker(2, { work_category_name: 'Front of house' }),
    worker(3, { status: 'on_break' }),
  ] : [],
  scheduled_not_clocked_in: [],
  summary: { total_clocked_in: wholeTeam && after ? 3 : 0, working_count: wholeTeam && after ? 2 : 0, on_break_count: wholeTeam && after ? 1 : 0,
    stale_count: 0, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
});

async function mockStaff(page: Page, role: 'org_admin' | 'accountant'): Promise<string[]> {
  const owner = role === 'org_admin';
  const writes: string[] = [];
  page.on('request', (request) => { if (request.method() !== 'GET' && /timekeeping/.test(request.url())) writes.push(request.url()); });
  const json = (body: unknown, status = 200) => ({ status, contentType: 'application/json', body: JSON.stringify(body) });
  await mockPhoneLayoutApi(page);
  await page.route('**/api/v1/auth/me', (route) => route.fulfill(json({
    user: {
      id: 3, email: 'staff@example.test', name: owner ? 'Demo Owner' : 'Demo Accountant', role, organization_id: 1, organization_name: 'Example Firm',
      company_id: 1, company_name: 'Demo Bakery Co', home_company_id: 1, assigned_company_ids: [1],
      capabilities: ['payroll_operations', 'manage_client_configuration', ...(owner ? ['manage_organization', 'manage_client_administration'] : [])],
    },
    roles: { staff: true, client: false, employee_links_count: 0 }, entitlements: { organization_modules: [] },
  })));
  // What the server gives each role for this client; the reviewers page needs the last one.
  await page.route('**/api/v1/companies', (route) => route.fulfill(json({
    companies: [{ id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 3, total_employees: 3, payroll_environment: 'live',
      client_capabilities: ['manage_client_configuration', ...(owner ? ['manage_client_administration'] : [])] }],
    current_company_id: 1, can_switch_company: false, can_manage_clients: true,
  })));
  await page.route('**/api/v1/admin/timekeeping_assignments', (route) => route.fulfill(json({
    company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0, can_manage_reviewers: true,
    sites: [], review_groups: [], work_categories: [], schedules: [], workers: [],
  })));
  await page.route('**/api/v1/admin/timekeeping_today', (route) => route.fulfill(json({
    company_id: 1, scope: 'staff', timezone: 'Pacific/Guam', as_of: '2026-12-17T10:00:00+10:00', work_date: '2026-12-17', review_groups_assigned: false,
    attention_count: 0, attention_items: [], categories: [], whos_working: board(owner),
  })));
  await page.route('**/api/v1/admin/timekeeping_today/whos_working', (route) => route.fulfill(json(board(owner))));
  await page.route('**/api/v1/admin/timekeeping_team/whos_working', (route) => route.fulfill(owner && after ? json(board(true)) : json(NO_GROUP, 403)));
  await page.route('**/api/v1/admin/timekeeping_team/activity**', (route) => route.fulfill(json(NO_GROUP, 403)));
  return writes;
}

async function shot(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  await page.waitForTimeout(400);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png` });
}

const fits = (page: Page) => page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth);
const TIME_BUTTONS = /clock .*out|clock .*in|break|lunch|switch|record|approve|export/i;

for (const viewport of VIEWPORTS) {
  test.describe(`Who's working without a review group at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('a firm owner sees everyone who is in, view only, and where reviewers are added', async ({ page }) => {
      const writes = await mockStaff(page, 'org_admin');
      await page.goto('/companies/1/timekeeping-today');
      await expect(page.getByTestId('whos-working-board')).toBeVisible();
      if (after) {
        await expect(page.getByText(OWNER_SAYS)).toBeVisible();
        for (const name of ['Employee 01', 'Employee 02', 'Employee 03']) await expect(page.getByTestId('whos-working-board').getByText(name)).toBeVisible();
        await expect(page.locator('main').getByRole('button', { name: TIME_BUTTONS })).toHaveCount(0);
        // Schedules stay with the reviewers, so the board says nothing about who is late.
        await expect(page.getByText(/Late or not in|Everyone scheduled/)).toHaveCount(0);
      }
      await shot(page, 'owner-today', viewport.width);

      await page.goto('/companies/1/timekeeping-team');
      if (!after) {
        await expect(page.getByText(/review groups/).first()).toBeVisible();
        await shot(page, 'owner-whos-working', viewport.width);
        return;
      }
      await expect(page.getByText(OWNER_SAYS)).toBeVisible();
      for (const name of ['Employee 01', 'Employee 02', 'Employee 03']) await expect(page.locator('main').getByText(name).first()).toBeVisible();
      await expect(page.getByRole('alert')).toHaveCount(0);
      await expect(page.locator('main').getByRole('button', { name: TIME_BUTTONS })).toHaveCount(0);
      await expect(page.locator('main')).not.toContainText(/lunch|\d+ late|still to start/i);
      expect(await fits(page)).toBe(true);
      await shot(page, 'owner-whos-working', viewport.width);

      const link = page.getByRole('link', { name: 'See where reviewers are added' });
      if (viewport.width < 640) expect((await link.boundingBox())!.height).toBeGreaterThanOrEqual(44);
      await link.focus();
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/\/companies\/1\/timekeeping-assignments#review-groups$/);
      await expect(page.getByRole('heading', { name: 'Review groups' })).toBeInViewport();
      expect(writes).toEqual([]);
    });

    test('an accountant in no review group is told calmly who can add them, and sees no names', async ({ page }) => {
      await mockStaff(page, 'accountant');
      for (const [path, name] of [['timekeeping-today', 'accountant-today'], ['timekeeping-team', 'accountant-whos-working']]) {
        await page.goto(`/companies/1/${path}`);
        if (after) {
          await expect(page.getByText(OTHERS_SAY)).toBeVisible();
          await expect(page.getByRole('alert')).toHaveCount(0);
          await expect(page.getByRole('link', { name: 'See where reviewers are added' })).toHaveCount(0);
          await expect(page.getByText(/Employee 0\d/)).toHaveCount(0);
          expect(await fits(page)).toBe(true);
        } else await expect(page.getByText(/review group/).first()).toBeVisible();
        await shot(page, name, viewport.width);
      }
    });
  });
}
