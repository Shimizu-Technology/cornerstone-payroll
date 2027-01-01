import { mkdirSync } from 'node:fs';
import { expect, test, type Page } from '@playwright/test';
import type { WorkProfileReviewList, WorkProfileReviewRow } from '../src/services/work-profile-reviews';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';

// The bulk work profiles page: who needs a confirmed profile first, editable
// fields, select-all, and stacked cards on a phone. Every API call is mocked
// with made-up "Employee 01"-style workers.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under evidence/work-profiles-bulk/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../evidence/work-profiles-bulk';
const SCHEDULE = { sunday: 0, monday: 8, tuesday: 8, wednesday: 8, thursday: 8, friday: 8, saturday: 0 };

const json = (body: unknown) => ({ contentType: 'application/json', body: JSON.stringify(body) });

const hourly = (id: number, over: Partial<WorkProfileReviewRow> = {}): WorkProfileReviewRow => ({
  employee_id: id, name: `Employee ${String(id).padStart(2, '0')}`, job_title: 'Line cook', department_name: 'Kitchen',
  employment_type: 'hourly', salary_type: null, pay_rate: '16.75', pay_frequency: 'biweekly', hire_date: '2026-02-02',
  status: 'suggested', status_reason: 'No work profile yet.', fixable: true, mode: 'replace', profile_id: null, current_profile: null, earliest_effective_on: '2026-02-02',
  suggested_effective_on: '2026-12-13',
  suggestion: {
    effective_on: '2026-12-13', pay_basis: 'hourly', overtime_status: 'nonexempt', daily_schedule: {},
    timekeeping_mode: 'manual', source: 'operator_confirmed',
  },
  ...over,
});

const salaried = (id: number, over: Partial<WorkProfileReviewRow> = {}): WorkProfileReviewRow => hourly(id, {
  job_title: 'Office manager', department_name: 'Office', employment_type: 'salary', salary_type: 'annual', pay_rate: '52000',
  earliest_effective_on: '2026-01-05',
  suggestion: {
    effective_on: '2026-12-13', pay_basis: 'salary', overtime_status: 'needs_review', standard_weekly_hours: 40,
    salary_covers_weekly_hours: 40, daily_schedule: SCHEDULE, timekeeping_mode: 'schedule_with_exceptions', source: 'operator_confirmed',
  },
  ...over,
});

const list: WorkProfileReviewList = {
  can_confirm: true, max_rows: 200, open_period_start: '2026-12-16', coverage_start: '2026-12-13',
  counts: { needs_confirmation: 1, suggested: 4, confirmed: 1 },
  rows: [
    salaried(1, { status: 'needs_confirmation', status_reason: 'Overtime status still needs review.' }),
    hourly(2),
    hourly(3, { job_title: 'Server', department_name: 'Front of house', pay_rate: '15.00' }),
    salaried(4, { job_title: 'Kitchen manager', department_name: 'Kitchen', pay_rate: '61000' }),
    hourly(5, { job_title: 'Dishwasher' }),
    hourly(6, {
      status: 'confirmed', status_reason: null, suggestion: null, fixable: false,
      current_profile: {
        id: 60, employee_id: 6, company_id: 1, effective_on: '2025-08-04', pay_basis: 'hourly', overtime_status: 'nonexempt',
        daily_schedule: {}, timekeeping_mode: 'manual', source: 'operator_confirmed', confirmation_status: 'confirmed',
      },
    }),
  ],
};

async function capture(page: Page, name: string, width: number, fullPage = false): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  mkdirSync(EVIDENCE_DIR, { recursive: true });
  await page.waitForTimeout(400);
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage });
}

