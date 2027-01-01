import { expect, test, type Page, type Route } from '@playwright/test';

// Phase 2 small follow-ups, at 390 and 1280 px, every API call mocked with a
// made-up firm and client. The Inbox's empty Payroll work card says it counts
// regular payrolls only and where extra payrolls are. A read-only Pay
// schedule page shows the saved Files due and Approve by, the same dates as
// Coming paydays, even when a later saved schedule has its own deadlines.
//
// CAPTURE_EVIDENCE=1 writes screenshots to docs/evidence/small-follow-ups/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../docs/evidence/small-follow-ups';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';
// Monday Dec 28, 2026, 10:00 ChST.
const NOW = new Date('2026-12-28T00:00:00Z');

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

const kitchen = {
  id: 97, name: 'Harbor Finch Kitchen', organization_id: 4, organization_name: FIRM, active: true, active_employees: 6, total_employees: 6,
  pay_frequency: 'biweekly', portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
  demo: false, firm_ops_enabled: true, client_capabilities: [],
};

const noRuns = {
  total_active_runs: 0, overdue_count: 0, awaiting_files_count: 0, awaiting_files_now_count: 0, awaiting_files_later_count: 0,
  changes_requested_count: 0, draft_count: 0, awaiting_approval_count: 0, ready_to_commit_count: 0, waiting_on_client_count: 0,
  blocked_count: 0, unassigned_count: 0,
};

async function mockStaff(page: Page, capabilities: string[]): Promise<void> {
  await page.clock.setFixedTime(NOW);
  // Anything else the screens load answers empty. Registered first, so the routes below win.
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25, next_cursor: null }, stats: {} }));
  await page.route('**/api/v1/cable_ticket', route => json(route, { error: 'Not available in this test' }, 503));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 9, email: 'staff@tasa.example', name: 'Sample Staffer', role: 'admin', organization_id: 4, organization_name: FIRM,
    company_id: 97, capabilities,
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [kitchen], can_manage_clients: true, can_view_client_management: true, can_switch_company: true,
    billing_company_ids: [], current_company_id: 97,
  }));
  await page.route(/\/api\/v1\/admin\/client_inbox(\?.*)?$/, route => json(route, { data: [], meta: { next_cursor: null, per_page: 25 } }));
  await page.route(/\/api\/v1\/admin\/client_inbox\/counts(\?.*)?$/, route => json(route, {
    data: { unread_count: 0, waiting_count: 0, unread_messages: 0, unread_documents: 0, pending_changes: 0, waiting_payroll: 0,
      waiting_file_requests: 0, w4_forms_waiting: 0 },
    w4_forms_waiting_by_company: [],
  }));
  await page.route(/\/api\/v1\/admin\/client_inbox\/run_board(\?.*)?$/, route => json(route, {
    enabled: true, data: [], summary: noRuns, meta: { as_of: '2026-12-28', enabled_company_count: 1, live_company_count: 1, demo_run_count: 0 },
  }));
}

// Every two weeks, Sunday to Saturday, paid the Thursday after. Saved now:
// files 4 and approval 2 days before payday. A later schedule from Dec 27
// keeps the paydays but sets files 3 and approval 1 day before.
const schedule = {
  id: 31, effective_on: '2026-11-01', frequency: 'biweekly', period_rule: 'biweekly', period_start_weekday: 0,
  period_anchor_date: '2026-11-01', pay_date_rule: 'days_after_period_end', pay_date_offset_days: 5, payroll_cutoff_days_before: 7,
  payroll_cutoff_at_minutes: 1020, time_tracking_cutoff_rule: 'before_pay_date', time_tracking_cutoff_days: 1,
  timezone: 'Pacific/Guam', source: 'operator_confirmed', confirmation_status: 'confirmed', notes: 'Confirmed by the client',
  client_files_due_days_before_payday: 4, client_approval_due_days_before_payday: 2,
};

const row = (start_date: string, end_date: string, pay_date: string, files_due_on: string, approval_due_on: string) => ({
  start_date, end_date, pay_date, files_due_on, approval_due_on, files_due_overridden: false, approval_due_overridden: false, warnings: [],
});
// What the server saves and shows in Coming paydays.
const saved = [
  row('2026-12-13', '2026-12-26', '2026-12-31', '2026-12-24', '2026-12-29'),
  row('2026-12-27', '2027-01-09', '2027-01-14', '2027-01-11', '2027-01-13'),
  row('2027-01-10', '2027-01-23', '2027-01-28', '2027-01-25', '2027-01-27'),
  row('2027-01-24', '2027-02-06', '2027-02-11', '2027-02-08', '2027-02-10'),
  row('2027-02-07', '2027-02-20', '2027-02-25', '2027-02-22', '2027-02-24'),
  row('2027-02-21', '2027-03-06', '2027-03-11', '2027-03-08', '2027-03-10'),
];
// Today's 4 and 2 days put on every payday, the later schedule's too.
const previewed = [
  saved[0],
  row('2026-12-27', '2027-01-09', '2027-01-14', '2027-01-08', '2027-01-12'),
  row('2027-01-10', '2027-01-23', '2027-01-28', '2027-01-22', '2027-01-26'),
  row('2027-01-24', '2027-02-06', '2027-02-11', '2027-02-05', '2027-02-09'),
];

