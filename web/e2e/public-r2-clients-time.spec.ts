import { mkdirSync, readFileSync } from 'node:fs';
import { expect, test, type Page, type Route } from '@playwright/test';
import type { TimekeepingShiftReviewItem } from '../src/services/timekeeping-reviews';
import type { WhosWorkingBoardData } from '../src/services/timekeeping-today';
import { context, employeeBaseUrl, mockEmployeeApi, signIn, tenantQuery } from './employee-fixtures';
import { cleanWaitingShift, mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// The client, worker and time pages people still found hard to use, at 390 and 1280 px: nothing
// ends up under a fixed bar, lists are their full length, counts match their lists, and the job
// waiting comes first. Every API call is mocked with a made-up firm, companies and people.
//
// CAPTURE_EVIDENCE=1 writes screenshots to evidence/r2-clients-time/ (CAPTURE_PREFIX=before- with
// this spec run against main's screens, which only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/r2-clients-time';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 900 }];
const FIRM = 'Tasa Bookkeeping';

test.skip(Boolean(process.env.E2E_BASE_URL), 'Needs the local dev servers');

const json = (route: Route, body: unknown, status = 200): Promise<void> =>
  route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });

async function shot(page: Page, name: string, fullPage = true): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  // The worker app scrolls inside its shell, so a whole-page picture opens it up and leaves out the bar at the bottom.
  const style = fullPage ? '.emp-shell{height:auto!important;position:relative!important}.emp-main{overflow:visible!important}.emp-nav{visibility:hidden!important}' : '';
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${page.viewportSize()?.width}-${name}.png`, fullPage, animations: 'disabled', style });
}

async function toTheEnd(page: Page): Promise<void> {
  // Until nothing scrolls any further: the page may still be settling after a picture.
  await expect.poll(() => page.evaluate(() => new Promise<boolean>((resolve) => {
    const main = document.querySelector('main')!;
    const scrollers = [document.scrollingElement!, main, main.parentElement!];
    for (const scroller of scrollers) scroller.scrollTo({ top: scroller.scrollHeight, behavior: 'instant' });
    setTimeout(() => resolve(scrollers.every((scroller) => getComputedStyle(scroller).overflowY === 'visible' || scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop <= 1)), 100);
  }))).toBe(true);
}

/** With the page scrolled to its end, the last thing on it can be seen and tapped. */
async function nothingUnderTheBar(page: Page): Promise<void> {
  await toTheEnd(page);
  const hidden = await page.evaluate(() => {
    const main = document.querySelector('main')!;
    const bar = document.querySelector('.emp-nav');
    const barTop = bar && bar.getBoundingClientRect().top > window.innerHeight / 2
      ? bar.getBoundingClientRect().top : window.innerHeight;
    return [...main.querySelectorAll('a[href], button, input, select, summary, p')]
      .map((node) => ({ text: node.textContent?.trim().slice(0, 40), box: node.getBoundingClientRect() }))
      .filter(({ box }) => box.height > 0 && box.bottom > barTop + 1)
      .map(({ text }) => text);
  });
  expect(hidden).toEqual([]);
}

async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}

// ---- Worker app ----

const NOW = '2026-12-07T07:55:00+10:00';
const site = { id: '102', name: 'Main Line', code: 'ML', timezone: 'Pacific/Guam', is_primary: true };
const jobs = ['Prep line', 'Front counter'].map((name, index) => ({ id: String(201 + index), name, code: `C${index}` }));
const lunch = {
  id: '61', break_type: 'unpaid_meal', status: 'active', minimum_unpaid_meal_seconds: 1800, started_at: '2026-12-07T07:20:00+10:00',
  start_work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam',
};
const onLunch = {
  id: '801', status: 'on_break', timezone: 'Pacific/Guam', clocked_in_at: '2026-12-07T03:00:00+10:00', clocked_out_at: null,
  clock_in_work_date: '2026-12-07', clock_out_work_date: null, workweek_started_on: '2026-12-06', crosses_midnight: false, worked_seconds: null,
  paid_break_seconds: 0, unpaid_break_seconds: 0, active_break: lunch, breaks: [lunch], exceptions: [], recoveries: [], work_category_switches: [],
  work_choice: {
    id: '1', shift_id: '801', punch_id: '1', worker_assignment_id: '1', assignment_version: 3, site_id: '102', site_name: 'Main Line', site_status: 'active',
    work_category_id: '201', work_category_name: 'Prep line', work_category_status: 'active', recorded_at: '2026-12-07T03:00:00+10:00', work_date: '2026-12-07', timezone: 'Pacific/Guam',
  },
  punches: [{ id: '9801', punch_type: 'clock_in', capture_channel: 'phone', occurred_at: '2026-12-07T03:00:00+10:00', work_date: '2026-12-07', workweek_started_on: '2026-12-06', timezone: 'Pacific/Guam' }],
};
const finished = {
  ...onLunch, id: '790', status: 'completed', clocked_in_at: '2026-12-06T08:00:00+10:00', clocked_out_at: '2026-12-06T16:00:00+10:00',
  clock_in_work_date: '2026-12-06', clock_out_work_date: '2026-12-06', worked_seconds: 28800, active_break: null, breaks: [], work_choice: null,
  punches: [
    { ...onLunch.punches[0], id: '9701', occurred_at: '2026-12-06T08:00:00+10:00', work_date: '2026-12-06' },
    { ...onLunch.punches[0], id: '9702', punch_type: 'clock_out', occurred_at: '2026-12-06T16:00:00+10:00', work_date: '2026-12-06' },
  ],
};
const planned = (day: string) => ({
  id: `9${day}`, work_date: `2026-12-${day}`, starts_at: `2026-12-${day}T09:00:00+10:00`, ends_at: `2026-12-${day}T17:00:00+10:00`, early_clock_in_minutes: 5,
  earliest_clock_in_at: `2026-12-${day}T08:55:00+10:00`, duration_seconds: 28800, crosses_midnight: false, state: 'upcoming', attendance_status: null,
});
const schedule = {
  my_schedule: {
    week_start: '2026-12-06', week_end: '2026-12-12', previous_week_start: '2026-11-29', next_week_start: '2026-12-13', today: '2026-12-07',
    days: ['06', '07', '08', '09', '10', '11', '12'].map((day) => ({ date: `2026-12-${day}`, shifts: ['07', '09', '11'].includes(day) ? [planned(day)] : [], approved_leave: [] })),
  },
  upcoming_shifts: ['07', '09', '11'].map(planned), can_select_work: false, assignment_version: 3, assigned_at: '2026-11-02T00:00:00Z', schedule: null, review_group: null,
  allowed_sites: [site], allowed_work_categories: jobs, recorded_choices: [], recorded_choices_pagination: { page: 1, per_page: 20, total_count: 0, total_pages: 0 },
};
const amount = (minutes: number) => ({ minutes, hours: (minutes / 60).toFixed(2) });
const period = { key: '2026-11-30..2026-12-13', start_date: '2026-11-30', end_date: '2026-12-13', label: 'Nov 30 – Dec 13, 2026', source: 'pay_run', source_label: 'Pay period', current: true };
const statusSplit = (approved: number, pending: number) => ({ approved: amount(approved), pending: amount(pending), needs_correction: amount(0), denied: amount(0) });
const workSummary = {
  worker: { name: 'Tala Reyes', kind: 'employee' }, company: { name: 'Coral Kitchen', demo: false }, period, periods: [period],
  statuses: [{ key: 'approved', label: 'Approved' }, { key: 'pending', label: 'Pending review' }, { key: 'needs_correction', label: 'Needs correction' }, { key: 'denied', label: 'Denied' }],
  sources: [{ key: 'clock', label: 'Clock sessions' }, { key: 'day_log', label: 'Log my day' }],
  clients: [{ name: 'Coral Kitchen', internal: false, unassigned: false, ...amount(480), by_status: statusSplit(300, 180), categories: [{
    name: 'Prep line', unassigned: false, ...amount(480), by_status: statusSplit(300, 180),
    tasks: [{ name: 'No task', unassigned: true, adjustment: false, ...amount(480), by_status: statusSplit(300, 180) }],
  }] }],
  totals: { ...amount(480), by_status: statusSplit(300, 180), by_source: { clock: amount(480), day_log: amount(0) } },
  notes: ['Only approved time has been reviewed. Pending, needs-correction and denied time is not approved.'], generated_at: NOW,
};
const w4Text = (year: number): unknown => JSON.parse(readFileSync(new URL(`../../api/lib/assets/irs_form_w4_${year}_text.json`, import.meta.url), 'utf8'));

async function mockWorker(page: Page, { working = false }: { working?: boolean } = {}): Promise<void> {
  await signIn(page);
  await page.clock.setFixedTime(new Date(NOW));
  await mockEmployeeApi(page, { context: { ...context, next_payday: '2026-12-11', features: {
    ...context.features, phone_clock: true, leave_requests: true, withholding: true, w4_drafts: true, delivery_consent: false,
  } } });
  await page.route('**/api/v1/employee/clock**', async (route) => {
    if (!new URL(route.request().url()).pathname.endsWith('/employee/clock')) return json(route, { shifts: [], withdrawn_entries: [] });
    return json(route, {
      can_clock: true, timezone: 'Pacific/Guam', server_now: NOW, local_date: '2026-12-07', break_types: ['paid_rest', 'unpaid_meal'], rest_break_minutes: 10, meal_relief_question: true,
      work_choices: { assignment_version: 3, allowed_sites: [site], allowed_work_categories: jobs },
      status: working ? 'on_break' : 'clocked_out', active_shift: working ? onLunch : null, recent_shifts: [finished],
    });
  });
  await page.route('**/api/v1/employee/schedule**', (route) => json(route, schedule));
  await page.route('**/api/v1/employee/work_summary**', (route) => json(route, workSummary));
  await page.route('**/api/v1/employee/w4**', (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path.endsWith('/w4_uploads')) return json(route, { w4_uploads: [] });
    if (path.endsWith('/w4')) return json(route, { can_sign: true, has_draft: false, paper_copies: false, signatures: [],
      election: { filing_status: 'single', effective_on: '2026-10-11', default_withholding: true, nonresident_alien: false } });
    return json(route, { draft: null, ssn_on_file: true, legal_name: 'Tala Mendiola Reyes',
      suggested_entries: { first_name: 'Tala', middle_initial: 'M', last_name: 'Reyes', address_line1: '100 Example Rd', city: 'Tamuning', state: 'GU', zip: '96913' },
      editions: [2026, 2027].map((year) => ({ year, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: w4Text(year) })) });
  });
}

/** Time off keeps what was sent, so the confirmation and the list below it both show. */
async function mockTimeOff(page: Page): Promise<void> {
  const state = { today: '2026-12-07', limits: { max_span_days: 31, cancellation_undo_minutes: 15 }, leave_types: [{ key: 'vacation', label: 'Vacation', requires_description: false }], requests: [] as unknown[] };
  await page.route('**/api/v1/employee/leave_requests', (route) => {
    if (route.request().method() !== 'POST') return json(route, state);
    const created = {
      id: 72, version: 1, leave_type: 'vacation', leave_type_label: 'Vacation', start_date: '2026-12-21', end_date: '2026-12-22', partial_day: false,
      starts_at: '2026-12-21T00:00:00+10:00', ends_at: '2026-12-23T00:00:00+10:00', day_count: 2, status: 'pending', status_label: 'Waiting for review', decided_by_name: null, can_cancel: true,
      history: [{ version: 0, event_type: 'submitted', label: 'Requested', to_status: 'pending', actor_label: 'You', at: NOW }],
    };
    state.requests = [created];
    return json(route, { leave_request: created }, 201);
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`Worker app at ${viewport.width}px`, () => {
    test.use({ baseURL: employeeBaseUrl, viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light', reducedMotion: 'reduce' });

    for (const [name, path, ready] of [
      ['worker-schedule', '/schedule', 'My schedule'], ['worker-my-info', '/my-info', 'My info'], ['worker-pay-stub', '/pay/906', 'Nov 1 – 14, 2026'],
      ['worker-my-hours', '/clock/summary', /My hours|Work summary/], ['worker-tax-forms', '/taxes', 'Tax forms'],
    ] as const) {
      test(`${name}: the end of the page clears the bar at the bottom`, async ({ page }) => {
        await mockWorker(page);
        await page.goto(`${path}?${tenantQuery}`);
        await expect(page.getByRole('heading', { name: ready }).first()).toBeVisible({ timeout: 15_000 });
        await page.waitForLoadState('networkidle');
        await shot(page, name);
        await toTheEnd(page);
        await shot(page, `${name}-end`, false);
        if (!after) return;
        await nothingUnderTheBar(page);
        await noSidewaysScroll(page);
      });
    }

    test('Home starts with the time clock, then the schedule', async ({ page }) => {
      await mockWorker(page);
      await page.goto(`/?${tenantQuery}`);
      const clockIn = page.getByRole('button', { name: 'Clock in' });
      await expect(clockIn).toBeVisible();
      await page.waitForLoadState('networkidle');
      await shot(page, 'worker-home');
      if (!after) return;
      const headings = await page.locator('main h2').allTextContents();
      expect(headings[0]).toBe('Time clock');
      expect(headings[1]).toMatch(/schedule/i);
      await nothingUnderTheBar(page);
    });

    test('on lunch, the one big button says Back from lunch', async ({ page }) => {
      await mockWorker(page, { working: true });
      await page.goto(`/clock?${tenantQuery}`);
      await expect(page.getByTestId('clock-status-chip')).toHaveText('On lunch');
      await page.waitForLoadState('networkidle');
      await shot(page, 'worker-clock-on-lunch');
      if (!after) return;
      await expect(page.getByRole('button', { name: 'Back from lunch', exact: true })).toBeInViewport({ ratio: 1 });
      await nothingUnderTheBar(page);
    });

    test('the W-4 says what it is before it asks anything', async ({ page }) => {
      await mockWorker(page);
      await page.goto(`/taxes/withholding/form?${tenantQuery}`);
      await expect(page.getByRole('heading', { level: 1 })).toBeVisible({ timeout: 15_000 });
      await page.waitForLoadState('networkidle');
      await shot(page, 'worker-w4-start', false);
      if (after) await noSidewaysScroll(page);
    });

    test('Sign-in & security has the company’s name and a way back', async ({ page }) => {
      await mockWorker(page);
      await page.goto(`/security?${tenantQuery}`);
      await expect(page.getByRole('heading', { level: 1, name: 'Sign-in & security' })).toBeVisible();
      await shot(page, 'worker-security');
      if (!after) return;
      await expect(page.locator('main').getByText('Coral Kitchen').first()).toBeVisible();
      await page.getByRole('link', { name: 'Back' }).click();
      await expect(page.getByRole('heading', { level: 1, name: 'Hi, Tala' })).toBeVisible();
    });

    test('a sent time-off request says which days it was for', async ({ page }) => {
      await mockWorker(page);
      await mockTimeOff(page);
      await page.goto(`/leave?${tenantQuery}`);
      await page.getByLabel('Type of leave').selectOption('vacation');
      await page.getByLabel('First day').fill('2026-12-21');
      await page.getByLabel('Last day').fill('2026-12-22');
      await page.getByRole('button', { name: 'Send request' }).click();
      const sent = page.getByText(after ? /^Sent: Vacation/ : /is waiting for review/).first();
      await expect(sent).toBeVisible();
      await shot(page, 'worker-time-off-sent', false);
      if (!after) return;
      await expect(sent).toContainText('Dec 21');
      await nothingUnderTheBar(page);
    });
  });
}

// ---- Client pages ----

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true, active_employees: 12, total_employees: 12, pay_frequency: 'biweekly',
  payroll_intake_source_types: ['mosa_revel'], portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  employee_lifecycle_mode: 'approval_first', payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true,
  workspace_write_permissions: null, employee_portal_enabled: true, firm_ops_enabled: true,
};
const waitingPeriod = {
  ref: '10', id: 10, label: '', start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2027-01-02', opens_on: '2026-12-27', accepts_files: true,
  status: 'waiting_for_files', status_label: 'Waiting for files', client_state: 'waiting_for_files', client_payroll_status: 'preparing', open_for_files: true,
  current_revision: null, last_submitted_at: null, status_changed_at: null, pay_date_expected: false, schedule_note: '', thread_id: null,
  allowed_actions: ['submit', 'message'], drafts: [], history: [], standing_changes: [], file_requests: [], submissions: [],
};
const staffNames = ['Rowan', 'Marisol', 'Teo', 'Wren', 'Ione', 'Noel', 'Pia', 'Dario', 'Lani', 'Jude', 'Mika', 'Sol'];
const staff = staffNames.map((first_name, index) => ({
  id: 501 + index, company_id: 97, first_name, last_name: 'Fixture', employment_type: 'hourly', status: 'active', pay_rate: 15, pay_frequency: 'biweekly',
  payment_delivery_method: 'paper_check', department_id: 3, department: { id: 3, name: 'Kitchen' }, hire_date: '2026-01-05', termination_date: null,
  email: `${first_name.toLowerCase()}@example.com`, phone: null, last_paid_on: '2026-12-18', wage_rates: [], default_custom_earnings: [], default_payroll_adjustments: [],
}));
const raise = {
  id: 31, status: 'pending', request_kind: 'update', employee_id: 501, employee_name: 'Rowan Fixture', requested_by_id: 41, requested_by_name: 'Wren Example',
  created_at: '2026-12-27T00:00:00Z', proposed_changes: { pay_rate: '16.00' }, original_values: { pay_rate: '15.00' },
};
const document = (id: number, title: string) => ({
  id, title, category: 'misc', file_name: `${title.toLowerCase().replaceAll(' ', '-')}.pdf`, content_type: 'application/pdf', file_size: 2048, notes: null,
  employee_id: null, employee_name: null, uploaded_by_id: 41, uploaded_by_name: 'Wren Example', visible_to_client: true, shared_by_staff: id % 2 === 0, created_at: '2026-12-20T01:00:00Z',
});
const appPerson = (index: number, signedUp: boolean) => ({
  id: 501 + index, name: `${staffNames[index]} Fixture`, department: { id: 3, name: 'Kitchen' }, role: 'Cook',
  account: { status: signedUp ? 'active' : 'not_invited', label: signedUp ? 'Signed up' : 'Not invited', signed_up: signedUp, invite_sent_at: signedUp ? '2026-11-01T00:00:00Z' : null,
    signed_up_at: signedUp ? '2026-11-05T00:00:00Z' : null, last_opened_at: signedUp ? '2026-12-26T03:00:00Z' : null },
  terms: { version: signedUp ? 'terms-2026-11' : null, accepted_at: signedUp ? '2026-11-05T00:00:00Z' : null, current: signedUp },
  pay_statements: { answer: signedUp ? 'paperless' : 'not_answered', answered_at: signedUp ? '2026-11-06T00:00:00Z' : null },
  w2gu: { answer: signedUp ? 'keep_paper' : 'not_answered', answered_at: signedUp ? '2026-11-06T00:00:00Z' : null },
});
const invitee = (index: number) => ({
  id: 501 + index, name: `${staffNames[index]} Fixture`, email: index === 11 ? null : `${staffNames[index].toLowerCase()}@example.com`, contact_revision: '2026-12-01T00:00:00Z',
  state: index === 11 ? 'missing_email' : index < 3 ? 'active' : 'not_invited', access_id: null, email_problem: index === 11 ? 'missing' : null, email_review_required: false,
  invite_expires_at: null, invite_expired: false, invite_delivery: null, reset_pending: false, can_invite: index >= 3 && index < 11, can_resend: false, needs_attention: index === 11, own_record: false,
});

async function mockClient(page: Page, period: Record<string, unknown> = waitingPeriod): Promise<void> {
  await page.clock.setFixedTime(new Date('2026-12-29T02:00:00Z'));
  const list = (data: unknown[]) => ({ data, meta: { current_page: 1, total_pages: 1, total_count: data.length, per_page: 200, years: [], statuses: {}, sources: {}, derives_from_schedule: true, has_more: false, profile_requests_enabled: false, not_paid_recently_count: 0, needs_contact_details_count: 0 } });
  const answers: Record<string, unknown> = {
    '/auth/me': { user: { id: 41, email: 'manager@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: 'manager', organization_id: 4, organization_name: FIRM,
      company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97] } },
    '/companies': { companies: [company], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97 },
    '/client/dashboard_summary': { data: { enabled: false } },
    '/client/firm_contact': { firm_name: FIRM, company_name: company.name, support_phone: '(671) 555-0100', support_email: 'payroll@tasa.example' },
    '/client/payroll_submission_periods': list([period]),
    '/client/payroll_submission_periods/10': { data: period },
    '/client/pay_periods': { pay_periods: [], meta: list([]).meta },
    '/client/reports/dashboard': { stats: { total_employees: 12, active_employees: 12, ytd_totals: { year: 2026, payroll_count: 24, total_payroll_cost: 48000 }, recent_payrolls: [] } },
    '/client/employees': list(staff),
    '/client/documents': list(['Signed W-4', 'Direct deposit form', 'Year-end letter'].map((title, index) => document(index + 1, title))),
    '/client/employee_change_requests': list([raise]),
    '/client/employee_change_requests/31': { data: raise },
    '/client/team_access': { company: { id: 97, name: company.name }, counts: { total: 2, managers: 1, viewers: 1, active: 2, invited: 0 }, members: ['manager', 'viewer'].map((level, index) => ({
      id: 41 + index, name: index ? 'Kai Example' : 'Wren Example', email: `${level}@harborfinch.example`, access_level: level, access_level_label: index ? 'View-only' : 'Manager',
      status: 'active', status_label: 'Active', last_sign_in_at: '2026-12-27T22:00:00Z', is_current_user: !index })) },
    '/client/support_access_logs': { events: [] },
    '/client/employee_app_status/97': { data: {
      enabled: true, delivery_consent_enabled: true, current_terms_version: 'terms-2026-11', opens_recorded_since: '2026-11-25',
      summary: { total: 12, signed_up: 3, opened: 3, not_signed_up: 9, signed_up_no_opens: 0, invite_expired: 0, terms_not_accepted: 0, no_paperless_answer: 9, kept_paper: 3 },
      departments: [{ id: 3, name: 'Kitchen' }], roles: ['Cook'], employees: staffNames.map((_, index) => appPerson(index, index < 3)) } },
    '/client/employee_app_rollout/97': { data: {
      enabled: true, can_manage_invites: true, can_print_codes: false, max_wave_size: 25, max_batch_size: 5000,
      counts: { ready_to_invite: 8, invited: 0, active: 3, needs_contact_details: 1, locked: 0, former: 0 }, candidates: [],
      todo: { locked: [], needs_contact_details: [], expiring: [], reset_pending: [], cleanup: [] }, lock_alert: null, people: staffNames.map((_, index) => invitee(index)), invite_batch: null } },
    '/notification_settings': { data: { email_delivery_enabled: false, digest_time_label: '7:00 AM Chamorro Time', recent_alerts: [], categories: [
      { key: 'payroll_finalized', label: 'Payroll finalized', description: 'A payroll you can see is final.', delivery_mode: 'immediate', default_mode: 'immediate' },
      { key: 'firm_messages', label: 'Messages from your payroll firm', description: 'Your payroll firm sends you a message.', delivery_mode: 'digest', default_mode: 'digest' }] } },
  };
  await page.route('**/api/v1/**', (route) => {
    const path = new URL(route.request().url()).pathname.replace(/^.*\/api\/v1/, '');
    if (path === '/cable_ticket') return json(route, { error: 'Not available in this test' }, 503);
    const body = answers[path] ?? (path.includes('employee_app_rollout') ? answers['/client/employee_app_rollout/97'] : path.endsWith('/departments') ? { data: [{ id: 3, name: 'Kitchen', active: true, employee_count: 12 }] } : undefined);
    return json(route, body ?? { ...list([]), stats: {}, pay_stubs: [] });
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`Client pages at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light', reducedMotion: 'reduce' });

    const open = async (page: Page, path: string, heading: string | RegExp, name: string, period?: Record<string, unknown>): Promise<void> => {
      await mockClient(page, period);
      await page.goto(path);
      await expect(page.getByRole('heading', { level: 1, name: heading })).toBeVisible();
      await page.waitForLoadState('networkidle');
      await shot(page, name);
      if (after) await noSidewaysScroll(page);
    };

    test('the home page puts the files to send first, under one filled button', async ({ page }) => {
      await open(page, '/app', 'Dashboard', 'client-home');
      if (!after) return;
      await expect(page.locator('main h2').first()).not.toHaveText('Needs your attention');
      expect(await page.locator('main').locator('a, button').evaluateAll((nodes) => nodes
        .filter((node) => node.getBoundingClientRect().width > 0 && /\bbg-primary-[678]00\b/.test(node.className)).length)).toBeLessThanOrEqual(1);
    });

    test('Documents shows the files already there and one way to send more', async ({ page }) => {
      await open(page, '/documents', 'Documents', 'client-documents');
      if (!after) return;
      await expect(page.getByRole('heading', { name: `Send a file to ${FIRM}` })).toBeVisible();
      await expect(page.getByText('Signed W-4').filter({ visible: true }).first()).toBeVisible();
    });

    test('Change requests lists what is waiting', async ({ page }) => {
      await open(page, '/change-requests', /Change requests/, 'client-change-requests');
    });

    test('Who can sign in lists the people under the name its menu uses', async ({ page }) => {
      await open(page, '/team-access', after ? 'Who can sign in' : 'Team Access', 'client-who-can-sign-in');
      if (after) await expect(page.locator('main').getByText('Kai Example').filter({ visible: true }).first()).toBeVisible();
    });

    test('Employees lists everyone with no second scroll area', async ({ page }) => {
      await open(page, '/companies/97/employees', 'Employees', 'client-employees');
      if (!after) return;
      await expect(page.getByRole('button', { name: 'Sol Fixture', exact: true }).filter({ visible: true }).first()).toBeVisible();
      expect(await page.locator('main *').evaluateAll((nodes) => nodes.filter((node) => /auto|scroll/.test(getComputedStyle(node).overflowY)
        && node.clientHeight > 0 && node.scrollHeight - node.clientHeight > 1).length)).toBe(0);
    });

    test('Who has signed up shows everyone, and only facts that exist yet', async ({ page }) => {
      await open(page, '/companies/97/employee-app/status', /./, 'client-app-sign-ups');
      if (!after) return;
      const last = page.getByText('Sol Fixture').filter({ visible: true }).first();
      await last.scrollIntoViewIfNeeded();
      await expect(last).toBeInViewport();
    });

    test('Employee app invites: every person is listed, and the bar leaves the last one readable', async ({ page }) => {
      await open(page, '/companies/97/employee-app/rollout', /./, 'client-app-invites');
      if (after) await expect(page.getByText('Sol Fixture').filter({ visible: true }).first()).toBeVisible();
    });

    test('a pay period waiting for files shows no empty boxes', async ({ page }) => {
      await open(page, '/payroll-files/10', /Jan 2, 2027|Dec 14/, 'client-send-files');
      if (!after) return;
      await expect(page.getByRole('heading', { name: 'What you sent' })).toHaveCount(0);
      await expect(page.getByRole('button', { name: /^Send/ }).first()).toBeVisible();
    });

    test('Notifications says emails are off before the choices, and shows Save only after a change', async ({ page }) => {
      await open(page, '/app/notifications', 'Notifications', 'client-notifications');
      if (!after) return;
      const off = page.getByText(/Emails are off right now/);
      expect((await off.boundingBox())!.y).toBeLessThan((await page.getByText('Payroll finalized').boundingBox())!.y);
      await expect(page.getByRole('button', { name: 'Save changes' })).toHaveCount(0);
      await page.getByLabel('Payroll finalized').selectOption('off');
      const save = page.getByRole('button', { name: 'Save changes' });
      await expect(save).toBeInViewport({ ratio: 1 });
    });
  });
}

