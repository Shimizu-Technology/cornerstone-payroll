import { expect, test, type Locator, type Page } from '@playwright/test';
import { openPart } from './helpers/operating-profile';
import { mockPhoneLayoutApi } from './helpers/phone-layout-fixtures';
import type { CompanyModule } from '../src/services/module-switches';
import type { FinalPayRehearsal, SeparationPreview } from '../src/services/final-pay-rehearsals';
import type { TimekeepingPolicySettingsResponse, TimekeepingPolicyValues } from '../src/services/timekeeping-policy-settings';

// AP-8: staff turn on Final pay rehearsal for a real client, and the panel
// opens on a worker's page. Phone (390px) and desktop (1280px), every API call
// mocked with made-up people. A real client never sees demo wording.
//
// Run with CAPTURE_EVIDENCE=1 to write screenshots under
// docs/evidence/ap8-final-pay-rehearsal/.

const VIEWPORTS = [
  { width: 390, height: 844 },
  { width: 1280, height: 900 },
];
const EVIDENCE_DIR = '../docs/evidence/ap8-final-pay-rehearsal';
const KEY = 'timekeeping.final_pay_rehearsal';

const client = (finalPayRehearsalOn: boolean) => ({
  id: 1, name: 'Sample Client Co', active: true, demo: false, test_workspace: false, pay_frequency: 'biweekly', active_employees: 2, total_employees: 3,
  payroll_environment: 'live', phone_clock_on: true, cutoff_controls_on: true, clock_rules_on: true, final_pay_rehearsal_enabled: false,
  final_pay_rehearsal_on: finalPayRehearsalOn, timekeeping_used: true, workspace_can_write: true,
  client_capabilities: ['manage_client_configuration', 'manage_client_administration', 'manage_employee_status'],
});

const worker = {
  id: 31, company_id: 1, first_name: 'Ana', last_name: 'Sample', created_at: '2026-01-05T00:00:00Z', updated_at: '2026-12-11T00:00:00Z',
  employment_type: 'hourly', pay_rate: 20, status: 'terminated', pay_frequency: 'biweekly', filing_status: 'single', allowances: 0,
  additional_withholding: 0, w4_dependent_credit: 0, w4_form_version: 2025, w4_step2_multiple_jobs: false, w4_step4a_other_income: 0,
  w4_step4b_deductions: 0, hire_date: '2026-01-05', termination_date: '2026-12-11', retirement_rate: 0, roth_retirement_rate: 0,
  email: 'ana.sample@example.test',
};

const preview: SeparationPreview = {
  employee: { id: 31, name: 'Ana Sample', status: 'terminated', hire_date: '2026-01-05', termination_date: '2026-12-11' },
  separation_kind: 'discharge', effective_date: '2026-12-11', can_record_separation: false,
  earned_time: {
    through: '2026-12-11', day_count: 5, hours: '40.0', unpaid_day_count: 5, after_separation_day_count: 0, after_separation_dates: [],
    note: 'Time earned on or before the separation date is still reviewed and paid after separation. Time after it needs an authorized rehire.',
  },
  open_work: { open_shift_count: 0, open_break_count: 0 },
  pending_reviews: { shift_count: 0, work_dates: [] },
  access_revocation: {
    kiosk_credential: 'revoked', employee_app: 'none',
    note: 'Separating ends kiosk and employee app access; the employee app stays read-only for a short former-worker window.',
  },
  final_pay_deadline: {
    rule_key: 'discharge_next_business_day', citation: '22 GCA § 3201(a)',
    summary: 'Due immediately; delivered by the end of the next Guam business day at the latest.',
    deadline_on: '2026-12-14', deadline_at: '2026-12-14T13:59:59Z', basis: 'next_guam_business_day', ruleset_version: 'guam-22gca-3201-2026-12',
  },
  dispute_rule: { citation: '22 GCA § 3202', summary: 'Disputed wages: pay the conceded amount unconditionally and on time.' },
  rehearsal_only: true,
};

const rehearsal: FinalPayRehearsal = {
  id: 77, employee_id: 31, pay_period_id: 404, status: 'calculated', separation_kind: 'discharge', separated_on: '2026-12-11',
  last_worked_on: '2026-12-11', notice_given_at: null, rehearsal_only: true, disburses_money: false,
  deadline: {
    rule_key: 'discharge_next_business_day', citation: '22 GCA § 3201(a)', ruleset_version: 'guam-22gca-3201-2026-12',
    deadline_on: '2026-12-14', deadline_at: '2026-12-14T13:59:59Z',
  },
  calculation: {
    earned_gross_cents: 80_000, digest: 'a'.repeat(64),
    evidence: {
      days: [7, 8, 9, 10, 11].map((day) => ({ work_date: `2026-12-${String(day).padStart(2, '0')}`, regular_hours: '8.0', overtime_hours: '0.0', daily_time_record_id: 500 + day })),
      item: { id: 9, gross_pay_cents: 80_000, regular_hours: '40.0', overtime_hours: '0.0', pay_rate: '20.0' },
      refused_post_separation_dates: [],
    },
  },
  delivery: null, created_at: '2026-12-14T00:30:00Z',
  events: [{ id: 1, event_type: 'calculated', occurred_at: '2026-12-14T00:30:00Z', actor_id: 3, payload: { earned_gross_cents: 80_000 } }],
};

