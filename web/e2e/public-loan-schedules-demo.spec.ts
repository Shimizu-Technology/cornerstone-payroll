import { captureReasonDialog, confirmTwice, reasonDialogViewports } from './reason-dialog';
import { expect, test, type Page } from '@playwright/test';
import type { EmployeeLoan, LoanRecalculationPayroll } from '../src/types';

// Synthetic demo script journey for scheduled loan deductions
// (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §10), wired to PR 2's real endpoints
// and payload shapes (§6.6). Neutral synthetic data only.
const companyId = 1;
const demoEmployees = [
  { id: 101, first_name: 'Employee', last_name: 'Alpha', status: 'active', employment_type: 'hourly', pay_rate: 25 },
  { id: 102, first_name: 'Employee', last_name: 'Beta', status: 'active', employment_type: 'hourly', pay_rate: 25 },
  { id: 103, first_name: 'Employee', last_name: 'Control', status: 'active', employment_type: 'hourly', pay_rate: 25 },
  { id: 104, first_name: 'Employee', last_name: 'Delta', status: 'active', employment_type: 'hourly', pay_rate: 25 },
];

// Long card labels must wrap inside a 375px phone screen, not run off it.
async function expectWrapsOnPhone(page: Page, button: ReturnType<Page['getByRole']>) {
  await page.setViewportSize({ width: 375, height: 800 });
  await expect(button).toBeVisible();
  // Polled: the card can re-render after a refetch, and a detached node reads
  // empty computed styles, so measure again until the live button settles.
  await expect
    .poll(() =>
      button.evaluate((el) => {
        const box = el.getBoundingClientRect();
        return {
          wrapMode: getComputedStyle(el).getPropertyValue('text-wrap-mode'),
          fitsWidth: el.scrollWidth - el.clientWidth <= 0,
          onScreen: box.left >= 0 && box.right <= document.documentElement.clientWidth,
        };
      }),
    )
    .toEqual({ wrapMode: 'wrap', fitsWidth: true, onScreen: true });
  await page.setViewportSize({ width: 1280, height: 900 });
}

async function installBaseRoutes(
  page: Page,
  handlers: {
    getLoans?: () => unknown;
    onCreateLoan?: (body: Record<string, unknown>) => unknown;
    getLoanDetail?: (id: number) => unknown;
    getLoanSchedule?: (id: number) => unknown;
    onWaiveCarry?: (id: number, body: Record<string, unknown>) => unknown;
    getPayPeriod?: (id: number) => unknown;
    getPayPeriodLoanSchedule?: (id: number) => unknown;
    getFieldInputs?: (id: number) => unknown;
    onCreateDecision?: (id: number, body: Record<string, unknown>) => unknown;
    onCreatePayPeriod?: (body: Record<string, unknown>) => unknown;
  },
) {
  await page.route('**/api/v1/**', async (route) => {
    const request = route.request();
    const path = new URL(request.url()).pathname.replace(/^.*\/api\/v1/, '');
    const method = request.method();

    if (path.endsWith('/comparison')) {
      await route.fulfill({ status: 404, json: { error: 'No prior period in demo fixture' } });
      return;
    }
    if (path.endsWith('/cable_ticket')) {
      await route.fulfill({ status: 403, json: { error: 'Live updates disabled in demo fixture' } });
      return;
    }

    let body: unknown = { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } };
    if (path.endsWith('/auth/me')) {
      body = {
        user: {
          id: 1,
          name: 'Demo Admin',
          email: 'admin@example.test',
          role: 'admin',
          company_id: companyId,
          organization_id: 1,
          organization_name: 'Synthetic Payroll Office',
          assigned_company_ids: [companyId],
          capabilities: ['payroll_operations', 'manage_loan_schedule_exceptions'],
          company_capabilities: { [companyId]: ['payroll_operations', 'manage_loan_schedule_exceptions'] },
        },
      };
    } else if (path.endsWith('/companies')) {
      body = {
        companies: [{ id: companyId, name: 'Synthetic Demo Co', pay_frequency: 'semimonthly', active: true, payroll_environment: 'demo' }],
        current_company_id: companyId,
        can_switch_company: false,
      };
    } else if (path === `/admin/companies/${companyId}`) {
      body = { company: { id: companyId, name: 'Synthetic Demo Co', pay_frequency: 'semimonthly', payroll_environment: 'demo' } };
    } else if (path === '/admin/employees') {
      body = { data: demoEmployees, meta: { current_page: 1, total_pages: 1, total_count: demoEmployees.length } };
    } else if (path === '/admin/employee_loans' && method === 'GET' && handlers.getLoans) {
      body = handlers.getLoans();
    } else if (path === '/admin/employee_loans' && method === 'POST' && handlers.onCreateLoan) {
      body = handlers.onCreateLoan(request.postDataJSON());
    } else if (/^\/admin\/employee_loans\/(\d+)$/.test(path) && method === 'GET' && handlers.getLoanDetail) {
      const id = Number(path.split('/').pop());
      body = handlers.getLoanDetail(id);
    } else if (/^\/admin\/employee_loans\/(\d+)\/loan_schedule$/.test(path) && method === 'GET' && handlers.getLoanSchedule) {
      const id = Number(path.split('/')[3]);
      body = handlers.getLoanSchedule(id);
    } else if (/^\/admin\/employee_loans\/(\d+)\/waive_scheduled_carry$/.test(path) && method === 'POST' && handlers.onWaiveCarry) {
      const id = Number(path.split('/')[3]);
      body = handlers.onWaiveCarry(id, request.postDataJSON());
    } else if (path === '/admin/pay_periods' && method === 'POST' && handlers.onCreatePayPeriod) {
      body = handlers.onCreatePayPeriod(request.postDataJSON());
    } else if (/^\/admin\/pay_periods\/(\d+)$/.test(path) && method === 'GET' && handlers.getPayPeriod) {
      const id = Number(path.split('/').pop());
      body = { pay_period: handlers.getPayPeriod(id) };
    } else if (/^\/admin\/pay_periods\/(\d+)\/loan_schedule$/.test(path) && method === 'GET' && handlers.getPayPeriodLoanSchedule) {
      const id = Number(path.split('/')[3]);
      body = { loan_schedule: handlers.getPayPeriodLoanSchedule(id) };
    } else if (/^\/admin\/pay_periods\/(\d+)\/payroll_field_inputs$/.test(path) && method === 'GET' && handlers.getFieldInputs) {
      const id = Number(path.split('/')[3]);
      body = { payroll_field_inputs: handlers.getFieldInputs(id) };
    } else if (/^\/admin\/pay_periods\/(\d+)\/loan_schedule\/decisions$/.test(path) && method === 'POST' && handlers.onCreateDecision) {
      const id = Number(path.split('/')[3]);
      body = handlers.onCreateDecision(id, request.postDataJSON());
    } else if (path.endsWith('/checks')) {
      body = { checks: [], meta: { total: 0 } };
    } else if (path.endsWith('/non_employee_checks')) {
      body = { non_employee_checks: [] };
    } else if (path.endsWith('/supplemental_pay_periods')) {
      body = { supplemental_pay_periods: [] };
    } else if (path.endsWith('/timecards')) {
      body = [];
    }

    await route.fulfill({ json: body });
  });
}