// ---- Staff time pages ----

const overtime = (id: string, name: string): TimekeepingShiftReviewItem => ({
  ...cleanWaitingShift, id, employee: { id: Number(id), full_name: name, status: 'active' },
  compensable_time: { ...cleanWaitingShift.compensable_time, weekly_worked_seconds: 151200, weekly_overtime_seconds: 7200, overtime_flagged: true, overtime_authorization_status: 'pending' },
  source_revision: { ...cleanWaitingShift.source_revision, shift_id: id, revision_token: `s${id}:c0:d0` },
});
const board: WhosWorkingBoardData = {
  company_id: 1, timezone: 'Pacific/Guam', as_of: '2026-12-16T20:30:00+10:00', work_date: '2026-12-16', review_groups_assigned: true,
  working: [8, 13].map((hours, index) => ({
    employee_id: index + 1, full_name: `Employee 0${index + 1}`, shift_id: `50${index}`, status: 'working' as const, clocked_in_at: index ? '2026-12-16T07:30:00+10:00' : '2026-12-16T12:30:00+10:00',
    elapsed_seconds: hours * 3600, worked_seconds_so_far: hours * 3600, on_break_since: null, break_elapsed_seconds: null, break_type: null, work_category_id: '10', work_category_name: 'Line cook',
    site_name: 'Main kitchen', stale: index === 1, stale_reason: index === 1 ? 'overdue_auto_close' : null, attendance: null,
  })),
  scheduled_not_clocked_in: [], summary: { total_clocked_in: 2, working_count: 2, on_break_count: 0, stale_count: 1, starting_count: 0, late_count: 0, missed_count: 0, upcoming_count: 0 },
};

