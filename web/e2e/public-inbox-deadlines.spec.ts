import { expect, test, type Page, type Route } from '@playwright/test';

// Piece 4b, Inbox and deadlines, at 390 and 1280 px, every API call mocked
// with a made-up firm and clients. Staff: the Inbox's first tab counts payroll
// due, missing files and W-4s waiting instead of reading as caught up, and
// Pay schedule puts Files due and Approve by first with a preview and the
// coming paydays. Client: Team Access says what each role can do, and the
// support visits page is named so nobody takes it for adding a coworker.
//
// CAPTURE_EVIDENCE=1 writes screenshots to docs/evidence/inbox-deadlines/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/inbox-deadlines';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';
// Monday Dec 28, 2026, 10:00 ChST.
const NOW = new Date('2026-12-28T00:00:00Z');

// The page scrolls inside <main>, so a whole-page picture grows the window to fit it first.
async function shot(page: Page, name: string, width: number, wholePage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  const viewport = page.viewportSize();
  if (wholePage && viewport) {
    const height = await page.evaluate(() => Math.max(document.documentElement.scrollHeight, document.querySelector('main')?.scrollHeight ?? 0));
    await page.setViewportSize({ width: viewport.width, height: Math.min(Math.max(height, viewport.height), 4000) });
  }
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${width}-${name}.png`, fullPage: wholePage });
  if (wholePage && viewport) await page.setViewportSize(viewport);
}

function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const baseCompany = {
  organization_id: 4, organization_name: FIRM, active: true, active_employees: 6, total_employees: 6, pay_frequency: 'biweekly',
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_management: true, payroll_environment: 'live',
  test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null, demo: false,
};
const kitchen = { ...baseCompany, id: 97, name: 'Harbor Finch Kitchen', firm_ops_enabled: true, client_capabilities: ['manage_client_configuration'] };
const cafe = { ...baseCompany, id: 98, name: 'Reef Lantern Cafe', firm_ops_enabled: false, client_capabilities: [] };
const bakery = { ...baseCompany, id: 99, name: 'Coral Gate Bakery', firm_ops_enabled: true, client_capabilities: [] };

const runRow = (overrides: Record<string, unknown>) => ({
  key: 'submission_period:1', company_id: 97, company_name: kitchen.name, is_demo: false, source: 'submission_period',
  pay_period_id: null, pay_period_status: null, correction_run: false, submission_period_id: 1, submission_status: 'open',
  start_date: '2026-12-13', end_date: '2026-12-26', period_label: 'Dec 13 – Dec 26, 2026', files_open: true,
  files_due_on: '2026-12-24', approval_due_on: '2026-12-29', pay_date: '2026-12-31', files_due_overridden: false,
  approval_due_overridden: false, warnings: [], stage: 'awaiting_files', next_owner: 'client', portal_files_enabled: true,
  staff_contact: null, overdue: true, tax_deposits: { active: false }, fulfillment: null,
  blockers: [{ kind: 'files_overdue', label: 'Payroll files are overdue', severity: 'danger', overdue: true, due_on: '2026-12-24' }],
  links: { primary: '/companies/97/payroll-submissions/1', pay_period: null, submission_period: '/companies/97/payroll-submissions/1' },
  ...overrides,
});

const runBoard = {
  enabled: true,
  data: [
    runRow({}),
    runRow({ key: 'submission_period:2', company_id: 99, company_name: bakery.name, submission_period_id: 2, start_date: '2026-12-27',
      end_date: '2027-01-09', period_label: 'Dec 27, 2026 – Jan 9, 2027', files_open: false, files_due_on: '2027-01-08',
      approval_due_on: '2027-01-12', pay_date: '2027-01-14', overdue: false, blockers: [] }),
  ],
  summary: { total_active_runs: 2, overdue_count: 1, awaiting_files_count: 2, awaiting_files_now_count: 1, awaiting_files_later_count: 1,
    changes_requested_count: 0, draft_count: 0, awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 2,
    blocked_count: 0, unassigned_count: 2 },
  meta: { as_of: '2026-12-28', enabled_company_count: 2, live_company_count: 3, demo_run_count: 0 },
};

async function mockStaff(page: Page): Promise<void> {
  await page.clock.setFixedTime(NOW);
  // Anything else the screens load answers empty. Registered first, so the routes below win.
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25, next_cursor: null }, stats: {} }));
  await page.route('**/api/v1/cable_ticket', route => json(route, { error: 'Not available in this test' }, 503));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 9, email: 'staff@tasa.example', name: 'Sample Staffer', role: 'admin', organization_id: 4, organization_name: FIRM,
    company_id: 97, capabilities: ['payroll_operations', 'staff_workspace', 'manage_client_configuration'],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [kitchen, cafe, bakery], can_manage_clients: true, can_view_client_management: true, can_switch_company: true,
    billing_company_ids: [], current_company_id: 97,
  }));
  await page.route(/\/api\/v1\/admin\/client_inbox(\?.*)?$/, route => json(route, { data: [], meta: { next_cursor: null, per_page: 25 } }));
  await page.route(/\/api\/v1\/admin\/client_inbox\/counts(\?.*)?$/, route => json(route, {
    data: { unread_count: 0, waiting_count: 0, unread_messages: 0, unread_documents: 0, pending_changes: 0, waiting_payroll: 0,
      waiting_file_requests: 0, w4_forms_waiting: 1 },
    w4_forms_waiting_by_company: [{ company_id: 98, company_name: cafe.name, count: 1 }],
  }));
  await page.route(/\/api\/v1\/admin\/client_inbox\/run_board(\?.*)?$/, route => json(route, runBoard));
}

// Every two weeks, Sunday to Saturday, paid the Thursday after (5 days). Files
// due 4 days before payday lands on a Sunday, so it moves back to Friday (and
// past Christmas Day in December).
const schedule = {
  id: 31, effective_on: '2026-11-01', frequency: 'biweekly', period_rule: 'biweekly', period_start_weekday: 0,
  period_anchor_date: '2026-11-01', pay_date_rule: 'days_after_period_end', pay_date_offset_days: 5, payroll_cutoff_days_before: 7,
  payroll_cutoff_at_minutes: 1020, time_tracking_cutoff_rule: 'before_pay_date', time_tracking_cutoff_days: 1,
  timezone: 'Pacific/Guam', source: 'operator_confirmed', confirmation_status: 'confirmed', notes: 'Confirmed by the client',
  client_files_due_days_before_payday: null, client_approval_due_days_before_payday: null,
};

const paydays = [
  ['2026-12-13', '2026-12-26', '2026-12-31', '2026-12-24', '2026-12-29'],
  ['2026-12-27', '2027-01-09', '2027-01-14', '2027-01-08', '2027-01-12'],
  ['2027-01-10', '2027-01-23', '2027-01-28', '2027-01-22', '2027-01-26'],
  ['2027-01-24', '2027-02-06', '2027-02-11', '2027-02-05', '2027-02-09'],
  ['2027-02-07', '2027-02-20', '2027-02-25', '2027-02-19', '2027-02-23'],
  ['2027-02-21', '2027-03-06', '2027-03-11', '2027-03-05', '2027-03-09'],
].map(([start_date, end_date, pay_date, files_due_on, approval_due_on]) => ({
  start_date, end_date, pay_date, files_due_on, approval_due_on, files_due_overridden: false, approval_due_overridden: false, warnings: [],
}));

async function mockPaySchedule(page: Page): Promise<void> {
  const paydayRule = { rule: 'next_business_day', rule_label: 'Next business day (within 7 days of the period end)', calendar: 'fed_and_guam' };
  await page.route(/\/api\/v1\/admin\/pay_schedule_settings(\?.*)?$/, route => json(route, { pay_schedule_settings: {
    pay_schedule: schedule, upcoming_pay_schedule: null, aire_connected: false,
    workweek: { id: 32, effective_on: '2026-11-01', starts_on_weekday: 0, starts_at_minutes: 0, timezone: 'Pacific/Guam',
      source: 'operator_confirmed', confirmation_status: 'confirmed', notes: 'Confirmed by the client' },
    firm_ops_enabled: true,
    firm_deadline_defaults: { client_files_due_days_before_payday: 4, client_approval_due_days_before_payday: 2, max_days_before_payday: 31 },
    next_firm_schedule: { start_date: '2026-12-13', end_date: '2026-12-26', ...paydays[0] },
    payday_rule: paydayRule,
    payday_rule_at_effective_on: new URL(route.request().url()).searchParams.get('effective_on') ? paydayRule : null,
    operating_profile_lock_version: 3, open_calculated_history_runs: [],
  } }));
  await page.route(/\/api\/v1\/admin\/pay_schedule_settings\/upcoming_paydays(\?.*)?$/, route => {
    const count = Number(new URL(route.request().url()).searchParams.get('count') ?? 6);
    return json(route, { upcoming_paydays: paydays.slice(0, count), firm_ops_enabled: true, reason: null });
  });
  await page.route(/\/api\/v1\/admin\/pay_schedule_settings\/payday_preview(\?.*)?$/, route => json(route, { current_paydays: [], proposed_paydays: [], reason: null }));
}

async function mockClient(page: Page, access: 'manager' | 'viewer' = 'manager'): Promise<void> {
  await page.clock.setFixedTime(NOW);
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/cable_ticket', route => json(route, { error: 'Not available in this test' }, 503));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: access,
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: kitchen.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [{ ...kitchen, client_capabilities: [] }], can_manage_clients: false, can_view_client_management: false,
    can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/team_access', route => json(route, {
    company: { id: 97, name: kitchen.name },
    counts: { total: 2, managers: 1, viewers: 1, active: 2, invited: 0 },
    members: [
      { id: 41, name: 'Wren Example', email: 'manager@harborfinch.example', access_level: 'manager', access_level_label: 'Manager',
        status: 'active', status_label: 'Active', last_sign_in_at: '2026-12-27T22:00:00Z', is_current_user: true },
      { id: 42, name: 'Kai Example', email: 'kai@harborfinch.example', access_level: 'viewer', access_level_label: 'View-only',
        status: 'active', status_label: 'Active', last_sign_in_at: '2026-12-20T01:00:00Z', is_current_user: false },
    ],
  }));
  await page.route('**/api/v1/client/support_access_logs', route => json(route, { events: [] }));
}

async function fitsViewport(page: Page, width: number): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
}

for (const viewport of VIEWPORTS) {
  const { width } = viewport;

  test(`staff Inbox counts payroll work it can't list as rows at ${width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockStaff(page);
    await page.goto('/app/client-inbox');
    await expect(page.getByRole('heading', { name: 'Inbox', level: 1 })).toBeVisible();
    if (after) {
      const card = page.locator('[aria-labelledby="inbox-payroll-work-title"]');
      await expect(card.getByRole('button', { name: '1 payroll run is late' })).toBeVisible();
      await expect(card.getByRole('button', { name: '1 payroll is due by Jan 4, 2027' })).toBeVisible();
      await expect(card.getByRole('button', { name: '1 client hasn’t sent files for this payday' })).toBeVisible();
      await expect(card.getByText('1 client still to send files for later paydays.')).toBeVisible();
      await expect(card.getByText('1 W-4 form waits for staff review')).toBeVisible();
      await expect(card.getByRole('button', { name: 'Reef Lantern Cafe: 1' })).toBeVisible();
      await expect(page.getByTestId('inbox-coverage-note')).toContainText('Paydays and missing files don’t show here for Reef Lantern Cafe yet');
      await expect(page.getByText('All caught up')).toHaveCount(0);
      await fitsViewport(page, width);
    } else {
      await page.waitForLoadState('networkidle');
    }
    await shot(page, 'inbox', width, true);

    if (after) {
      await page.getByRole('button', { name: '1 client hasn’t sent files for this payday' }).click();
      await expect(page).toHaveURL(/view=runs/);
      await expect(page.getByText('Awaiting files, this payday').first()).toBeVisible();
    } else {
      await page.getByRole('tab', { name: 'Payroll runs' }).click();
      await page.waitForLoadState('networkidle');
    }
    await shot(page, 'run-board', width);
  });

  test(`Pay schedule puts Files due and Approve by first, with the next dates, at ${width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockStaff(page);
    await mockPaySchedule(page);
    await page.goto('/pay-schedule-settings');
    if (after) {
      await page.getByRole('button', { name: 'Change schedule or workweek' }).click();
      const files = page.getByLabel('Files due', { exact: true });
      await expect(files).toBeVisible();
      await expect(files.locator('option:checked')).toHaveText('Usual: Friday (4 days before payday is a Sunday)');
      await expect(page.getByLabel('Approve by', { exact: true }).locator('option:checked')).toHaveText('Usual: Tuesday (2 days before payday)');
      await expect(page.getByRole('heading', { name: 'Coming paydays' })).toBeVisible();
      await fitsViewport(page, width);
      // Picking another weekday previews the next dates before anything is saved.
      const previews: string[] = [];
      page.on('request', request => { if (request.url().includes('upcoming_paydays')) previews.push(request.url()); });
      await files.selectOption({ label: 'Monday (3 days before payday)' });
      await expect.poll(() => previews.some(url => new URL(url).searchParams.get('files_due_days') === '3')).toBe(true);
    } else {
      await expect(page.getByRole('button', { name: 'Confirm & save schedule' })).toBeVisible();
    }
    await shot(page, 'pay-schedule', width, true);

    // Search finds the fields by "files due" and lands on them, from another page.
    if (after) {
      await page.goto('/app/client-inbox');
      await expect(page.getByRole('heading', { name: 'Inbox', level: 1 })).toBeVisible();
      await page.keyboard.press('ControlOrMeta+K');
      const search = page.getByRole('dialog', { name: 'Find a page or client' });
      await search.locator('input[aria-label="Find a page or client"]').fill('files due');
      // The best match is picked first; Enter opens it, as a keyboard user would.
      await expect(search.getByRole('button', { name: /Files due and Approve by/ }).first()).toBeVisible();
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/\/pay-schedule-settings#client-deadlines$/);
      await expect(page.getByLabel('Files due', { exact: true })).toBeFocused();
    }
  });

  test(`client Team Access says what each role can do, and Visits isn't mistaken for adding someone, at ${width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockClient(page);
    await page.goto('/team-access');
    await expect(page.getByText('Wren Example').filter({ visible: true }).first()).toBeVisible();
    if (after) {
      await expect(page.getByTestId('team-access-roles')).toContainText('View-only people can see payroll, pay stubs and files');
      // The app's own name stays in the menu; the page itself names the firm.
      await expect(page.getByRole('main').getByText(/Cornerstone/)).toHaveCount(0);
      await fitsViewport(page, width);
    }
    await shot(page, 'team-access', width, true);

    await page.goto('/support-access');
    if (after) {
      await expect(page.getByRole('heading', { name: `Visits from ${FIRM}` })).toBeVisible();
      // The sentence says this page adds no one; the link next to it is how a manager asks.
      await expect(page.getByText(`each visit is listed here. This page doesn't add anyone.`)).toBeVisible();
      await expect(page.getByRole('main').getByRole('link', { name: 'Give a coworker access' })).toBeVisible();
      // The app's own name stays in the menu; the page itself names the firm.
      await expect(page.getByRole('main').getByText(/Cornerstone/)).toHaveCount(0);
      await fitsViewport(page, width);
    } else {
      await page.waitForLoadState('networkidle');
    }
    await shot(page, 'visits', width);
  });

  test(`a View-only person on Visits is told to ask their company's manager at ${width}px`, async ({ page }) => {
    test.skip(!after, 'Added with the review fixes; there is no before.');
    await page.setViewportSize(viewport);
    await mockClient(page, 'viewer');
    await page.goto('/support-access');
    await expect(page.getByRole('heading', { name: `Visits from ${FIRM}` })).toBeVisible();
    await expect(page.getByText(`This page doesn't add anyone. To give a coworker access, ask your company’s manager to contact ${FIRM}.`)).toBeVisible();
    await expect(page.getByRole('main').getByRole('link', { name: 'Give a coworker access' })).toHaveCount(0);
    await expect(page.getByText(/in Messages/)).toHaveCount(0);
    await fitsViewport(page, width);
    await shot(page, 'visits-view-only', width);
  });
}