test('demo script: set up scheduled loan, inspect carried detail, and waive with reason', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 900 });
  const loans: Array<Record<string, unknown>> = [
    {
      id: 201,
      employee_id: 101,
      employee_name: 'Employee Alpha',
      name: 'Truck loan',
      tracking_mode: 'balance_tracked',
      original_amount: 1000,
      opening_balance: 1000,
      current_balance: 900,
      balance_as_of: '2027-01-01',
      balance_source: 'new_loan',
      principal_amount_known: true,
      payment_amount: 100,
      first_deduction_date: '2027-01-01',
      scheduled: true,
      schedule_active: true,
      status: 'active',
      deduction_schedule: 'second_payday_of_month',
      carried_amount: '200.00',
      notes: 'Synthetic demo installment loan.',
      created_at: '2027-01-01T00:00:00Z',
      updated_at: '2027-03-31T00:00:00Z',
      transactions: [],
    },
  ];
  let alphaSchedule: Record<string, unknown> = {
    deduction_schedule: 'second_payday_of_month',
    switch_on: true,
    can_manage: true,
    carried_amount: '200.00',
    carried_from: [
      { pay_date: '2027-02-28', amount: '100.00' },
      { pay_date: '2027-03-31', amount: '100.00' },
    ],
    next_scheduled_payday: '2027-04-30',
    warnings: [],
    months: [
      { month: '2027-01-01', slot_pay_date: '2027-01-31', pay_period_id: 2, scheduled: '100.00', paid: '100.00', waived: '0.00', open: '0.00' },
      { month: '2027-02-01', slot_pay_date: '2027-02-28', pay_period_id: 4, scheduled: '100.00', paid: '0.00', waived: '0.00', open: '100.00' },
      { month: '2027-03-01', slot_pay_date: '2027-03-31', pay_period_id: 6, scheduled: '100.00', paid: '0.00', waived: '0.00', open: '100.00' },
    ],
    entries: [],
  };
  const createdPayloads: Array<Record<string, unknown>> = [];

  await installBaseRoutes(page, {
    getLoans: () => ({
      loans,
      loan_schedules: [],
      setup_gaps: [],
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    }),
    onCreateLoan: (body) => {
      createdPayloads.push(body);
      const loanInput = body.employee_loan as Record<string, unknown>;
      const created = {
        id: 202,
        employee_id: loanInput.employee_id,
        employee_name: 'Employee Beta',
        name: loanInput.name,
        tracking_mode: loanInput.tracking_mode,
        payment_amount: loanInput.payment_amount,
        first_deduction_date: loanInput.first_deduction_date,
        scheduled: true,
        schedule_active: true,
        status: 'active',
        deduction_schedule: loanInput.deduction_schedule,
        carried_amount: '0.00',
        created_at: '2027-01-01T00:00:00Z',
        updated_at: '2027-01-01T00:00:00Z',
      };
      loans.push(created);
      return { loan: created };
    },
    getLoanDetail: (id) => ({
      loan: loans.find((loan) => loan.id === id),
    }),
    getLoanSchedule: (id) => ({
      loan_schedule: id === 201 ? alphaSchedule : {
        deduction_schedule: 'second_payday_of_month',
        switch_on: true,
        can_manage: true,
        carried_amount: '0.00',
        carried_from: [],
        next_scheduled_payday: '2027-01-31',
        warnings: [],
        months: [],
        entries: [],
      },
    }),
    onWaiveCarry: (id, body) => {
      const target = loans.find((loan) => loan.id === id)!;
      const nextCarried = (Number(target.carried_amount) - Number(body.amount)).toFixed(2);
      target.carried_amount = nextCarried;
      alphaSchedule = {
        ...alphaSchedule,
        carried_amount: nextCarried,
        carried_from: [{ pay_date: '2027-03-31', amount: '100.00' }],
        months: [
          { month: '2027-01-01', slot_pay_date: '2027-01-31', pay_period_id: 2, scheduled: '100.00', paid: '100.00', waived: '0.00', open: '0.00' },
          { month: '2027-02-01', slot_pay_date: '2027-02-28', pay_period_id: 4, scheduled: '100.00', paid: '0.00', waived: '100.00', open: '0.00' },
          { month: '2027-03-01', slot_pay_date: '2027-03-31', pay_period_id: 6, scheduled: '100.00', paid: '0.00', waived: '0.00', open: '100.00' },
        ],
      };
      return {
        waiver: { id: 301, amount: String(body.amount), reason: String(body.reason) },
        loan: target,
        loan_schedule: alphaSchedule,
      };
    },
  });

  await page.goto('/employee-loans');

  // Step 1: Create Employee Beta's recurring $50 deduction on second payday of each month
  await page.getByRole('button', { name: /Set up deduction/ }).click();
  await page.getByRole('button', { name: /Recurring deduction — no balance/ }).click();
  await page.getByLabel('Second payday of each month').check();
  await expect(page.getByText('Taken once a month: on the second payday, or the only payday if a month has one.')).toBeVisible();

  await page.getByLabel(/^Employee \*/).selectOption('102');
  await page.getByLabel(/Deduction name/).fill('Uniform deduction');
  await page.getByLabel(/Amount taken each time/).fill('50');
  await page.getByLabel(/First deduction on or after/).fill('2027-01-01');
  await page.getByRole('button', { name: 'Create Deduction' }).click();

  await expect.poll(() => createdPayloads.length).toBe(1);
  expect((createdPayloads[0].employee_loan as Record<string, unknown>).deduction_schedule).toBe('second_payday_of_month');

  // Step 9 & 14: Expand Employee Alpha's loan, verify Notes + Scheduled deductions panel, waive $100
  await page.getByRole('button', { name: /Employee Alpha/ }).click();
  await expect(page.getByText('Synthetic demo installment loan.')).toBeVisible();
  const panel = page.getByRole('region', { name: 'Scheduled deductions' });
  await expect(panel.getByText('Apr 30, 2027')).toBeVisible();
  await expect(panel.getByText('$100.00 from Feb 28, 2027 · $100.00 from Mar 31, 2027')).toBeVisible();

  await panel.getByRole('button', { name: 'Waive carried amount' }).click();
  await expect(panel.getByText(/does not reduce the loan balance/)).toBeVisible();
  await panel.getByLabel('Amount to waive').fill('100.00');
  await panel.getByLabel(/Reason/).fill('Approved partial waiver after voided Mar 31 payroll');
  await panel.getByRole('button', { name: 'Confirm waiver' }).click();

  await expect(panel.getByText('$100.00 from Mar 31, 2027')).toBeVisible();
});