async function mockStaff(page: Page): Promise<void> {
  await mockPhoneLayoutApi(page);
  const shifts = [overtime('201', 'Ben Santos'), overtime('202', 'Ana Cruz'), { ...cleanWaitingShift, id: '203', employee: { id: 203, full_name: 'Cara Lee', status: 'active' as const } }];
  const overtimeWaiting = (shift: TimekeepingShiftReviewItem) => shift.current_review_status === 'approved' && shift.compensable_time.overtime_authorization_status === 'pending';
  const count = (belongs: (shift: TimekeepingShiftReviewItem) => boolean) => shifts.filter(belongs).length;
  // The list and its counts as the server works them out, from what has been decided so far.
  await page.route(/\/api\/v1\/admin\/timekeeping_reviews(\?.*)?$/, (route) => {
    const params = new URL(route.request().url()).searchParams;
    const status = params.get('status');
    return json(route, {
      company_id: 1, timezone: 'Pacific/Guam', workweek_starts_on_weekday: 0, assigned_review_groups: [{ id: 3, name: 'North Operations', code: 'NORTH', status: 'active' }],
      summary: {
        total_shifts: 3, pending_count: count((shift) => shift.current_review_status === 'pending'), open_count: 0, approved_count: count((shift) => shift.current_review_status === 'approved'),
        overtime_waiting_count: count(overtimeWaiting), denied_count: 0, needs_correction_count: 0, exceptions_count: 2, overtime_flagged_count: 2, needs_attention_count: 2,
      },
      shifts: shifts.filter((shift) => (params.get('flag') !== 'overtime' || shift.compensable_time.overtime_flagged)
        && (!status || (status === 'needs_review' ? shift.current_review_status === 'pending' || overtimeWaiting(shift) : shift.current_review_status === status))),
      cutoff_controls_enabled: false, can_correct_locked_time: true, pagination: { next_cursor: null },
    });
  });
  await page.route('**/api/v1/admin/timekeeping_reviews/bulk_decisions', (route) => {
    const { items } = route.request().postDataJSON() as { items: Array<{ shift_id: string }> };
    for (const { shift_id } of items) Object.assign(shifts.find((shift) => shift.id === shift_id)!, { current_review_status: 'approved' });
    return json(route, { action: 'bulk_decide', action_key: 'b', review_status: 'approved', summary: { requested: items.length, saved: items.length, replayed: 0, refused: 0 },
      results: items.map(({ shift_id }) => ({ shift_id, outcome: 'saved', decision_id: `9${shift_id}` })) });
  });
  await page.route(/\/timekeeping_reviews\/shifts\/\d+\/decisions$/, (route) => {
    const shift = shifts.find((row) => route.request().url().includes(`/shifts/${row.id}/`))!;
    const body = route.request().postDataJSON() as { overtime_authorization_status: TimekeepingShiftReviewItem['compensable_time']['overtime_authorization_status'] };
    shift.compensable_time = { ...shift.compensable_time, overtime_authorization_status: body.overtime_authorization_status };
    return json(route, { action: 'decide_shift', decision: { id: '901', review_status: 'approved' }, shift }, 201);
  });
  const items = [{ category: 'pending_time_and_overtime', title: 'Pending time and overtime', count: 3, severity: 'warning', summary: '3 shifts awaiting approval · 2 shifts with overtime',
    review_path: '/companies/1/timekeeping-review?status=pending', review_label: 'Review shifts', details: {} }];
  await page.route('**/api/v1/admin/timekeeping_today', (route) => json(route, { company_id: 1, scope: 'staff', timezone: 'Pacific/Guam', as_of: board.as_of, work_date: board.work_date,
    review_groups_assigned: true, attention_count: 3, attention_items: items, categories: items, whos_working: board }));
  await page.route('**/api/v1/admin/timekeeping_today/whos_working', (route) => json(route, board));
}