for (const viewport of VIEWPORTS) {
  test.describe(`at ${viewport.width}x${viewport.height}`, () => {
    test.use({ viewport });

    test('work profiles lists who needs a profile first and confirms the selected workers', async ({ page }) => {
      await mockPhoneLayoutApi(page);
      let confirmed: unknown = null;
      await page.route('**/api/v1/admin/employee_work_profile_reviews', (route) => route.fulfill(json({ data: list })));
      await page.route('**/api/v1/admin/employee_work_profile_reviews/confirm', async (route) => {
        confirmed = route.request().postDataJSON();
        await route.fulfill(json({ data: { confirmed: [] } }));
      });

      await page.goto('/companies/1/employees/work-profiles');
      await expect(page.getByRole('heading', { name: 'Work profiles' })).toBeVisible();
      await expect(page.getByTestId('work-profile-row')).toHaveCount(5);
      expect(await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth)).toBeLessThanOrEqual(0);
      await capture(page, 'work-profiles', viewport.width);
      // An hourly row: always eligible for overtime, no exempt choice or salary fields.
      const hourlyRow = page.getByTestId('work-profile-row').filter({ hasText: 'Employee 02' });
      await expect(hourlyRow.getByText('Eligible for overtime')).toBeVisible();
      await expect(hourlyRow.locator('select', { hasText: 'Exempt from overtime' })).toHaveCount(0);
      await hourlyRow.scrollIntoViewIfNeeded();
      if (process.env.CAPTURE_EVIDENCE === '1') {
        mkdirSync(EVIDENCE_DIR, { recursive: true });
        await hourlyRow.screenshot({ path: `${EVIDENCE_DIR}/${viewport.width}-work-profiles-hourly-row.png` });
      }

      await page.getByRole('checkbox', { name: /Select all shown/ }).check();
      const first = page.getByTestId('work-profile-row').filter({ hasText: 'Employee 01' });
      await first.getByLabel('Overtime status for Employee 01').selectOption('exempt');
      await first.getByLabel('Exemption category').selectOption('administrative');
      await first.getByLabel('Basis for exemption').fill('Owner confirmed the administrative duties test in writing.');
      await capture(page, 'work-profiles-editing', viewport.width, true);


      const confirm = page.getByRole('button', { name: /Confirm selected \(5\)/ });
      await expect(confirm).toBeDisabled();
      const fourth = page.getByTestId('work-profile-row').filter({ hasText: 'Employee 04' });
      await fourth.getByLabel('Overtime status for Employee 04').selectOption('nonexempt');
      await fourth.getByLabel('Basis or confirmation source').fill('Offer letter says the salary covers 40 straight-time hours.');
      await expect(confirm).toBeEnabled();
      await confirm.click();
      await capture(page, 'work-profiles-confirm', viewport.width);
      await page.getByRole('dialog').getByRole('button', { name: 'Confirm 5' }).click();
      await expect.poll(() => (confirmed as { rows?: unknown[] } | null)?.rows?.length).toBe(5);
    });
  });
}

// The single-worker panel on the employee page: an hourly profile that
// still needs review says so, and an hourly schedule has no required mark
// or hours-mismatch badge.
const PANEL_PROFILE = {
  id: 70, employee_id: 31, company_id: 1, effective_on: '2026-02-02', pay_basis: 'hourly', overtime_status: 'needs_review',
  standard_weekly_hours: 30, daily_schedule: { monday: 8 }, timekeeping_mode: 'schedule_with_exceptions',
  source: 'production_migration', confirmation_status: 'confirmed',
};