test('demo script: first payday, off-cycle collect override, missed-month card, and Dec 31 year-end draft', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 900 });

  let bonusCollected = false;
  let yearEndDraftCreated = false;
  let missedMonthTaken = false;
  const createdPeriods: Array<Record<string, unknown>> = [];
  const decisionsRecorded: Array<Record<string, unknown>> = [];

  const buildLoanSchedule = (id: number) => {
    if (id === 10) {
      return {
        enabled: true,
        pay_period_id: 10,
        month: '2027-01-01',
        payday_run: true,
        editable: true,
        can_manage: true,
        slot: {
          status: 'not_scheduled',
          basis: 'schedule',
          decision_id: null,
          blocked_reason: null,
          calendar_status: 'not_scheduled',
          payday_position: 1,
          reason: null,
          detail: {},
          rows: [],
        },
        cards: [],
        collect: { available: false, active_decision_id: null, applied: false, carried: [] },
        correction_notice: null,
        decisions: [],
        lines: [],
      };
    }
    if (id === 11) {
      return {
        enabled: true,
        pay_period_id: 11,
        month: '2027-03-01',
        payday_run: false,
        editable: true,
        can_manage: true,
        slot: {
          status: bonusCollected ? 'collect_only' : 'not_scheduled',
          basis: bonusCollected ? 'run_override' : 'schedule',
          decision_id: bonusCollected ? 501 : null,
          blocked_reason: null,
          calendar_status: null,
          payday_position: null,
          reason: null,
          detail: {},
          rows: [],
        },
        cards: [],
        collect: {
          available: true,
          active_decision_id: bonusCollected ? 501 : null,
          applied: bonusCollected,
          carried: [
            { employee_loan_id: 201, employee_name: 'Employee Alpha', loan_name: 'Truck loan', amount: '100.00' },
            { employee_loan_id: 202, employee_name: 'Employee Beta', loan_name: 'Uniform deduction', amount: '30.00' },
          ],
        },
        correction_notice: null,
        decisions: bonusCollected
          ? [{
              id: 501,
              decision: 'collect_carried_on_run',
              covers: [],
              reason: 'Collect carried balances on March bonus run',
              decided_by: 'Demo Admin',
              created_at: '2027-03-05T09:00:00Z',
              revoked_at: null,
              revoked_by: null,
              revoke_reason: null,
              applied: true,
            }]
          : [],
        lines: [],
      };
    }
    return {
      enabled: true,
      pay_period_id: 12,
      month: '2027-12-01',
      payday_run: true,
      editable: true,
      can_manage: true,
      slot: {
        status: yearEndDraftCreated ? 'not_scheduled' : 'needs_review',
        basis: 'schedule',
        decision_id: null,
        blocked_reason: null,
        calendar_status: yearEndDraftCreated ? 'not_scheduled' : 'needs_review',
        payday_position: yearEndDraftCreated ? 1 : null,
        reason: yearEndDraftCreated ? null : 'possible_paydays_disagree',
        detail: {},
        rows: [],
      },
      cards: [
        ...(yearEndDraftCreated
          ? []
          : [{
              type: 'needs_review',
              blocking: true,
              answered_by_decision_id: null,
              reason: 'possible_paydays_disagree',
              rows: [],
              question: "Is this payroll December's scheduled loan payday (the second payday of December, or the only one)?",
              message: "December's scheduled loan payday needs review on this payroll. Answer it on the run board.",
              actions: ['create_draft_payroll', 'scheduled_payday', 'not_scheduled_payday'],
              uncreated_period_ends: ['2027-12-31'],
              create_first: 'Create the payroll for the period ending Dec 31 with its pay date, and this question goes away.',
              year_end: {
                period_start: '2027-12-16',
                period_end: '2027-12-31',
                scheduled_on: '2027-12-31',
                proposed_on: '2028-01-03',
                closure: "New Year's Day",
                question: 'Dec 31, 2027 is a bank holiday. Will the Dec 16–31 payroll be paid on Fri Dec 31, 2027 (2027 W-2) or Mon Jan 3, 2028 (2028 W-2)?',
              },
            }]),
        ...(missedMonthTaken
          ? []
          : [{
              type: 'missed_month',
              blocking: true,
              month: '2027-11-01',
              slot_pay_date: '2027-11-15',
              message: "November's scheduled payday was Nov 15, and November's loan installment wasn't taken for this employee: Employee Alpha (Truck loan $100.00).",
              action_label: "Take November's installment on this payroll",
              loans: [{
                employee_id: 101,
                employee_name: 'Employee Alpha',
                employee_loan_id: 201,
                loan_name: 'Truck loan',
                amount: '100.00',
                covered: false,
                decision_id: null,
              }],
              covers: [{ employee_loan_id: 201, month: '2027-11-01' }],
              actions: ['take_missed_month'],
            }]),
      ],
      collect: { available: false, active_decision_id: null, applied: false, carried: [] },
      correction_notice: null,
      decisions: missedMonthTaken
        ? [{
            id: 502,
            decision: 'take_missed_month',
            covers: [{ employee_loan_id: 201, month: '2027-11-01' }],
            reason: 'Take missed November installment on Dec 15 run',
            decided_by: 'Demo Admin',
            created_at: '2027-12-15T09:00:00Z',
            revoked_at: null,
            revoked_by: null,
            revoke_reason: null,
            applied: true,
          }]
        : [],
      lines: [],
    };
  };

  await installBaseRoutes(page, {
    getPayPeriod: (id) => {
      if (id === 10) {
        return {
          id: 10,
          company_id: companyId,
          start_date: '2027-01-01',
          end_date: '2027-01-15',
          pay_date: '2027-01-15',
          status: 'draft',
          run_purpose: 'regular',
          includes_base_salary: true,
          includes_recurring_items: true,
          payroll_items: [],
        };
      }
      if (id === 11) {
        return {
          id: 11,
          company_id: companyId,
          start_date: '2027-03-01',
          end_date: '2027-03-05',
          pay_date: '2027-03-05',
          status: 'draft',
          run_purpose: 'bonus',
          includes_base_salary: false,
          includes_recurring_items: false,
          payroll_items: [],
        };
      }
      return {
        id: 12,
        company_id: companyId,
        start_date: '2027-12-01',
        end_date: '2027-12-15',
        pay_date: '2027-12-15',
        status: missedMonthTaken ? 'draft' : 'calculated',
        run_purpose: 'regular',
        includes_base_salary: true,
        includes_recurring_items: true,
        payroll_items: [{
          id: 901,
          employee_id: 101,
          employee_name: 'Employee Alpha',
          company_id: companyId,
          employment_type: 'hourly',
          pay_rate: 25,
          hours_worked: 80,
          overtime_hours: 0,
          gross_pay: 2000,
          net_pay: 1600,
          total_deductions: missedMonthTaken ? 100 : 0,
          withholding_tax: 200,
          effective_payment_delivery_method: 'direct_deposit',
        }],
      };
    },
    getPayPeriodLoanSchedule: buildLoanSchedule,
    getFieldInputs: (id) => {
      if (id === 10) {
        return {
          fields: [],
          assignments: [],
          named_loan_options: [
            {
              employee_id: 101, loan_id: 201, name: 'Truck loan', tracking_mode: 'balance_tracked',
              current_balance: 1000, scheduled_amount: 0, line_scheduled_amount: 0, current_amount: 0, eligible: true, mode: 'default',
              deduction_schedule: 'second_payday_of_month', slot_status: 'not_scheduled', blocked_reason: null, target: 0,
              carried_amount: 0, carried_from: [], missed: [], missed_amount: 0, next_scheduled_payday: '2027-01-31',
            },
            {
              employee_id: 103, loan_id: 203, name: 'Control loan', tracking_mode: 'balance_tracked',
              current_balance: 500, scheduled_amount: 25, current_amount: 25, eligible: true, mode: 'default',
            },
          ],
        };
      }
      if (id === 11) {
        return {
          fields: [],
          assignments: [],
          named_loan_options: [
            {
              employee_id: 102, loan_id: 202, name: 'Uniform deduction', tracking_mode: 'recurring_no_balance',
              current_balance: null, scheduled_amount: bonusCollected ? 30 : 0, line_scheduled_amount: 0,
              current_amount: bonusCollected ? 30 : 0, eligible: true, mode: 'default',
              deduction_schedule: 'second_payday_of_month',
              slot_status: bonusCollected ? 'collect_only' : 'not_scheduled',
              blocked_reason: null,
              carried_amount: 30, carried_from: [{ pay_date: '2027-02-28', amount: '30.00' }],
              missed: [], missed_amount: 0,
              target: bonusCollected ? 30 : 0, next_scheduled_payday: '2027-03-31',
            },
          ],
        };
      }
      return {
        fields: [],
        assignments: [],
        named_loan_options: [
          {
            employee_id: 101, loan_id: 201, name: 'Truck loan', tracking_mode: 'balance_tracked',
            current_balance: 900, scheduled_amount: missedMonthTaken ? 100 : 0, line_scheduled_amount: 0,
            current_amount: missedMonthTaken ? 100 : 0, eligible: true, mode: 'default',
            deduction_schedule: 'second_payday_of_month',
            slot_status: 'not_scheduled',
            blocked_reason: null,
            carried_amount: 0, carried_from: [],
            missed_amount: missedMonthTaken ? 100 : 0,
            missed: missedMonthTaken
              ? [{ month: '2027-11-01', slot_pay_date: '2027-11-15', amount: '100.00', covered: true, decision_id: 502 }]
              : [],
            target: missedMonthTaken ? 100 : 0,
            next_scheduled_payday: '2027-12-31',
          },
        ],
      };
    },
    onCreateDecision: (id, body) => {
      decisionsRecorded.push({ id, ...body });
      if (id === 11 && body.decision === 'collect_carried_on_run') bonusCollected = true;
      if (id === 12 && body.decision === 'take_missed_month') missedMonthTaken = true;
      return {
        decision: {
          id: id === 11 ? 501 : 502,
          pay_period_id: id,
          decision: body.decision,
          covers: body.covers ?? [],
          reason: body.reason,
          decided_by: 'Demo Admin',
          created_at: '2027-12-15T09:00:00Z',
          revoked_at: null,
          revoked_by: null,
          revoke_reason: null,
        },
        loan_schedule: buildLoanSchedule(id),
      };
    },
    onCreatePayPeriod: (body) => {
      createdPeriods.push(body);
      yearEndDraftCreated = true;
      return { pay_period: { id: 99, ...(body.pay_period as Record<string, unknown>) } };
    },
  });

  // Step 1: Jan 15 first payday -> Employee Alpha not deducted, Employee Control $25
  await page.goto(`/companies/${companyId}/pay-runs/10/work`);
  const linkedLoans = page.getByRole('region', { name: 'Linked loan repayments' });
  await expect(linkedLoans.getByText('Not deducted this payday · Next: Jan 31, 2027')).toBeVisible();
  await expect(linkedLoans.getByText('Balance $500.00 · Scheduled $25.00')).toBeVisible();

  // Step 6: Mar 5 bonus run -> accountant opts in to collect carried amounts
  await page.goto(`/companies/${companyId}/pay-runs/11/work`);
  await expectWrapsOnPhone(page, page.getByRole('button', { name: 'Collect carried loan amounts on this run' }));
  await page.getByRole('button', { name: 'Collect carried loan amounts on this run' }).click();
  await page.getByLabel(/Reason/).fill('Collect carried balances on March bonus run');
  await page.getByRole('button', { name: 'Collect carried loan amounts' }).click();
  await expect(linkedLoans.getByRole('option', { name: 'Collect carried amount ($30.00)' })).toBeAttached();

  // Dec 15, 2027: Dec 31 bank holiday one-click draft creation + missed-month card
  await page.goto(`/companies/${companyId}/pay-runs/12/work`);
  await expect(page.getByText(/Dec 31, 2027 is a bank holiday\. Will the Dec 16–31 payroll be paid on/)).toBeVisible();
  await page.getByLabel('Mon Jan 3, 2028 (2028 W-2)').check();
  await expectWrapsOnPhone(page, page.getByRole('button', { name: 'Create the Dec 16–31 draft payroll with this pay date' }));
  await page.getByRole('button', { name: 'Create the Dec 16–31 draft payroll with this pay date' }).click();

  await expect.poll(() => createdPeriods.length).toBe(1);
  expect(createdPeriods[0]).toMatchObject({
    confirm_pay_date: true,
    pay_period: { start_date: '2027-12-16', end_date: '2027-12-31', pay_date: '2028-01-03', run_purpose: 'regular' },
  });

  await expect(page.getByText(/November's scheduled payday was Nov 15/)).toBeVisible();
  await expectWrapsOnPhone(page, page.getByRole('button', { name: "Take November's installment on this payroll" }));
  await page.getByRole('button', { name: "Take November's installment on this payroll" }).click();
  await page.getByLabel(/Reason/).fill('Take missed November installment on Dec 15 run');
  await expectWrapsOnPhone(page, page.getByRole('button', { name: "Take November's installment on this payroll" }).first());
  await page.getByRole('button', { name: "Take November's installment on this payroll" }).first().click();

  await expect.poll(() => decisionsRecorded.some((d) => d.decision === 'take_missed_month')).toBe(true);
  await expect(page.getByText('Draft', { exact: true }).first()).toBeVisible();
  const hoursDetails = page.locator('#payroll-hours');
  if (!(await hoursDetails.evaluate((el) => (el as HTMLDetailsElement).open))) {
    await page.locator('#payroll-hours > summary').click();
  }
  await expect(linkedLoans.getByText(/November \$100\.00 \(not taken Nov 15\) = up to \$100\.00/)).toBeVisible();
});