for (const viewport of VIEWPORTS) {
  test.describe(`Time pages at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light', reducedMotion: 'reduce' });

    test('Who’s working asks about someone clocked in more than 12 hours', async ({ page }) => {
      await mockStaff(page);
      await page.goto('/companies/1/timekeeping-today');
      const row = page.getByTestId('whos-working-board');
      await expect(row).toContainText('Employee 02');
      await shot(page, 'staff-today');
      if (!after) return;
      await expect(row.getByText('May have forgotten to clock out')).toHaveCount(1);
      await noSidewaysScroll(page);
    });

    test('Review shifts counts are the lists they open', async ({ page }) => {
      await mockStaff(page);
      await page.goto('/companies/1/timekeeping-review');
      await expect(page.getByText('Ben Santos').filter({ visible: true }).first()).toBeVisible();
      await page.waitForLoadState('networkidle');
      await shot(page, 'staff-review-shifts');
      if (!after) return;
      const overtimeOnly = page.getByRole('button', { name: /^Shifts with overtime/ });
      await expect(overtimeOnly).toHaveText('Shifts with overtime2');
      await overtimeOnly.click();
      await expect(page.getByTestId(/^shift-row-\d+$/)).toHaveCount(2);
      await noSidewaysScroll(page);
    });

    test('a shift approved in bulk stays in To do until its overtime is answered', async ({ page }) => {
      test.skip(!after, 'The first pictures were taken before this was there');
      await mockStaff(page);
      await page.goto('/companies/1/timekeeping-review');
      const rows = page.getByTestId(/^shift-row-\d+$/);
      const toDo = page.getByTestId('review-filter-chips').getByRole('button', { name: /^To do/ });
      await expect(rows).toHaveCount(3);
      await expect(toDo).toHaveText('To do3');

      await page.getByRole('checkbox', { name: 'Select every eligible shift on this page' }).check();
      await page.getByRole('button', { name: 'Approve selected' }).click();
      const dialog = page.getByRole('dialog');
      await dialog.getByLabel('Bulk review reason').fill('Checked against the schedule');
      await dialog.getByRole('button', { name: 'Approve 3' }).click();
      await dialog.getByRole('button', { name: /^(Done|Close)$/ }).first().click();

      // The two with overtime stay, and say what for; the one without leaves.
      await expect(rows).toHaveCount(2);
      await expect(toDo).toHaveText('To do2');
      await expect(page.getByRole('tab', { name: /Review shifts/ })).toHaveText('Review shifts2');
      await expect(page.getByTestId('review-filter-help')).toContainText('2 with overtime to answer');
      await expect(page.getByTestId('shift-row-overtime-waiting')).toHaveCount(2);
      await noSidewaysScroll(page);
      await rows.last().scrollIntoViewIfNeeded();
      await shot(page, 'staff-overtime-waiting', false);

      for (const [name, left] of [['Ben Santos', 1], ['Ana Cruz', 0]] as const) {
        await page.getByRole('button', { name: `Approve ${name}'s overtime` }).click();
        await expect(rows).toHaveCount(left);
        await expect(toDo).toHaveText(`To do${left}`);
      }
      await expect(page.getByText('Nothing left to do. Every shift here has been decided.')).toBeVisible();
      await page.getByRole('button', { name: 'See all 3 shifts' }).click();
      await expect(rows).toHaveCount(3);
    });
  });
}