const period = {
  id: 404, company_id: 1, start_date: '2026-12-06', end_date: '2026-12-19', pay_date: '2026-12-14', status: 'calculated', cycle: 'regular',
  correction_status: null, run_purpose: 'final', parallel_run: false, includes_base_salary: false, includes_recurring_items: false,
};

const moduleRow = (extra: Partial<CompanyModule>): CompanyModule => ({
  key: KEY, label: 'Final pay rehearsal', on: false, latest_id: null, parent_label: 'Timekeeping cutoff notices & reminders', parent_on: true, required_checks: {},
  activation_blocker: null, missed_notifications: 0, history: [], ...extra,
});

const policyValues: TimekeepingPolicyValues = {
  rest_break_minutes: 15, long_break_pay_policy: 'paid_until_reviewed', long_meal_threshold_minutes: 90,
  long_rest_threshold_minutes: 30, stale_shift_hours: 14, stale_shift_post_schedule_hours: 3, unscheduled_long_shift_hours: 12,
  late_delivery_review_seconds: 120, meal_pay_reporting_mode: 'separate',
};

const policySettings: TimekeepingPolicySettingsResponse = {
  break_types: ['paid_rest', 'unpaid_meal'], settings: policyValues, defaults: policyValues,
  bounds: {
    long_meal_threshold_minutes: { min: 60, max: 180, unit: 'minutes' }, long_rest_threshold_minutes: { min: 20, max: 60, unit: 'minutes' },
    stale_shift_hours: { min: 13, max: 24, unit: 'hours' }, stale_shift_post_schedule_hours: { min: 1, max: 8, unit: 'hours' },
    unscheduled_long_shift_hours: { min: 8, max: 23, unit: 'hours' }, late_delivery_review_seconds: { min: 60, max: 600, unit: 'seconds' },
  },
  long_break_pay_policy_options: [{ value: 'paid_until_reviewed', available: true, unavailable_reason: null }],
  meal_pay_reporting_modes: ['separate', 'combined'], version: 1, persisted: false, updated_at: null, updated_by: null,
  kiosk_wording: {
    approved: false, approved_at: null, approved_by: null, approved_revision: null, note: null, revision: 'revision-6',
    required_for_switch_on: true, can_manage: true,
  },
};

async function capture(page: Page, name: string, width: number): Promise<void> {
  if (process.env.CAPTURE_EVIDENCE !== '1') return;
  await page.screenshot({ path: `${EVIDENCE_DIR}/${width}-${name}.png`, fullPage: false });
}

async function expectNoSidewaysScroll(page: Page): Promise<void> {
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
  expect(overflow).toBeLessThanOrEqual(0);
}

/** Scrolls the element just below the app's sticky header. */
async function scrollToTop(target: Locator): Promise<void> {
  await target.evaluate((node: HTMLElement) => {
    // The desktop header is two rows tall.
    node.style.scrollMarginTop = window.innerWidth < 1024 ? '88px' : '176px';
    node.scrollIntoView({ block: 'start' });
  });
}

/** Serves the client, worker and rehearsal; returns every rehearsal API path the page asked for. */
async function mockClient(page: Page, switchOn: boolean): Promise<string[]> {
  const rehearsalCalls: string[] = [];
  await mockPhoneLayoutApi(page);
  const json = (pattern: string | RegExp, body: unknown) => page.route(pattern, (route) => route.fulfill({ json: body }));
  await json('**/api/v1/admin/timekeeping_policy_settings*', policySettings);
  await json('**/api/v1/companies', { companies: [client(switchOn)], current_company_id: 1, can_switch_company: false, can_manage_clients: true });
  await json(/\/api\/v1\/(admin\/)?employees\/31(\?|$)/, { data: worker });
  await json(/\/api\/v1\/admin\/pay_periods(\?|$)/, { pay_periods: [period], meta: { total: 1 } });
  await page.route(/\/api\/v1\/admin\/employees\/31\/(final_pay_rehearsals|separation_preview)/, (route) => {
    const path = new URL(route.request().url()).pathname;
    rehearsalCalls.push(path);
    if (path.endsWith('/separation_preview')) return route.fulfill({ json: { separation_preview: preview } });
    if (path.endsWith('/final_pay_rehearsals')) return route.fulfill({ json: { final_pay_rehearsals: [rehearsal] } });
    return route.fulfill({ json: { final_pay_rehearsal: rehearsal } });
  });
  return rehearsalCalls;
}