for (const viewport of reasonDialogViewports) {
  for (const { label, endpoint, starting, ending, canned } of [
    { label: 'Mark Paid Off', endpoint: 'mark_paid_off', starting: 'active', ending: 'paid_off', canned: 'Marked paid off from Employee Loans page' },
    { label: 'Pause', endpoint: 'suspend', starting: 'active', ending: 'suspended', canned: 'Paused from Employee Loans page' },
    { label: 'Resume', endpoint: 'reactivate', starting: 'suspended', ending: 'active', canned: 'Resumed from Employee Loans page' },
  ]) {
    test(`${label} loan dialog at ${viewport.width}px`, async ({ page }) => {
      await page.setViewportSize(viewport);
      let loan = {
        id: 201, employee_id: 101, employee_name: 'Employee Alpha', name: 'Example truck loan',
        tracking_mode: 'balance_tracked', opening_balance: 1000, current_balance: 900,
        payment_amount: 100, scheduled: true, schedule_active: starting === 'active',
        status: starting, deduction_schedule: 'second_payday_of_month', carried_amount: '60.00', transactions: [],
      };
      await installBaseRoutes(page, {
        getLoans: () => ({ loans: [loan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: true }),
        getLoanDetail: () => ({ loan }),
      });
      await page.route('**/admin/employee_loans/201/loan_schedule', route => route.fulfill({ status: 404 }));
      const notes: string[] = [];
      await page.route(`**/admin/employee_loans/201/${endpoint}`, async route => {
        notes.push(route.request().postDataJSON().notes);
        if (notes.length < 3) return route.fulfill({ status: 422, json: { error: 'Example loan action failed.' } });
        loan = { ...loan, status: ending, current_balance: ending === 'paid_off' ? 0 : 900 };
        return route.fulfill({ json: { loan } });
      });
      await page.goto('/employee-loans');
      await page.getByRole('button', { name: /Employee Alpha.*Example truck loan/ }).click();
      const opener = page.getByRole('button', { name: label, exact: true });
      await opener.click();
      const dialog = page.getByRole('dialog', { name: `${label}?` });
      const why = dialog.getByRole('textbox');
      const confirm = dialog.getByRole('button', { name: label, exact: true });
      await expect(dialog).toContainText('Employee Alpha · Example truck loan. Current balance: $900.00.');
      if (endpoint === 'mark_paid_off') {
        await expect(dialog).toContainText('Undo paid off can reverse an eligible payoff made here or through Record Payment.');
        await expect(dialog).toContainText('Use Pause to stop deductions only for now.');
      }
      if (endpoint === 'reactivate') await expect(dialog).toContainText('$60.00 carried from earlier paydays.');
      await captureReasonDialog(page, dialog, endpoint);
      await why.fill('Discard this example.');
      await why.press('Escape');
      await expect(opener).toBeFocused();
      expect(notes).toHaveLength(0);
      await opener.click();
      await expect(why).toHaveValue('');
      await confirmTwice(confirm);
      await expect(dialog.getByRole('alert')).toHaveText('Example loan action failed.');
      expect(notes).toEqual([canned]);
      await why.fill('Requested by the example employee.');
      await confirmTwice(confirm);
      await expect(dialog.getByRole('alert')).toHaveText('Example loan action failed.');
      await expect(why).toHaveValue('Requested by the example employee.');
      expect(notes).toEqual([canned, 'Requested by the example employee.']);
      await confirmTwice(confirm);
      await expect(dialog).toHaveCount(0);
      expect(notes).toEqual([canned, 'Requested by the example employee.', 'Requested by the example employee.']);
    });
  }
}

for (const viewport of reasonDialogViewports) {
  test(`Undo paid off at ${viewport.width}px`, async ({ page }) => {
    await page.setViewportSize(viewport);
    const status = viewport.width === 390 ? 'suspended' : 'active';
    const approvedPayroll: LoanRecalculationPayroll = {
      id: 701, company_id: 1, start_date: '2026-11-16', end_date: '2026-11-30', status: 'approved',
    };
    const payoff = {
      id: 301, transaction_type: 'payment', source: 'manual', amount: 287.10,
      transaction_date: '2026-11-20', balance_before: 287.10, balance_after: 0, notes: 'Recorded cash payment',
    } as const;
    const paidLoan: EmployeeLoan = {
      id: 201, employee_id: 101, employee_name: 'Employee Alpha', name: 'Example truck loan',
      tracking_mode: 'balance_tracked', opening_balance: 287.10, original_amount: 287.10, current_balance: 0,
      principal_amount_known: true, balance_source: 'new_loan', balance_as_of: '2026-11-01',
      created_at: '2026-11-01', updated_at: '2026-11-20',
      payment_amount: 45.25, scheduled: true, schedule_active: false,
      status: 'paid_off', deduction_schedule: status === 'suspended' ? 'every_payday' : 'second_payday_of_month', carried_amount: '0.00',
      paid_off_date: '2026-11-20',
      transactions: [{ ...payoff, created_at: '2026-11-20' }],
    };
    let loan: EmployeeLoan = {
      ...paidLoan,
      payoff_undo: { allowed: true, kind: 'recorded_payment', payoff_date: '2026-11-20',
        balance_to_restore: '287.10', carry_to_restore: '45.25', version: 'payoff-version' },
    };
    await installBaseRoutes(page, {
      getLoans: () => ({ loans: [loan], loan_schedules: [], setup_gaps: [], loan_schedules_enabled: true }),
      getLoanDetail: () => ({ loan }),
    });
    await page.route('**/admin/employee_loans/201/loan_schedule', route => route.fulfill({
      json: { loan_schedule: { switch_on: true, carried_amount: loan.carried_amount, warnings: [] } },
    }));
    const undoRequests: unknown[] = [];
    await page.route('**/admin/employee_loans/201/undo_paid_off', async route => {
      undoRequests.push(route.request().postDataJSON());
      if (undoRequests.length === 1) {
        return route.fulfill({ status: 422, json: { error: 'The payoff could not be undone. Try again.' } });
      }
      loan = {
        ...paidLoan, status, current_balance: 287.10, carried_amount: '45.25',
        paid_off_date: '', schedule_active: status === 'active',
        transactions: [...(paidLoan.transactions ?? []), {
          id: 302, transaction_type: 'adjustment', source: 'manual', amount: 287.10,
          transaction_date: '2026-11-24', balance_before: 0, balance_after: 287.10, notes: 'Payoff undone: Wrong worker selected',
          created_at: '2026-11-24', reverses_transaction_id: 301,
        }],
      };
      return route.fulfill({ json: { loan, affected_payrolls: status === 'active' ? [approvedPayroll] : [] } });
    });
    await page.route('**/admin/employee_loans/201/reactivate', route => {
      loan = { ...loan, status: 'active', schedule_active: true };
      return route.fulfill({ json: { loan, affected_payrolls: [approvedPayroll] } });
    });
    const capture = async (name: string) => {
      if (process.env.REASON_DIALOG_EVIDENCE) {
        await page.screenshot({
          path: `${process.env.REASON_DIALOG_EVIDENCE}/undo-payoff-${name}-${viewport.width}.png`,
          animations: 'disabled',
        });
      }
    };

    await page.goto('/employee-loans');
    const filter = page.getByRole('combobox', { name: 'Filter loans by status' });
    const loanRow = page.getByRole('button', { name: /Employee Alpha.*Example truck loan/ });
    await filter.selectOption('paid_off');
    await loanRow.click();
    const opener = page.getByRole('button', { name: 'Undo paid off', exact: true });
    await opener.evaluate(element => element.scrollIntoView({ block: 'center' }));
    await expect(page.getByRole('button', { name: 'Delete Accidental Loan' })).toHaveCount(0);
    await capture('button');
    await opener.click();

    const dialog = page.getByRole('dialog', { name: 'Undo paid off?' });
    const why = dialog.getByRole('textbox');
    const confirm = dialog.getByRole('button', { name: 'Undo paid off', exact: true });
    await expect(dialog).toContainText('Employee Alpha · Example truck loan. This takes back the $287.10 payment recorded for Nov 20, 2026.');
    await expect(dialog).toContainText('The balance goes back to $287.10.');
    await expect(dialog).toContainText('$45.25 carried from earlier paydays.');
    await expect(dialog).toContainText(status === 'suspended' ? 'Every-payday payrolls take only the regular deduction' : 'it can be collected on an eligible scheduled payday');
    const choice = dialog.getByRole('radio', {
      name: status === 'active' ? /Start taking deductions again/ : /Keep deductions paused/,
    });
    await expect(dialog.locator('input[type="radio"]:checked')).toHaveCount(0);
    await choice.check();
    await why.fill('Wrong worker selected');
    await captureReasonDialog(page, dialog, 'undo-payoff-dialog');

    await confirmTwice(confirm);
    await expect(dialog.getByRole('alert')).toHaveText('The payoff could not be undone. Try again.');
    await expect(why).toHaveValue('Wrong worker selected');
    await expect(choice).toBeChecked();
    const expected = { status, reason: 'Wrong worker selected', expected_version: 'payoff-version' };
    expect(undoRequests).toEqual([expected]);
    await confirmTwice(confirm);
    await expect(dialog).toHaveCount(0);
    expect(undoRequests).toEqual([expected, expected]);
    await expect(filter).toHaveValue(status);
    await expect(loanRow).toContainText('$287.10');
    const success = page.getByText(status === 'active' ? /Deductions restarted for Employee Alpha · Example truck loan/ : /Deductions are paused/);
    await expect(success).toBeVisible();
    await expect(page.getByText('Payoff undone', { exact: true }).filter({ visible: true })).toBeVisible();
    await loanRow.evaluate(element => element.scrollIntoView({ block: 'center' }));
    await capture('result');

    const notice = page.getByRole('status', { name: 'Payrolls to recalculate' });
    if (status === 'suspended') {
      await expect(notice).toHaveCount(0);
      await page.getByRole('button', { name: 'Dismiss notification' }).click();
      await page.getByRole('button', { name: 'Resume', exact: true }).click();
      await page.getByRole('dialog', { name: 'Resume?' }).getByRole('button', { name: 'Resume' }).click();
    }
    await expect(notice).toContainText('was approved without this deduction. Unapprove and recalculate it to include it.');
    await expect(notice.getByRole('link', { name: 'Nov 16 – 30, 2026' })).toHaveAttribute('href', '/companies/1/pay-runs/701/work');
    await expect(page.getByRole('button', { name: 'Dismiss notification' })).toHaveCount(0);
    await notice.evaluate(element => element.scrollIntoView({ block: 'center' }));
    await capture('payroll-notice');
    await filter.selectOption('');
    await expect(notice).toBeVisible();
    await notice.getByRole('button', { name: 'Dismiss' }).click();
    await expect(notice).toHaveCount(0);

    const explanation = 'Payroll paid off this loan. Void or correct that payroll to restore the balance.';
    loan = {
      ...paidLoan,
      payoff_undo: { allowed: false, reason: explanation },
      transactions: [{ ...payoff, source: 'payroll', notes: 'Final payroll payment', created_at: '2026-11-20' }],
    };
    await page.reload();
    await filter.selectOption('paid_off');
    await loanRow.click();
    const refusal = page.getByText(explanation);
    await expect(refusal).toBeVisible();
    await expect(opener).toHaveCount(0);
    await refusal.evaluate(element => element.scrollIntoView({ block: 'center' }));
    await capture('refused');
  });
}

for (const width of [390, 1280]) {
  test(`puts Stop beside the expanded deduction at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const loan = {
      id: 284, employee_id: 101, employee_name: 'Employee Alpha', name: 'Sample equipment deduction',
      status: 'active', tracking_mode: 'recurring_no_balance', payment_amount: 20,
      scheduled: true, schedule_active: true, effective_first_deduction_date: '2026-11-27', transactions: [],
    } satisfies Partial<EmployeeLoan>;
    await installBaseRoutes(page, {
      getLoans: () => ({ loans: [loan], loan_schedules: [], setup_gaps: [] }),
      getLoanDetail: () => ({ loan }),
    });

    await page.goto('/employee-loans');
    const row = page.getByRole('button', { name: /Employee Alpha.*Sample equipment deduction/ });
    await row.click();
    const reason = page.getByRole('textbox', { name: 'Reason to stop permanently' });
    const open = page.getByText('Stop this deduction', { exact: true });
    await expect(open).toBeVisible();
    await expect(reason).toBeHidden();
    await open.click();
    await expect(reason).toBeVisible();

    const evidence = process.env.P289_CAPTURE;
    if (evidence === 'before' || evidence === 'after') {
      await row.evaluate(element => element.scrollIntoView({ block: 'start', behavior: 'instant' }));
      await page.screenshot({ path: `../evidence/p289-staff-follow-ups/${evidence}-${width}.png`, animations: 'disabled' });
    }
    const intro = page.getByText('Recurring deduction without a known balance');
    expect((await reason.boundingBox())?.y).toBeLessThan((await intro.boundingBox())?.y ?? 0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);

    const stop = page.getByRole('button', { name: 'Stop Permanently' });
    await expect(stop).toBeDisabled();
    if (width === 390) expect((await stop.boundingBox())?.height).toBeGreaterThanOrEqual(44);
    await reason.fill('Client confirmed the last deduction');
    const confirm = page.waitForEvent('dialog');
    const click = stop.click();
    const dialog = await confirm;
    expect(dialog.message()).toContain('This keeps the full deduction history and cannot be resumed.');
    await dialog.dismiss();
    await click;
    await expect(reason).toHaveValue('Client confirmed the last deduction');
  });
}
