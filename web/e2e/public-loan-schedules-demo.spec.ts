import { expect, test, type Page } from '@playwright/test';

// Synthetic demo script journey for scheduled loan deductions
// (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §10). Neutral synthetic data only.
const companyId = 1;
const demoEmployees = [
  { id: 101, first_name: 'Employee', last_name: 'Alpha', status: 'active', employment_type: 'hourly', pay_rate: 25 },
  { id: 102, first_name: 'Employee', last_name: 'Beta', status: 'active', employment_type: 'hourly', pay_rate: 25 },
  { id: 103, first_name: 'Employee', last_name: 'Control', status: 'active', employment_type: 'hourly', pay_rate: 25 },
  { id: 104, first_name: 'Employee', last_name: 'Delta', status: 'active', employment_type: 'hourly', pay_rate: 25 },
];

async function installBaseRoutes(
  page: Page,
  handlers: {
    getLoans?: () => unknown;
    onCreateLoan?: (body: Record<string, unknown>) => unknown;
    getLoanDetail?: (id: number) => unknown;
    onWaiveCarry?: (id: number, body: Record<string, unknown>) => unknown;
    getPayPeriod?: (id: number) => unknown;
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
    } else if (/^\/admin\/employee_loans\/(\d+)\/waive_carry$/.test(path) && method === 'POST' && handlers.onWaiveCarry) {
      const id = Number(path.split('/')[3]);
      body = handlers.onWaiveCarry(id, request.postDataJSON());
    } else if (path === '/admin/pay_periods' && method === 'POST' && handlers.onCreatePayPeriod) {
      body = handlers.onCreatePayPeriod(request.postDataJSON());
    } else if (/^\/admin\/pay_periods\/(\d+)$/.test(path) && method === 'GET' && handlers.getPayPeriod) {
      const id = Number(path.split('/').pop());
      body = { pay_period: handlers.getPayPeriod(id) };
    } else if (/^\/admin\/pay_periods\/(\d+)\/payroll_field_inputs$/.test(path) && method === 'GET' && handlers.getFieldInputs) {
      const id = Number(path.split('/')[3]);
      body = { payroll_field_inputs: handlers.getFieldInputs(id) };
    } else if (/^\/admin\/pay_periods\/(\d+)\/loan_schedule_decisions$/.test(path) && method === 'POST' && handlers.onCreateDecision) {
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
      carried_amount: 200,
      carried_from: [
        { pay_date: '2027-02-28', amount: 100 },
        { pay_date: '2027-03-31', amount: 100 },
      ],
      next_scheduled_payday: '2027-04-30',
      schedule_history: [
        { month: '2027-01-01', scheduled: 100, taken: 100, short: 0, waived: 0 },
        { month: '2027-02-01', scheduled: 100, taken: 0, short: 100, waived: 0 },
        { month: '2027-03-01', scheduled: 100, taken: 0, short: 100, waived: 0 },
      ],
      notes: 'Synthetic demo installment loan.',
      created_at: '2027-01-01T00:00:00Z',
      updated_at: '2027-03-31T00:00:00Z',
      transactions: [],
    },
  ];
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
        carried_amount: 0,
        created_at: '2027-01-01T00:00:00Z',
        updated_at: '2027-01-01T00:00:00Z',
      };
      loans.push(created);
      return { loan: created };
    },
    getLoanDetail: (id) => ({
      loan: loans.find((loan) => loan.id === id),
      loan_schedules_enabled: true,
      can_manage_loan_schedule_exceptions: true,
    }),
    onWaiveCarry: (id, body) => {
      const target = loans.find((loan) => loan.id === id)!;
      target.carried_amount = Number(target.carried_amount) - Number(body.amount);
      target.carried_from = [{ pay_date: '2027-03-31', amount: 100 }];
      target.schedule_history = [
        { month: '2027-01-01', scheduled: 100, taken: 100, short: 0, waived: 0 },
        { month: '2027-02-01', scheduled: 100, taken: 0, short: 100, waived: 100 },
        { month: '2027-03-01', scheduled: 100, taken: 0, short: 100, waived: 0 },
      ];
      return { loan: target };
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

  await installBaseRoutes(page, {
    getPayPeriod: (id) => {
      if (id === 10) {
        // Step 1: Jan 15, 2027 first payday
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
          loan_schedule: { enabled: true, slot_status: 'not_scheduled', slot_month: '2027-01-01', can_manage_exceptions: true },
        };
      }
      if (id === 11) {
        // Step 6: Mar 5, 2027 bonus run with off-cycle collect override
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
          loan_schedule: {
            enabled: true,
            slot_status: bonusCollected ? 'collect_only' : 'not_scheduled',
            slot_month: '2027-03-01',
            can_collect_carried: true,
            carried_loan_count: 2,
            carried_total: 130,
            can_manage_exceptions: true,
            decisions: bonusCollected
              ? [{
                  id: 501,
                  decision: 'collect_carried_on_run',
                  covers: [],
                  reason: 'Collect carried balances on March bonus run',
                  decided_by_name: 'Demo Admin',
                  created_at: '2027-03-05T09:00:00Z',
                }]
              : [],
          },
        };
      }
      // Run 12: Dec 15, 2027 with Dec 31 bank holiday card + missed November installment for Employee Alpha only
      return {
        id: 12,
        company_id: companyId,
        start_date: '2027-12-01',
        end_date: '2027-12-15',
        pay_date: '2027-12-15',
        status: 'calculated',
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
        loan_schedule: {
          enabled: true,
          slot_status: yearEndDraftCreated ? 'not_scheduled' : 'needs_review',
          slot_month: '2027-12-01',
          can_manage_exceptions: true,
          year_end_draft_prompt: yearEndDraftCreated
            ? null
            : {
                period_start: '2027-12-16',
                period_end: '2027-12-31',
                scheduled_on: '2027-12-31',
                proposed_on: '2028-01-03',
                day_reason: 'bank_holiday',
              },
          blockers: missedMonthTaken
            ? []
            : [{
                reason: 'missed_month',
                message: 'Missed November installment',
                missed_months: [{
                  month: '2027-11-01',
                  slot_pay_date: '2027-11-15',
                  moved_to_month: '2027-12-01',
                  loans: [{
                    employee_id: 101,
                    employee_name: 'Employee Alpha',
                    employee_loan_id: 201,
                    loan_name: 'Truck loan',
                    amount: 100,
                  }],
                }],
              }],
        },
      };
    },
    getFieldInputs: (id) => {
      if (id === 10) {
        return {
          fields: [],
          assignments: [],
          named_loan_options: [
            {
              employee_id: 101, loan_id: 201, name: 'Truck loan', tracking_mode: 'balance_tracked',
              current_balance: 1000, scheduled_amount: 0, current_amount: 0, eligible: true, mode: 'default',
              deduction_schedule: 'second_payday_of_month', slot_status: 'not_scheduled', target: 0,
              next_scheduled_payday: '2027-01-31',
            },
            {
              employee_id: 103, loan_id: 203, name: 'Control loan', tracking_mode: 'balance_tracked',
              current_balance: 500, scheduled_amount: 25, current_amount: 25, eligible: true, mode: 'default',
              deduction_schedule: 'every_payday',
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
              current_balance: null, scheduled_amount: 0, current_amount: bonusCollected ? 30 : 0, eligible: true, mode: 'default',
              deduction_schedule: 'second_payday_of_month',
              slot_status: bonusCollected ? 'collect_only' : 'not_scheduled',
              carried_amount: 30, carried_from: [{ pay_date: '2027-02-28', amount: 30 }],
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
            current_balance: 900, scheduled_amount: 0, current_amount: missedMonthTaken ? 100 : 0, eligible: true, mode: 'default',
            deduction_schedule: 'second_payday_of_month',
            slot_status: 'not_scheduled',
            missed_amount: missedMonthTaken ? 100 : 0,
            missed: missedMonthTaken
              ? [{ month: '2027-11-01', slot_pay_date: '2027-11-15', amount: 100, covered: true, decision_id: 502 }]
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
      return { decision: { id: 502, ...body } };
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
  await page.getByRole('button', { name: 'Collect carried loan amounts on this run' }).click();
  await page.getByLabel(/Reason/).fill('Collect carried balances on March bonus run');
  await page.getByRole('button', { name: 'Collect carried loan amounts' }).click();
  await expect(linkedLoans.getByRole('option', { name: 'Collect carried amount ($30.00)' })).toBeAttached();

  // Dec 15, 2027: Dec 31 bank holiday one-click draft creation + missed-month card
  await page.goto(`/companies/${companyId}/pay-runs/12/work`);
  await expect(page.getByText(/Dec 31, 2027 is a bank holiday\. Will the Dec 16–31 payroll be paid on/)).toBeVisible();
  await page.getByLabel('Mon Jan 3, 2028 (2028 W-2)').check();
  await page.getByRole('button', { name: 'Create the Dec 16–31 draft payroll with this pay date' }).click();

  await expect.poll(() => createdPeriods.length).toBe(1);
  expect(createdPeriods[0]).toMatchObject({
    confirm_pay_date: true,
    pay_period: { start_date: '2027-12-16', end_date: '2027-12-31', pay_date: '2028-01-03', run_purpose: 'regular' },
  });

  await expect(page.getByText(/November's scheduled payday was Nov 15/)).toBeVisible();
  await page.getByRole('button', { name: "Take November's installment on this payroll" }).click();
  await page.getByLabel(/Reason/).fill('Take missed November installment on Dec 15 run');
  await page.getByRole('button', { name: "Take November's installment on this payroll" }).first().click();

  await expect.poll(() => decisionsRecorded.some((d) => d.decision === 'take_missed_month')).toBe(true);
  await page.locator('#payroll-hours > summary').click();
  await expect(linkedLoans.getByText(/November \$100\.00 \(not taken Nov 15\) = up to \$100\.00/)).toBeVisible();
});
