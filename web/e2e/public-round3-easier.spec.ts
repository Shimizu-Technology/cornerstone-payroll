import { expect, test, type Page, type Route } from '@playwright/test';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// What the third round of non-technical testers still got stuck on, at 390 and
// 1280 px, every API call mocked with a made-up firm, restaurant and people.
//
// Set CAPTURE_EVIDENCE=1 to write screenshots to evidence/round3-easier/
// (CAPTURE_PREFIX=before- with this spec run against main's screens, which
// only takes the pictures).
const EVIDENCE_DIR = process.env.EVIDENCE_DIR ?? '../evidence/round3-easier';
const PREFIX = process.env.CAPTURE_PREFIX ?? 'after-';
const after = PREFIX !== 'before-';
const VIEWPORTS = [{ width: 390, height: 844 }, { width: 1280, height: 800 }];
const FIRM = 'Tasa Bookkeeping';

async function shot(page: Page, name: string, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${PREFIX}${page.viewportSize()?.width}-${name}.png`, fullPage });
}
async function check(run: () => Promise<void>): Promise<void> {
  if (after) await run();
}
async function noSidewaysScroll(page: Page): Promise<void> {
  expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
}
function json(route: Route, body: unknown, status = 200): Promise<void> {
  return route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
}

const company = {
  id: 97, organization_id: 4, organization_name: FIRM, name: 'Harbor Finch Kitchen', active: true,
  active_employees: 2, total_employees: 2, pay_frequency: 'biweekly', payroll_intake_source_types: ['mosa_revel'],
  portal_payroll_files_enabled: true, historical_payroll_enabled: false, client_capabilities: [], client_management: true,
  payroll_environment: 'live', test_workspace: false, practice_portal: false, workspace_can_write: true, workspace_write_permissions: null,
};
const dates = { start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18' };
const recent = [90, 89, 88].map((id, index) => ({
  id, key: `native:${id}`, record_type: 'native', period_description: '', employee_count: 2, total_net: 1500, total_payroll_cost: '2200.00',
  source: 'cornerstone', run_purpose: 'regular', ...[dates,
    { start_date: '2026-11-16', end_date: '2026-11-29', pay_date: '2026-12-04' },
    { start_date: '2026-11-02', end_date: '2026-11-15', pay_date: '2026-11-20' }][index],
}));
const totals = {
  paycheck_count: 2, gross_pay: '2000.00', non_taxable_pay: '0.00', employee_taxes: '500.00', other_employee_deductions: '0.00',
  loan_repayments: '0.00', tips_paid_out: '0.00', net_pay: '1500.00', check_count: 2, check_disbursement_total: '1500.00',
  direct_deposit_count: 0, direct_deposit_disbursement_total: '0.00', non_disbursed_adjustment: '0.00', employer_taxes: '200.00',
  employer_contributions: '0.00', total_payroll_cost: '2200.00', no_pay_count: 0, reported_tips: '0.00', tips_in_checks: '0.00',
};
const item = (id: number, name: string) => ({
  id, employee_id: id, employee_name: name, employment_type: 'hourly', pay_rate: 15, total_hours: 70, hours_worked: 70, gross_pay: 1000,
  net_pay: 750, total_deductions: 250, taxes_total: '250.00', other_deductions: '0.0', reported_tips: '0.0', tips_paid_in_cash: '0.0',
  tips_in_check: '0.0', effective_check_date: '2026-12-18', pay_stub_available: true, payment_method: 'paper_check', check_state: null,
});
const payday = {
  id: 90, company_id: 97, ...dates, status: 'committed', run_purpose: 'regular', correction_status: null, client_payroll_approval_required: false,
  payroll_review: null, payroll_review_history: [], can_decide_payroll_review: false, totals, can_download_payroll: true,
  payroll_items: [item(1, 'Ken Sample'), item(2, 'Mia Example')],
};
const annualRow = {
  year: 2026, payroll_count: 24, paycheck_count: 48, employee_count: 2, cornerstone_payroll_count: 24, cornerstone_paycheck_count: 48,
  quickbooks_payroll_count: 0, quickbooks_paycheck_count: 0, quickbooks_record_count: 0, opening_summary_count: 0, adjustment_count: 0,
  excluded_unlinked_paycheck_count: 0, excluded_unlinked_gross_pay: 0, excluded_unlinked_net_pay: 0, hours: 3000, gross_pay: 48000, non_taxable_pay: 0,
  adjusted_gross: 48000, pretax_deductions: 0, employee_taxes: 12000, after_tax_deductions: 0, net_pay: 36000, employer_taxes: 4800, employer_contributions: 0, total_payroll_cost: 52800,
};
const openPeriod = {
  label: '', accepts_files: true, status_changed_at: null, schedule_note: '', thread_id: null, allowed_actions: ['submit', 'message'], drafts: [], history: [],
  pay_date_expected: false, client_payroll_status: 'preparing', ref: '10', id: 10, start_date: '2026-12-14', end_date: '2026-12-27', pay_date: '2027-01-02',
  opens_on: '2026-12-27', status: 'waiting_for_files', status_label: 'Waiting for files', client_state: 'waiting_for_files', open_for_files: true,
  current_revision: null, last_submitted_at: null, submissions: [], firm_schedule: {
    files_due_on: '2026-12-28', approval_due_on: '2026-12-30', pay_date: '2027-01-02', files_due_overridden: false, approval_due_overridden: false, warnings: [] },
  standing_changes: [{ kind: 'owner_pay', standing_change_id: 1, employee_id: 3, employee_name: 'Olive Owner' }],
};

interface ClientOptions { level?: 'manager' | 'viewer'; email?: { on: boolean; days_before_due: number | null }; slowTotals?: boolean }

async function mockClient(page: Page, { level = 'manager', email = { on: true, days_before_due: 1 }, slowTotals = false }: ClientOptions = {}): Promise<void> {
  await page.clock.setFixedTime(new Date('2026-12-28T02:00:00Z'));
  // Anything else the screens load answers empty. Registered first, so the routes below take precedence.
  await page.route('**/api/v1/**', route => json(route, { data: [], meta: { current_page: 1, total_pages: 0, total_count: 0, per_page: 25 }, stats: {} }));
  await page.route('**/api/v1/auth/me', route => json(route, { user: {
    id: 41, email: 'wren@harborfinch.example', name: 'Wren Example', role: 'client', client_access_level: level,
    organization_id: 4, organization_name: FIRM, company_id: 97, company_name: company.name, home_company_id: 97, assigned_company_ids: [97],
  } }));
  await page.route('**/api/v1/companies', route => json(route, {
    companies: [{ ...company, client_view_only: level === 'viewer' }], can_manage_clients: false, can_view_client_management: false, can_switch_company: false, billing_company_ids: [], current_company_id: 97,
  }));
  await page.route('**/api/v1/client/dashboard_summary**', route => json(route, { data: { enabled: false } }));
  await page.route('**/api/v1/client/reports/dashboard', route => json(route, { stats: {
    total_employees: 2, active_employees: 2, current_pay_period: null, recent_payrolls: recent,
    ytd_totals: { year: 2026, gross_pay: 48000, net_pay: 36000, total_payroll_cost: 52800, payroll_count: 24, imported_payroll_count: 0,
      imported_opening_summary_count: 0, withholding_tax: 0, social_security_tax: 0, medicare_tax: 0, retirement: 0 },
  } }));
  await page.route('**/api/v1/client/reports/annual_payroll_summary', async route => {
    // As slow as a real one: the totals fill in after the page has opened.
    if (slowTotals) await new Promise(resolve => setTimeout(resolve, 1200));
    await json(route, { current_year: 2026, report: { type: 'annual_payroll_summary',
      meta: { company_id: 97, company_name: company.name, generated_at: '2026-12-27T00:00:00Z', period_basis: 'pay_date' }, source_statement: '',
      years: [annualRow, { ...annualRow, year: 2025 }], totals: { ...annualRow, year: 0, year_count: 2 } } });
  });
  await page.route('**/api/v1/client/pay_periods?**', route => json(route, {
    pay_periods: recent.map(row => ({ ...row, status: 'committed', company_id: 97, includes_base_salary: true, includes_recurring_items: true,
      total_gross: 2000, source: { system: 'cornerstone', label: 'Cornerstone', detail: '', locked: false } })),
    meta: { current_page: 1, total_pages: 1, total_count: 3, per_page: 25, statuses: {}, sources: {}, years: [2026] }, open_period: null,
  }));
  await page.route(/\/api\/v1\/client\/pay_periods\/\d+$/, route => json(route, { pay_period: payday }));
  await page.route('**/api/v1/client/payroll_submission_periods', route => json(route, {
    data: [openPeriod], meta: { derives_from_schedule: true, files_due_email: email },
  }));
  await page.route('**/api/v1/client/payroll_submission_periods/10', route => json(route, { data: openPeriod }));
  await page.route('**/api/v1/client/payroll_submission_periods/90', route => json(route, { error: 'Pay period not found' }, 404));
  await page.route('**/api/v1/client/payroll_submission_periods/employees**', route => json(route, { data: [{ id: 3, name: 'Olive Owner' }] }));
  await page.route(/\/api\/v1\/client\/employees\/2$/, route => json(route, { data: {
    id: 2, company_id: 97, first_name: 'Mia', last_name: 'Example', status: 'active', employment_type: 'hourly', pay_rate: 15, pay_frequency: 'biweekly', last_paid_on: '2026-12-18',
  } }));
  await page.route('**/api/v1/client/pay_stubs/employee/2', route => json(route, { pay_stubs: [
    { id: 2, pay_period_id: 90, period_description: '', ...dates, net_pay: 750 },
  ] }));
  await page.route('**/api/v1/client/portal_threads**', route => json(route, { data: [], meta: { has_more: false, total_count: 0 } }));
}

async function find(page: Page, words: string): Promise<void> {
  await page.keyboard.press('Control+k');
  await page.getByRole('dialog').getByRole('textbox').fill(words);
}

for (const viewport of VIEWPORTS) {
  const phone = viewport.width < 1024;
  test.describe(`what round 3 testers got stuck on, at ${viewport.width}px`, () => {
    test.use({ viewport, timezoneId: 'Pacific/Guam', colorScheme: 'light' });

    test('Home labels take-home pay and shows each payday’s total cost beside it', async ({ page }) => {
      await mockClient(page);
      await page.goto('/app');
      const row = page.getByRole('button', { name: /Dec 18, 2026/ }).first();
      await row.scrollIntoViewIfNeeded();
      await check(async () => {
        await expect(row).toContainText(/Total cost\s*\$2,200\.00/);
        await expect(row).toContainText(/Take-home pay\s*\$1,500\.00/);
        await expect(page.getByText('Take-home pay is what your staff get after taxes and deductions.')).toBeVisible();
        await noSidewaysScroll(page);
      });
      await shot(page, 'home-recent-payrolls');
    });

    for (const level of ['manager', 'viewer'] as const) {
      test(`a past payday: a ${level} tells the firm what’s wrong, about one person`, async ({ page }) => {
        await mockClient(page, { level });
        await page.goto('/companies/97/pay-runs/90/overview');
        await expect(page.getByRole('heading', { name: 'Dec 18, 2026 payday' })).toBeVisible();
        if (level === 'manager') await shot(page, 'past-payday', true);
        if (!after) return;
        await expect(page.getByRole('button', { name: 'Something wrong with this payday?' })).toBeEnabled();
        await expect(page.getByText('Take-home pay is what each person gets after taxes and deductions.')).toBeVisible();
        if (phone) await page.locator('summary').filter({ hasText: 'Ken Sample' }).click();
        const about = page.getByRole('button', { name: "Something wrong with Ken Sample's pay?" }).filter({ visible: true });
        if (phone) expect((await about.boundingBox())!.height).toBeGreaterThanOrEqual(44);
        await noSidewaysScroll(page);
        await about.click();
        await expect(page).toHaveURL(/\/messages/);
        await expect(page.getByText("Something looks wrong with Ken Sample's pay on the Dec 18, 2026 payday")).toBeVisible();
        if (level === 'manager') await shot(page, 'payday-problem-message');
      });
    }

    test('Payroll files say whether this person is emailed before files are due, and search finds it', async ({ page }) => {
      await mockClient(page);
      await page.goto('/app');
      await expect(page.getByRole('button', { name: /Dec 18, 2026/ }).first()).toBeVisible();
      await find(page, 'reminder');
      await shot(page, 'search-reminder');
      if (after) await page.getByRole('button', { name: /^Do we get a reminder email\?/ }).click();
      else await page.goto('/payroll-files');
      await expect(page.getByRole('link', { name: /Payroll Dec 14/ })).toBeVisible();
      await check(async () => {
        await expect(page.getByTestId('files-reminder')).toContainText(`${FIRM} emails you the day before files are due, if they aren’t in yet.`);
        await noSidewaysScroll(page);
      });
      await shot(page, 'payroll-files-reminder');
      await check(async () => {
        await page.getByRole('button', { name: 'Ask to change this' }).click();
        await expect(page.getByText('You email me the day before our payroll files are due. Please change that to:')).toBeVisible();
      });
    });

    test('a view-only person is told who gets that email, and is offered no change', async ({ page }) => {
      test.skip(!after, 'New on this branch');
      await mockClient(page, { level: 'viewer', email: { on: false, days_before_due: null } });
      await page.goto('/payroll-files');
      await expect(page.getByTestId('files-reminder')).toHaveText('Reminder emails about files go only to people who can send them.');
    });

    test('pay that is the same every payday: the form and search say who sets it up', async ({ page }) => {
      await mockClient(page);
      await page.goto('/payroll-files/10');
      await page.getByLabel('Yes, add what changed').check();
      const add = page.getByRole('group', { name: 'Add something else' });
      await add.evaluate(node => node.scrollIntoView({ block: 'center' }));
      await check(async () => {
        const note = page.locator('[data-same-every-payday]');
        await expect(note).toContainText(`Same every payday? Ask ${FIRM} to set it up once.`);
        await expect(note).toContainText('Already set up: Olive Owner.');
        await noSidewaysScroll(page);
      });
      await shot(page, 'same-every-payday');
      if (!after) return;
      await page.goto('/app');
      await expect(page.getByRole('button', { name: /Dec 18, 2026/ }).first()).toBeVisible();
      await find(page, 'same every payday');
      await shot(page, 'search-same-every-payday');
      await page.keyboard.press('Enter');
      await expect(page).toHaveURL(/\/messages/);
      await expect(page.getByText('Please set this up so it repeats every payday.')).toBeVisible();
      // From Messages itself, with the last message thrown away.
      await page.goto('/app');
      await page.evaluate(() => sessionStorage.clear());
      await page.goto('/messages');
      await expect(page.getByRole('heading', { name: 'Portal Messages' })).toBeVisible();
      await expect(page.getByText('Please set this up so it repeats every payday.')).toHaveCount(0);
      await find(page, 'same every payday');
      await page.keyboard.press('Enter');
      await expect(page.getByText('Please set this up so it repeats every payday.')).toBeVisible();
    });

    test('searching W-2 lands on the W-2 card, in view, once the totals above it have loaded', async ({ page }) => {
      await mockClient(page, { slowTotals: true });
      await page.goto('/app');
      await expect(page.getByRole('button', { name: /Dec 18, 2026/ }).first()).toBeVisible();
      await find(page, 'W-2');
      await page.keyboard.press('Enter');
      const card = page.locator('#staff-w2s');
      await expect(card).toBeVisible();
      // The year's totals have arrived and taken their room above the card.
      await expect(page.getByText('$52,800.00').first()).toBeAttached();
      await page.waitForTimeout(400);
      await check(async () => {
        await expect(card).toBeFocused();
        await expect(card.getByRole('heading', { name: 'Your staff’s W-2s' })).toBeInViewport();
        expect((await card.boundingBox())!.y).toBeLessThan(viewport.height / 2);
      });
      await shot(page, 'w2-landing');
    });

    test('a worker’s page has their pay stubs', async ({ page }) => {
      await mockClient(page);
      await page.goto('/companies/97/employees/2/documents');
      await expect(page.getByRole('heading', { name: 'Mia Example' })).toBeVisible();
      await page.waitForTimeout(300);
      await shot(page, 'worker-documents');
      if (!after) return;
      await page.getByRole('link', { name: 'See Mia’s pay stubs' }).click();
      const stubs = page.getByRole('region', { name: 'Pay stubs' });
      await expect(stubs).toContainText('Nov 30 – Dec 13, 2026');
      await expect(stubs).toContainText('Take-home pay $750.00');
      await expect(stubs.getByRole('button', { name: 'View pay stub' })).toBeVisible();
      await noSidewaysScroll(page);
      await shot(page, 'worker-pay-stubs');
    });

    for (const canLock of [false, true]) {
      test(`staff searching "unlock" ${canLock ? 'with' : 'without'} time-lock rights`, async ({ page }) => {
        await page.clock.setFixedTime(new Date('2026-12-16T10:00:00+10:00'));
        await mockPhoneLayoutApi(page, false);
        await page.route('**/api/v1/auth/me', route => json(route, { user: {
          id: 3, email: 'accountant@example.test', name: 'Ada Accountant', role: 'accountant', client_access_level: null, organization_id: 1, organization_name: FIRM,
          company_id: 1, company_name: 'Demo Bakery Co', home_company_id: 1, assigned_company_ids: [1], capabilities: ['payroll_operations'],
        }, roles: { staff: true, client: false, employee_links_count: 0, tax_staff: false, tax_workspace_active: false } }));
        await page.route('**/api/v1/companies', route => json(route, {
          companies: [{ id: 1, name: 'Demo Bakery Co', active: true, pay_frequency: 'biweekly', active_employees: 2, total_employees: 3, payroll_environment: 'live',
            timekeeping_used: true, phone_clock_on: true, can_lock_time: canLock, client_capabilities: [] }],
          current_company_id: 1, can_switch_company: false, can_manage_clients: false,
        }));
        await page.route('**/api/v1/admin/timekeeping_cutoff', route => json(route, { enabled: false, can_manage: false, notice: null, cutoff: null }));
        await page.route('**/api/v1/admin/timekeeping_period_locks', route => json(route, { timezone: 'Pacific/Guam', can_lock: true, can_unlock: true, can_correct_locked_time: true,
          locks: [{ id: '15', starts_on: '2026-11-16', ends_on: '2026-11-30', status: 'locked', lock_reason: 'Pay run checked', locked_at: '2026-12-03T10:00:00+10:00',
            locked_by: 'Rina Firmstaff', locked_by_kind: 'cornerstone', unlock_reason: null, unlocked_at: null, unlocked_by: null, unlocked_by_kind: null }] }));
        await page.goto('/companies/1/employees');
        await expect(page.getByRole('heading', { level: 1 }).first()).toBeVisible();
        await find(page, canLock ? 'unlock' : 'locked');
        if (!canLock) {
          await check(() => expect(page.getByRole('dialog').getByText('Only people with time-lock rights can open locked hours. Ask an organization admin.')).toBeVisible());
          await shot(page, 'search-locked-hours');
          return;
        }
        await page.getByRole('dialog').getByRole('button', { name: /^Time lock/ }).click();
        await expect(page.getByRole('heading', { name: 'Locked dates' })).toBeVisible();
        await check(async () => {
          await expect(page.getByTestId('tk-locks-what-opens')).toContainText('Unlock opens those dates for all staff until they’re locked again.');
          await noSidewaysScroll(page);
        });
        await shot(page, 'time-lock', true);
      });
    }
  });
}

// Before approving, a client reads each person's take-home pay. It used to be
// the last column, cut off at 1280 px, in a box that showed 7 of 25 people.
const NAMES = ['Abel', 'Bea', 'Cora', 'Dion', 'Elle', 'Finn', 'Gail', 'Hank', 'Iris', 'Joel', 'Kira', 'Lars', 'Mina', 'Nico', 'Opal', 'Paul', 'Quin', 'Rosa', 'Seth', 'Tess', 'Uma', 'Vern', 'Wade', 'Xena', 'Zoe'];
const staffOf25 = (columns: 'usual' | 'every') => NAMES.map((name, index) => ({
  ...item(index + 1, index === 2 ? 'Cora Maria Example-Villanueva' : `${name} Example`),
  ...(index % 6 === 5 ? { employment_type: 'salary', salary_type: 'annual', pay_rate: 52000, total_hours: 0, hours_worked: 0 } : {}),
  payment_method: index % 2 ? 'direct_deposit' : 'paper_check', gross_pay: 2000, reported_tips: '600.00', taxes_total: '300.00', loan_payment: '50.00',
  total_deductions: 350, net_pay: 1650,
  ...(columns === 'every' ? { non_taxable_additions_total: '100.00', retirement_total: '100.00', insurance_payment: '100.00', tips_paid_in_cash: '100.00',
    other_deductions: '100.00', total_deductions: 750, net_pay: 1350 } : {}),
}));
const draftReview = {
  id: 91, revision: 1, status: 'pending', published_at: '2026-12-17T01:30:00Z', checksum_short: 'aaaaaaaaaaaa', acknowledgement: 'I approve this payroll.',
  changes_requested_at: null, changes_requested_by_name: null, change_request_note: null, approved_at: null, approved_by_name: null, approval_method: null, notification_status: 'sent',
};

for (const { state, columns } of [
  { state: 'to approve', columns: 'usual' }, { state: 'finished', columns: 'usual' },
  { state: 'to approve', columns: 'every' }, { state: 'finished', columns: 'every' },
] as const) {
  test(`a payroll ${state}, with ${columns === 'usual' ? 'the usual columns' : 'every column'}, shows all 25 people and their whole take-home pay at 1280px`, async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 800 });
    await mockClient(page);
    const finished = state === 'finished';
    await page.route(/\/api\/v1\/client\/pay_periods\/\d+$/, route => json(route, { pay_period: {
      ...payday, payroll_items: staffOf25(columns), pay_date: '2026-12-18',
      ...(finished ? {} : { status: 'approved', client_payroll_approval_required: true, can_decide_payroll_review: true, can_download_payroll: false,
        payroll_review: draftReview, payroll_review_history: [draftReview] }),
      ...(finished ? {} : { payroll_items: staffOf25(columns).map(row => ({ ...row, pay_stub_available: false })) }),
    } }));
    await page.goto('/companies/97/pay-runs/90/overview');
    const table = page.getByRole('table').filter({ has: page.getByRole('columnheader', { name: 'Take-home pay' }) });
    await expect(table.getByRole('row')).toHaveCount(26);
    await expect(page.getByRole('navigation', { name: 'Main menu' }).filter({ visible: true })).toBeVisible();
    // The page scrolls in its own box, so the picture needs a tall window to hold all 25.
    await page.setViewportSize({ width: 1280, height: 2900 });
    await shot(page, `payday-${finished ? 'finished' : 'to-approve'}-${columns}-columns`);
    await page.setViewportSize({ width: 1280, height: 800 });
    if (!after) return;

    const look = () => table.evaluate(node => {
      const box = node.parentElement!;
      const area = box.getBoundingClientRect();
      const at = [...node.querySelectorAll('thead th')].findIndex(cell => cell.textContent === 'Take-home pay');
      const hidden = [...node.querySelectorAll('tbody tr')].filter(row => {
        const range = document.createRange();
        range.selectNodeContents(row.children[at]);
        const text = range.getBoundingClientRect();
        const name = row.children[0].getBoundingClientRect();
        return text.width === 0 || text.left < name.right || text.right > area.right || text.bottom > area.bottom || name.left < area.left - 1;
      }).length;
      return { hidden, upAndDown: box.scrollHeight - box.clientHeight, sideways: box.scrollWidth - box.clientWidth };
    });
    const first = await look();
    expect(first.hidden).toBe(0);
    expect(first.upAndDown).toBeLessThanOrEqual(1);
    if (columns === 'usual') expect(first.sideways).toBe(0);

    // The page's own scroll reaches the last person.
    const last = table.getByRole('row', { name: /Zoe Example/ });
    await last.scrollIntoViewIfNeeded();
    await expect(last.getByRole('cell').first()).toBeInViewport({ ratio: 1 });
    expect(await last.evaluate(row => row.closest('table')!.parentElement!.scrollTop)).toBe(0);

    // Scrolled all the way across, the name and the amount are still the top thing on the screen, side by side.
    await table.evaluate(node => { node.parentElement!.scrollLeft = 9999; });
    expect((await look()).hidden).toBe(0);
    for (const [cell, text] of [[0, 'Zoe Example'], [1, columns === 'usual' ? '$1,650.00' : '$1,350.00']] as const) {
      expect(await last.evaluate((row, at) => {
        const range = document.createRange();
        range.selectNodeContents(at === 0 ? row.children[0].querySelector('p')! : row.children[at]);
        const box = range.getBoundingClientRect();
        return [box.left + 2, box.right - 2].map(x => document.elementFromPoint(x, box.top + box.height / 2)?.closest('td') === row.children[at]);
      }, cell)).toEqual([true, true]);
      await expect(last.getByRole('cell').nth(cell)).toContainText(text);
    }
    await noSidewaysScroll(page);
  });
}

// Round 3 testers said the side menu jumped. It didn't here: the list moves
// exactly as far as the wheel does, and following a link leaves it in place.
test('the side menu scrolls as far as the wheel and stays put, with every group open at 1280x800', async ({ page }) => {
  test.skip(!after, 'Measures only');
  await page.setViewportSize({ width: 1280, height: 800 });
  await mockPhoneLayoutApi(page, false);
  await page.goto('/companies/1/employees');
  const menu = page.getByRole('navigation', { name: 'Main menu' }).filter({ visible: true });
  await expect(menu).toBeVisible();
  for (let open = 0; open < 15; open += 1) {
    const closed = menu.locator('button[aria-expanded="false"]').first();
    if (!await closed.count()) break;
    await closed.evaluate(node => (node as HTMLElement).click());
  }
  // Longer than its box, or there is nothing to measure.
  expect(await menu.evaluate(node => node.scrollHeight - node.clientHeight)).toBeGreaterThan(500);
  await menu.evaluate(node => { node.scrollTop = 0; });
  const box = (await menu.boundingBox())!;
  await page.mouse.move(box.x + 60, box.y + 80);
  const place = (): Promise<number> => menu.evaluate(node => Math.round(node.scrollTop));
  for (let step = 1; step <= 5; step += 1) {
    await page.mouse.wheel(0, 100);
    await expect.poll(place).toBe(step * 100);
  }
  await page.waitForTimeout(300);
  expect(await place()).toBe(500);
});