async function mockEmployeePage(page: Page): Promise<void> {
  const employee = {
    id: 31, company_id: 1, first_name: 'Employee', last_name: '07', full_name: 'Employee 07',
    employment_type: 'hourly', pay_rate: 16.75, status: 'active', pay_frequency: 'biweekly', filing_status: 'single',
    allowances: 0, additional_withholding: 0, w4_dependent_credit: 0, w4_form_version: 2025, w4_step2_multiple_jobs: false,
    w4_step4a_other_income: 0, w4_step4b_deductions: 0, hire_date: '2026-02-02', retirement_rate: 0, roth_retirement_rate: 0,
    current_work_profile: PANEL_PROFILE,
  };
  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;
    let body: unknown = { data: [], meta: { total_pages: 1 } };
    if (path.endsWith('/auth/me')) body = { user: { id: 1, email: 'review@example.test', name: 'Review Admin', role: 'admin', organization_id: 1, company_id: 1, assigned_company_ids: [1] } };
    else if (path.endsWith('/companies')) body = { companies: [{ id: 1, name: 'Synthetic Client', active: true, payroll_environment: 'live', pay_frequency: 'biweekly', client_capabilities: ['manage_client_configuration'] }], can_manage_clients: true, can_switch_company: false, current_company_id: 1 };
    else if (path.endsWith('/employees/31')) body = { data: employee };
    else if (path.endsWith('/admin/payroll_fields')) body = { payroll_fields: [] };
    else if (path.endsWith('/employee_payroll_fields') || path.endsWith('/payroll_fields')) body = { employee_payroll_fields: [] };
    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

for (const viewport of VIEWPORTS) {
  test.describe(`follow-ups at ${viewport.width}x${viewport.height}`, () => {
    test.use({ viewport });

    test('the employee panel shows an hourly needs-review profile as needing review', async ({ page }) => {
      await mockEmployeePage(page);
      await page.goto('/companies/1/employees/31/edit');
      const panel = page.locator('div.rounded-2xl', { hasText: 'Confirmation' }).last();
      await expect(page.getByText('Overtime status needs review')).toBeVisible();
      await expect(page.getByText('Hourly · overtime eligible')).toHaveCount(0);
      await expect(panel.getByText('Needs review', { exact: true })).toBeVisible();
      await panel.scrollIntoViewIfNeeded();
      await capture(page, 'panel-needs-review', viewport.width);

      await page.getByRole('button', { name: 'Change profile' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByText(/Normal daily schedule/)).toContainText('(optional)');
      await expect(dialog.getByTestId('schedule-total')).toHaveCount(0);
      await dialog.getByText(/Normal daily schedule/).scrollIntoViewIfNeeded();
      await capture(page, 'panel-hourly-schedule', viewport.width);
    });

    test('the employee panel confirms a profile in place, keeping its start date', async ({ page }) => {
      await mockEmployeePage(page);
      let confirmed: unknown = null;
      await page.route('**/api/v1/admin/employees/31/work_profiles/70/confirm', async (route) => {
        confirmed = route.request().postDataJSON();
        // The full saved profile, as the endpoint returns it.
        await route.fulfill(json({ data: { ...PANEL_PROFILE, overtime_status: 'nonexempt', confirmation_status: 'confirmed', confirmed_at: '2026-12-24T00:00:00Z' } }));
      });
      await page.goto('/companies/1/employees/31/edit');
      await page.getByRole('button', { name: 'Confirm this profile' }).click();
      const dialog = page.getByRole('dialog');
      await expect(dialog.getByRole('heading', { name: 'Confirm this work profile' })).toBeVisible();
      await expect(dialog.getByTestId('in-place-effective-date')).toContainText('(kept)');
      await capture(page, 'panel-confirm-in-place', viewport.width);
      await dialog.getByRole('button', { name: 'Confirm profile' }).click();
      await expect.poll(() => (confirmed as { work_profile?: { overtime_status?: string } } | null)?.work_profile?.overtime_status).toBe('nonexempt');
      await expect(dialog).toBeHidden();
      await expect(page.getByText('Confirmed', { exact: true })).toBeVisible();
      await expect(page.getByText('Hourly · overtime eligible')).toBeVisible();
    });

    test('a copied profile is confirmed in place on the Work profiles page', async ({ page }) => {
      await mockPhoneLayoutApi(page);
      const copy = hourly(8, {
        status: 'needs_confirmation', mode: 'confirm_existing', profile_id: 80,
        status_reason: 'This profile was set up but never confirmed. Confirm this profile to keep its start date of Dec 27, 2026.',
        earliest_effective_on: '2026-12-27', suggested_effective_on: '2026-12-27',
        current_profile: {
          id: 80, employee_id: 8, company_id: 1, effective_on: '2026-12-27', pay_basis: 'hourly', overtime_status: 'nonexempt',
          daily_schedule: {}, timekeeping_mode: 'manual', source: 'production_migration', confirmation_status: 'needs_confirmation',
        },
        suggestion: {
          effective_on: '2026-12-27', pay_basis: 'hourly', overtime_status: 'nonexempt', daily_schedule: {},
          timekeeping_mode: 'manual', source: 'production_migration',
        },
      });
      let confirmed: unknown = null;
      await page.route('**/api/v1/admin/employee_work_profile_reviews', (route) => route.fulfill(json({
        data: { ...list, open_period_start: null, coverage_start: '2026-12-27', counts: { needs_confirmation: 1 }, rows: [copy] },
      })));
      await page.route('**/api/v1/admin/employee_work_profile_reviews/confirm', async (route) => {
        confirmed = route.request().postDataJSON();
        await route.fulfill(json({ data: { confirmed: [] } }));
      });
      await page.goto('/companies/1/employees/work-profiles');
      const row = page.getByTestId('work-profile-row').filter({ hasText: 'Employee 08' });
      await row.getByRole('checkbox', { name: /^Select / }).check();
      await expect(row.getByTestId('confirm-in-place-note')).toContainText('keeps its start date');
      await row.getByTestId('confirm-in-place-note').evaluate((element) => element.scrollIntoView({ block: 'center' }));
      await capture(page, 'work-profiles-confirm-in-place', viewport.width);
      await page.getByRole('button', { name: /Confirm selected \(1\)/ }).click();
      await expect(page.getByRole('dialog')).toContainText('confirmed as it stands, keeping its start date');
      await capture(page, 'work-profiles-confirm-in-place-dialog', viewport.width);
      await page.getByRole('dialog').getByRole('button', { name: 'Confirm 1' }).click();
      await expect.poll(() => (confirmed as { rows?: { mode?: string }[] } | null)?.rows?.[0]?.mode).toBe('confirm_existing');
    });

    test('the back-date warning says "this workweek" when no pay period is open', async ({ page }) => {
      await mockPhoneLayoutApi(page);
      await page.route('**/api/v1/admin/employee_work_profile_reviews', (route) => route.fulfill(json({
        data: { ...list, open_period_start: null, coverage_start: '2026-12-20' },
      })));
      await page.goto('/companies/1/employees/work-profiles');
      const row = page.getByTestId('work-profile-row').filter({ hasText: 'Employee 02' });
      await row.getByRole('checkbox', { name: /^Select / }).check();
      await row.getByLabel('Start date for Employee 02').fill('2026-12-14');
      await expect(row.getByTestId('backdate-warning')).toContainText('before this workweek');
      // Centre the warning so the sticky selection bar doesn't cover it.
      await row.getByTestId('backdate-warning').evaluate((element) => element.scrollIntoView({ block: 'center' }));
      await capture(page, 'work-profiles-no-open-period', viewport.width);
    });
  });
}