async function mockPaySchedule(page: Page, previews: string[]): Promise<void> {
  const paydayRule = { rule: 'next_business_day', rule_label: 'Next business day (within 7 days of the period end)', calendar: 'fed_and_guam' };
  await page.route(/\/api\/v1\/admin\/pay_schedule_settings(\?.*)?$/, route => json(route, { pay_schedule_settings: {
    pay_schedule: schedule, upcoming_pay_schedule: { ...schedule, id: 33, effective_on: '2026-12-27', client_files_due_days_before_payday: 3, client_approval_due_days_before_payday: 1 },
    aire_connected: false,
    workweek: { id: 32, effective_on: '2026-11-01', starts_on_weekday: 0, starts_at_minutes: 0, timezone: 'Pacific/Guam',
      source: 'operator_confirmed', confirmation_status: 'confirmed', notes: 'Confirmed by the client' },
    firm_ops_enabled: true,
    firm_deadline_defaults: { client_files_due_days_before_payday: 4, client_approval_due_days_before_payday: 2, max_days_before_payday: 31 },
    next_firm_schedule: { ...saved[0] },
    payday_rule: paydayRule, payday_rule_at_effective_on: null,
    operating_profile_lock_version: 3, open_calculated_history_runs: [],
  } }));
  await page.route(/\/api\/v1\/admin\/pay_schedule_settings\/upcoming_paydays(\?.*)?$/, route => {
    const url = new URL(route.request().url());
    const count = Number(url.searchParams.get('count') ?? 6);
    if (url.searchParams.has('files_due_days')) previews.push(url.search);
    const rows = url.searchParams.has('files_due_days') ? previewed : saved;
    return json(route, { upcoming_paydays: rows.slice(0, count), firm_ops_enabled: true, reason: null });
  });
}

async function fitsViewport(page: Page, width: number): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
}

for (const viewport of VIEWPORTS) {
  const { width } = viewport;

  test(`the empty Payroll work card says it counts regular payrolls and where extra ones are, at ${width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockStaff(page, ['payroll_operations', 'staff_workspace', 'manage_client_configuration']);
    await page.goto('/app/client-inbox');
    await expect(page.getByRole('heading', { name: 'Inbox', level: 1 })).toBeVisible();
    const card = page.locator('[aria-labelledby="inbox-payroll-work-title"]');
    if (after) {
      await expect(card.getByText('No regular payroll is late or due in the next 7 days. Bonus and other extra payrolls are in each client’s Pay periods.')).toBeVisible();
      await fitsViewport(page, width);
    } else {
      await expect(card.getByText(/payroll is late or due/)).toBeVisible();
    }
    await card.scrollIntoViewIfNeeded();
    await shot(page, 'inbox-payroll-work', width);
  });

  test(`a read-only Pay schedule shows the saved deadlines, the same as Coming paydays, at ${width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    await mockStaff(page, ['payroll_operations', 'staff_workspace']);
    const previews: string[] = [];
    await mockPaySchedule(page, previews);
    await page.goto('/pay-schedule-settings');
    await expect(page.getByText('Read-only schedule.')).toBeVisible();
    const deadlines = page.locator('#client-deadlines');
    const coming = page.locator('#coming-paydays');
    await expect(coming.getByText('Mon, Jan 11, 2027')).toBeVisible();
    if (after) {
      // The saved dates show once, under Coming paydays.
      await expect(coming.getByText('Wed, Jan 13, 2027')).toBeVisible();
      await expect(deadlines.getByText('Mon, Jan 11, 2027')).toHaveCount(0);
      await expect(page.getByText('Fri, Jan 8, 2027')).toHaveCount(0);
      expect(previews).toEqual([]);
      await fitsViewport(page, width);
    } else {
      await expect(deadlines.getByText('Fri, Jan 8, 2027')).toBeVisible();
    }
    await deadlines.scrollIntoViewIfNeeded();
    await shot(page, 'read-only-deadlines', width);
  });
}