for (const viewport of VIEWPORTS) {
  test.describe(`AP-8 Final pay rehearsal for a real client at ${viewport.width}px`, () => {
    test.beforeEach(async ({ page }) => {
      await page.setViewportSize(viewport);
    });

    test('staff turn the module switch on', async ({ page }) => {
      await mockClient(page, false);
      const writes: unknown[] = [];
      let row = moduleRow({});
      const phoneClock = moduleRow({ key: 'timekeeping.phone_clock', label: 'Phone clock', on: true, latest_id: 4, parent_label: null });
      const cutoffNotices = moduleRow({
        key: 'timekeeping.cutoff_controls', label: 'Timekeeping cutoff notices & reminders', on: true, latest_id: 5, parent_label: 'Phone clock',
      });
      await page.route('**/api/v1/admin/companies/1/operating_profile', (route) => route.fulfill({ json: {
        as_of: '2026-12-19', client_name: 'Sample Client Co', lock_version: 0, available_effective_dates: [],
        effective: { effective_on: '2026-12-19', options: {}, persisted: false }, history: [], catalog: [], editable_keys: [], locked_keys: [],
        offering_presets: {}, connected_source_active: false,
      } }));
      await page.route('**/api/v1/admin/companies/1/module_switches', (route) => {
        if (route.request().method() === 'PATCH') {
          const input = route.request().postDataJSON();
          writes.push({ key: input.key, on: input.on });
          row = moduleRow({ on: true, latest_id: 10, history: [{ id: 10, on: true, at: '2026-12-19T01:00:00Z', by: 'Example Administrator' }] });
        }
        return route.fulfill({ json: { guam_today: '2026-12-19', practice_copy: false, modules: [phoneClock, cutoffNotices, row] } });
      });

      await page.goto('/companies/1/operating-profile');
      await openPart(page, 'Modules');
      await expect(page.getByRole('heading', { name: 'Final pay rehearsal' })).toBeVisible();
      await page.getByRole('button', { name: 'Turn on Final pay rehearsal' }).click();
      await page.getByRole('button', { name: 'Confirm turn on' }).click();
      await expect(page.getByText('Final pay rehearsal turned on.')).toBeVisible();
      expect(writes).toEqual([{ key: KEY, on: true }]);
      await expect(page.getByText('Requires Timekeeping cutoff notices & reminders')).toBeVisible();
      await expectNoSidewaysScroll(page);
      // The toast repeats the saved message; let it leave before the picture.
      await expect(page.getByText('Completed', { exact: true })).toHaveCount(0, { timeout: 15_000 });
      await page.getByRole('heading', { name: 'Final pay rehearsal' }).evaluate((node) => node.scrollIntoView({ block: 'center' }));
      await capture(page, '01-module-switch-on', viewport.width);
    });

    test('the panel opens on a worker with no demo wording', async ({ page }) => {
      await mockClient(page, true);
      await page.goto('/companies/1/employees/31/overview');
      const note = page.getByRole('note').filter({ hasText: 'Rehearsal only — does not move money' });
      await expect(note).toContainText('for this client. It never changes payroll, disburses wages');
      const panel = page.locator('[aria-labelledby]').filter({ has: note }).last();
      await expect(panel).toContainText('Separation preview & final-pay rehearsal');
      expect(await panel.innerText()).not.toMatch(/demo/i);
      await scrollToTop(panel);
      await expectNoSidewaysScroll(page);
      await capture(page, '02-panel-notice', viewport.width);

      await page.getByRole('button', { name: 'Run separation preview' }).click();
      await expect(page.getByText('Hours only · rehearsal')).toBeVisible();
      await scrollToTop(page.getByTestId('separation-preview-result'));
      await expectNoSidewaysScroll(page);
      await capture(page, '03-separation-preview', viewport.width);

      const detail = page.getByTestId('selected-rehearsal-detail');
      await expect(detail).toContainText('Rehearsal only · Does not move money');
      await scrollToTop(detail);
      await expectNoSidewaysScroll(page);
      await capture(page, '04-rehearsal-detail', viewport.width);
    });

    test('with the switch off the worker page shows no panel and asks for nothing', async ({ page }) => {
      const calls = await mockClient(page, false);
      await page.goto('/companies/1/employees/31/overview');
      await expect(page.getByRole('heading', { name: /Ana Sample/ }).first()).toBeVisible();
      await page.waitForLoadState('networkidle');
      await expect(page.getByText('Separation preview & final-pay rehearsal')).toHaveCount(0);
      expect(calls).toEqual([]);
    });
  });
}
