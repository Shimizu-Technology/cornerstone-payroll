// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError, type CompanyListItem } from '@/services/api';
import {
  canAccessFinalPayRehearsal,
  type FinalPayRehearsal,
  type SeparationPreview,
} from '@/services/final-pay-rehearsals';
import type { Employee, PayPeriod } from '@/types';
import { EmployeeFinalPayRehearsalPanel } from './EmployeeFinalPayRehearsalPanel';

const envState = vi.hoisted(() => ({
  user: { id: 1, role: 'org_admin' } as { id: number; role: string } | null,
  isClient: false,
  activeCompany: undefined as CompanyListItem | undefined,
  hasClientAdminCapability: true,
  supportToken: null as string | null,
}));

const apiMocks = vi.hoisted(() => ({
  previewSeparation: vi.fn(),
  list: vi.fn(),
  get: vi.fn(),
  create: vi.fn(),
  recordDelivery: vi.fn(),
  openDispute: vi.fn(),
  recordNotice: vi.fn(),
  recordConcededPayment: vi.fn(),
  resolveDispute: vi.fn(),
  listPayPeriods: vi.fn(),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({
    user: envState.user,
    isClient: envState.isClient,
  }),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompany: envState.activeCompany,
    activeCompanyId: envState.activeCompany?.id ?? null,
    loading: false,
  }),
}));

vi.mock('@/hooks/useSelectedCompanyCapability', () => ({
  useSelectedCompanyCapability: () => envState.hasClientAdminCapability,
}));

vi.mock('@/support/grant', () => ({
  get supportToken() {
    return envState.supportToken;
  },
}));

vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return {
    ...actual,
    payPeriodsApi: {
      list: apiMocks.listPayPeriods,
    },
  };
});

vi.mock('@/services/final-pay-rehearsals', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/final-pay-rehearsals')>();
  return {
    ...actual,
    finalPayRehearsalsApi: {
      previewSeparation: apiMocks.previewSeparation,
      list: apiMocks.list,
      get: apiMocks.get,
      create: apiMocks.create,
      recordDelivery: apiMocks.recordDelivery,
      openDispute: apiMocks.openDispute,
      recordNotice: apiMocks.recordNotice,
      recordConcededPayment: apiMocks.recordConcededPayment,
      resolveDispute: apiMocks.resolveDispute,
    },
  };
});

function demoCompany(overrides: Partial<CompanyListItem> = {}): CompanyListItem {
  return {
    id: 10,
    organization_id: 1,
    name: 'Demo Kitchen',
    active: true,
    active_employees: 5,
    total_employees: 6,
    pay_frequency: 'biweekly',
    historical_payroll_enabled: false,
    payroll_environment: 'live',
    demo: true,
    test_workspace: false,
    phone_clock_on: true,
    workspace_can_write: true,
    client_capabilities: ['manage_client_administration'],
    ...overrides,
  };
}

const sampleEmployee = {
  id: 22,
  company_id: 10,
  first_name: 'Ana',
  last_name: 'Cruz',
  employment_type: 'hourly',
  pay_rate: 20,
  pay_frequency: 'biweekly',
  filing_status: 'single',
  allowances: 0,
  additional_withholding: 0,
  status: 'terminated',
  hire_date: '2026-01-10',
  termination_date: '2026-12-11',
  created_at: '2026-01-10T00:00:00Z',
  updated_at: '2026-12-11T00:00:00Z',
} as Employee;

const sampleFinalPayPeriod = {
  id: 404,
  company_id: 10,
  start_date: '2026-12-07',
  end_date: '2026-12-11',
  pay_date: '2026-12-14',
  status: 'calculated',
  run_purpose: 'final',
  parallel_run: false,
  includes_base_salary: false,
  includes_recurring_items: false,
} as PayPeriod;

const samplePreview: SeparationPreview = {
  employee: { id: 22, name: 'Ana Cruz', status: 'active', hire_date: '2026-01-10', termination_date: null },
  separation_kind: 'discharge',
  effective_date: '2026-12-11',
  can_record_separation: true,
  earned_time: {
    through: '2026-12-11',
    day_count: 5,
    hours: '40.0',
    unpaid_day_count: 5,
    after_separation_day_count: 1,
    after_separation_dates: ['2026-12-12'],
    note: 'Time earned on or before the separation date is still reviewed and paid after separation. Time after it needs an authorized rehire.',
  },
  open_work: { open_shift_count: 1, open_break_count: 1 },
  pending_reviews: { shift_count: 2, work_dates: ['2026-12-10', '2026-12-11'] },
  access_revocation: {
    kiosk_credential: 'active',
    employee_app: 'active',
    note: 'Separating ends kiosk and employee app access; the employee app stays read-only for a short former-worker window.',
  },
  final_pay_deadline: {
    rule_key: 'discharge_next_business_day',
    citation: '22 GCA § 3201(a)',
    summary: 'Due immediately; delivered by the end of the next Guam business day at the latest.',
    deadline_on: '2026-12-14',
    deadline_at: '2026-12-14T13:59:59.999999Z',
    basis: 'next_guam_business_day',
    ruleset_version: 'guam-22gca-3201-2026-12',
  },
  dispute_rule: {
    citation: '22 GCA § 3202',
    summary: 'Disputed wages: pay the conceded amount unconditionally and on time, notify the worker and the Director of Labor, and keep the rest open until it is resolved.',
  },
  rehearsal_only: true,
};

function calculatedRehearsal(overrides: Partial<FinalPayRehearsal> = {}): FinalPayRehearsal {
  return {
    id: 77,
    employee_id: 22,
    pay_period_id: 404,
    status: 'calculated',
    separation_kind: 'discharge',
    separated_on: '2026-12-11',
    last_worked_on: '2026-12-11',
    notice_given_at: null,
    rehearsal_only: true,
    disburses_money: false,
    deadline: {
      rule_key: 'discharge_next_business_day',
      citation: '22 GCA § 3201(a)',
      ruleset_version: 'guam-22gca-3201-2026-12',
      deadline_on: '2026-12-14',
      deadline_at: '2026-12-14T13:59:59.999999Z',
    },
    calculation: {
      earned_gross_cents: 80000,
      digest: 'a'.repeat(64),
      evidence: {
        item: { id: 9, gross_pay_cents: 80000, regular_hours: '40.0', overtime_hours: '0.0', pay_rate: '20.0' },
        days: [{ work_date: '2026-12-11', regular_hours: '8.0', overtime_hours: '0.0', daily_time_record_id: 1 }],
      },
    },
    delivery: null,
    events: [
      {
        id: 1,
        event_type: 'calculated',
        occurred_at: '2026-12-12T00:00:00Z',
        actor_id: 1,
        payload: { pay_period_id: 404, earned_gross_cents: 80000, separation_kind: 'discharge' },
      },
    ],
    created_at: '2026-12-12T00:00:00Z',
    ...overrides,
  };
}

describe('EmployeeFinalPayRehearsalPanel strict dark gate', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    envState.user = { id: 1, role: 'org_admin' };
    envState.isClient = false;
    envState.activeCompany = demoCompany();
    envState.hasClientAdminCapability = true;
    envState.supportToken = null;
    apiMocks.list.mockResolvedValue([]);
    apiMocks.listPayPeriods.mockResolvedValue({ pay_periods: [sampleFinalPayPeriod] });
  });

  it('denies real companies even when phone_clock_on is true, practice copies, phone-clock-off, non-admin roles, and View As', () => {
    const base = {
      company: demoCompany(),
      userRole: 'org_admin',
      hasClientAdminCapability: true,
      isClient: false,
      isImpersonated: false,
    };
    expect(canAccessFinalPayRehearsal(base)).toBe(true);
    // Real company with phone_clock_on = true -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ demo: false, phone_clock_on: true }) })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ demo: undefined, phone_clock_on: true }) })).toBe(false);
    // Practice copy / test workspace -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ test_workspace: true }) })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ payroll_environment: 'migration_rehearsal' }) })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ practice_portal: true }) })).toBe(false);
    // Phone clock off -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ phone_clock_on: false }) })).toBe(false);
    // Disallowed roles & missing capability -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'time_supervisor' })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'employee' })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'client', isClient: true })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'accountant', hasClientAdminCapability: false })).toBe(false);
    // Accountant WITH delegated client management capability is allowed on demo + phone_clock
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'accountant', hasClientAdminCapability: true })).toBe(true);
    // View As / impersonation -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, isImpersonated: true })).toBe(false);
  });

  it('renders nothing and makes zero API calls for a real company with phone clock ON', () => {
    envState.activeCompany = demoCompany({ demo: false, phone_clock_on: true });
    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    expect(container.firstChild).toBeNull();
    expect(apiMocks.list).not.toHaveBeenCalled();
    expect(apiMocks.listPayPeriods).not.toHaveBeenCalled();
  });

  it('renders nothing and makes zero API calls for time_supervisor or View As impersonation', () => {
    envState.user = { id: 9, role: 'time_supervisor' };
    const first = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    expect(first.container.firstChild).toBeNull();
    expect(apiMocks.list).not.toHaveBeenCalled();
    first.unmount();

    envState.user = { id: 1, role: 'org_admin' };
    envState.supportToken = 'view-as-token-123';
    const second = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    expect(second.container.firstChild).toBeNull();
    expect(apiMocks.list).not.toHaveBeenCalled();
  });

  it('fails closed cleanly without rendering errors on initial 404 module_switched_off or 403', async () => {
    apiMocks.list.mockRejectedValueOnce(new ApiError('Final pay rehearsal is switched off for this company.', 404, undefined, { code: 'module_switched_off' }));
    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await waitFor(() => expect(apiMocks.list).toHaveBeenCalledTimes(1));
    expect(container.firstChild).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
  });
});

describe('EmployeeFinalPayRehearsalPanel J5 workflows', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    envState.user = { id: 1, role: 'org_admin' };
    envState.isClient = false;
    envState.activeCompany = demoCompany();
    envState.hasClientAdminCapability = true;
    envState.supportToken = null;
    apiMocks.list.mockResolvedValue([]);
    apiMocks.listPayPeriods.mockResolvedValue({ pay_periods: [sampleFinalPayPeriod] });
  });

  it('renders the unmistakable rehearsal-only banner and runs read-only separation preview', async () => {
    apiMocks.previewSeparation.mockResolvedValueOnce(samplePreview);
    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);

    expect(await screen.findByText('Rehearsal only — does not move money')).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Effective separation date'), { target: { value: '2026-12-11' } });
    fireEvent.change(screen.getByLabelText('Preview separation kind'), { target: { value: 'discharge' } });
    fireEvent.click(screen.getByRole('button', { name: 'Run separation preview' }));

    await waitFor(() => expect(apiMocks.previewSeparation).toHaveBeenCalledWith(
      22,
      { effective_date: '2026-12-11', separation_kind: 'discharge' },
      10,
    ));

    const result = await screen.findByTestId('separation-preview-result');
    expect(within(result).getByText(/40\.0 hrs \(5 days\)/)).toBeTruthy();
    expect(within(result).getByText(/Post-separation work dates:.*Dec 12, 2026/)).toBeTruthy();
    expect(within(result).getByText(/1 open shift · 1 open break/)).toBeTruthy();
    expect(within(result).getByText(/2 waiting/)).toBeTruthy();
    expect(within(result).getByText('22 GCA § 3201(a)')).toBeTruthy();
    expect(within(result).getByText(/guam-22gca-3201-2026-12/)).toBeTruthy();
    expect(within(result).getByText(/Separating ends kiosk and employee app access/)).toBeTruthy();
  });

  it('creates a rehearsal and records timely delivery evidence with server-computed on_time badge', async () => {
    const created = calculatedRehearsal();
    const delivered = calculatedRehearsal({
      status: 'delivered',
      delivery: {
        method: 'paper_check',
        delivered_at: '2026-12-14T05:00:00Z',
        reference: 'CHK-1042',
        proof_reference: 'Receipt #14',
        on_time: true,
      },
      events: [
        ...(created.events ?? []),
        {
          id: 2,
          event_type: 'delivery_recorded',
          occurred_at: '2026-12-14T05:01:00Z',
          actor_id: 1,
          payload: { method: 'paper_check', on_time: true },
        },
      ],
    });
    apiMocks.create.mockResolvedValueOnce({ replayed: false, final_pay_rehearsal: created });
    apiMocks.recordDelivery.mockResolvedValueOnce(delivered);

    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByText('Rehearsal only — does not move money');

    fireEvent.click(screen.getByRole('button', { name: 'Create final-pay rehearsal' }));
    await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(
      22,
      { pay_period_id: 404, separation_kind: 'discharge', notice_given_at: undefined },
      10,
    ));

    const detail = await screen.findByTestId('selected-rehearsal-detail');
    expect(within(detail).getByText('Rehearsal only · Does not move money')).toBeTruthy();
    expect(within(detail).getByText('$800.00')).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Delivered at (Guam time)'), { target: { value: '2026-12-14T15:00' } });
    fireEvent.change(screen.getByLabelText('Delivery reference'), { target: { value: 'CHK-1042' } });
    fireEvent.change(screen.getByLabelText('Proof reference (optional)'), { target: { value: 'Receipt #14' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record delivery' }));

    await waitFor(() => expect(apiMocks.recordDelivery).toHaveBeenCalledWith(
      22,
      77,
      {
        method: 'paper_check',
        delivered_at: '2026-12-14T15:00:00+10:00',
        reference: 'CHK-1042',
        proof_reference: 'Receipt #14',
      },
      10,
    ));

    const deliverySummary = await screen.findByTestId('rehearsal-delivery-summary');
    expect(within(deliverySummary).getByText('On time')).toBeTruthy();
    expect(within(deliverySummary).getByText('CHK-1042')).toBeTruthy();
    expect(screen.getByText('Delivery recorded')).toBeTruthy();
  });

  it('walks a disputed wage rehearsal through open dispute, worker & GDOL notices, unconditional conceded payment, and resolution', async () => {
    const base = calculatedRehearsal();
    const disputed = calculatedRehearsal({
      status: 'disputed_open',
      dispute: {
        citation: '22 GCA § 3202',
        opened_at: '2026-12-14T01:00:00Z',
        total_claimed_cents: 100000,
        conceded_amount_cents: 80000,
        conceded_unconditional: true,
        disputed_open_amount_cents: 20000,
        open_amount_status: 'open',
        worker_notice: null,
        director_of_labor_notice: null,
        conceded_payment: null,
        compliance: { missing: ['worker_notice', 'director_of_labor_notice', 'conceded_wages_paid'], conceded_paid_on_time: null, complete: false },
        resolution: null,
      },
      events: [
        ...(base.events ?? []),
        { id: 2, event_type: 'dispute_opened', occurred_at: '2026-12-14T01:00:00Z', actor_id: 1, payload: { total_claimed_cents: 100000, conceded_amount_cents: 80000, disputed_open_amount_cents: 20000 } },
      ],
    });
    const afterWorkerNotice: FinalPayRehearsal = {
      ...disputed,
      dispute: {
        ...disputed.dispute!,
        worker_notice: { recorded_at: '2026-12-14T02:00:00Z', reference: 'Letter-Worker-1' },
        compliance: { missing: ['director_of_labor_notice', 'conceded_wages_paid'], conceded_paid_on_time: null, complete: false },
      },
      events: [
        ...(disputed.events ?? []),
        { id: 3, event_type: 'worker_notice_recorded', occurred_at: '2026-12-14T02:00:00Z', actor_id: 1, payload: { reference: 'Letter-Worker-1' } },
      ],
    };
    const afterGdolNotice: FinalPayRehearsal = {
      ...afterWorkerNotice,
      dispute: {
        ...afterWorkerNotice.dispute!,
        director_of_labor_notice: { recorded_at: '2026-12-14T02:15:00Z', reference: 'Letter-GDOL-1' },
        compliance: { missing: ['conceded_wages_paid'], conceded_paid_on_time: null, complete: false },
      },
      events: [
        ...(afterWorkerNotice.events ?? []),
        { id: 4, event_type: 'director_notice_recorded', occurred_at: '2026-12-14T02:15:00Z', actor_id: 1, payload: { reference: 'Letter-GDOL-1' } },
      ],
    };
    const afterConcededPayment: FinalPayRehearsal = {
      ...afterGdolNotice,
      dispute: {
        ...afterGdolNotice.dispute!,
        conceded_payment: {
          method: 'paper_check',
          delivered_at: '2026-12-14T03:00:00Z',
          reference: 'CHK-2001',
          proof_reference: null,
          on_time: true,
        },
        compliance: { missing: [], conceded_paid_on_time: true, complete: true },
      },
      events: [
        ...(afterGdolNotice.events ?? []),
        { id: 5, event_type: 'conceded_payment_recorded', occurred_at: '2026-12-14T03:00:00Z', actor_id: 1, payload: { amount_cents: 80000, on_time: true } },
      ],
    };
    const resolved: FinalPayRehearsal = {
      ...afterConcededPayment,
      status: 'resolved',
      dispute: {
        ...afterConcededPayment.dispute!,
        open_amount_status: 'resolved',
        resolution: {
          kind: 'paid_in_full',
          note: 'Remaining disputed wages paid after payroll audit.',
          reference: 'Case 55',
          resolved_at: '2026-12-15T01:00:00Z',
        },
      },
      events: [
        ...(afterConcededPayment.events ?? []),
        { id: 6, event_type: 'resolved', occurred_at: '2026-12-15T01:00:00Z', actor_id: 1, payload: { resolution_kind: 'paid_in_full', reference: 'Case 55' } },
      ],
    };

    apiMocks.list.mockResolvedValueOnce([base]);
    apiMocks.get.mockResolvedValueOnce(base);
    apiMocks.openDispute.mockResolvedValueOnce(disputed);
    apiMocks.recordNotice.mockResolvedValueOnce(afterWorkerNotice).mockResolvedValueOnce(afterGdolNotice);
    apiMocks.recordConcededPayment.mockResolvedValueOnce(afterConcededPayment);
    apiMocks.resolveDispute.mockResolvedValueOnce(resolved);

    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByTestId('selected-rehearsal-detail');

    // Switch to Open wage dispute tab
    fireEvent.click(screen.getByRole('tab', { name: 'Open wage dispute' }));
    fireEvent.change(screen.getByLabelText('Total claimed ($)'), { target: { value: '1000.00' } });
    fireEvent.change(screen.getByLabelText('Conceded amount ($)'), { target: { value: '800.00' } });
    fireEvent.click(screen.getByRole('button', { name: 'Open wage dispute' }));

    await waitFor(() => expect(apiMocks.openDispute).toHaveBeenCalledWith(
      22,
      77,
      {
        total_claimed_cents: 100000,
        conceded_amount_cents: 80000,
        unconditional: true,
        release_required: false,
      },
      10,
    ));

    // Record Worker notice
    const disputeSection = await screen.findByTestId('rehearsal-dispute-section');
    expect(within(disputeSection).getByText('$200.00')).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Notice recorded at (Guam time)'), { target: { value: '2026-12-14T12:00' } });
    fireEvent.change(screen.getByLabelText('Notice reference'), { target: { value: 'Letter-Worker-1' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record notice' }));

    await waitFor(() => expect(apiMocks.recordNotice).toHaveBeenCalledWith(
      22,
      77,
      { recipient: 'worker', recorded_at: '2026-12-14T12:00:00+10:00', reference: 'Letter-Worker-1' },
      10,
    ));

    // Notice recipient automatically advances to director_of_labor
    fireEvent.change(screen.getByLabelText('Notice recorded at (Guam time)'), { target: { value: '2026-12-14T12:15' } });
    fireEvent.change(screen.getByLabelText('Notice reference'), { target: { value: 'Letter-GDOL-1' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record notice' }));

    await waitFor(() => expect(apiMocks.recordNotice).toHaveBeenLastCalledWith(
      22,
      77,
      { recipient: 'director_of_labor', recorded_at: '2026-12-14T12:15:00+10:00', reference: 'Letter-GDOL-1' },
      10,
    ));

    // Record unconditional conceded payment
    fireEvent.change(screen.getByLabelText('Conceded payment delivered at (Guam time)'), { target: { value: '2026-12-14T13:00' } });
    fireEvent.change(screen.getByLabelText('Conceded payment reference'), { target: { value: 'CHK-2001' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record conceded payment' }));

    await waitFor(() => expect(apiMocks.recordConcededPayment).toHaveBeenCalledWith(
      22,
      77,
      {
        amount_cents: 80000,
        method: 'paper_check',
        delivered_at: '2026-12-14T13:00:00+10:00',
        reference: 'CHK-2001',
        proof_reference: undefined,
        unconditional: true,
        release_required: false,
      },
      10,
    ));

    // Record explicit resolution
    fireEvent.change(screen.getByLabelText('Resolution reference'), { target: { value: 'Case 55' } });
    fireEvent.change(screen.getByLabelText('Resolution note (10–1000 characters)'), {
      target: { value: 'Remaining disputed wages paid after payroll audit.' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Record resolution' }));

    await waitFor(() => expect(apiMocks.resolveDispute).toHaveBeenCalledWith(
      22,
      77,
      {
        resolution_kind: 'paid_in_full',
        reference: 'Case 55',
        note: 'Remaining disputed wages paid after payroll audit.',
      },
      10,
    ));

    const resolutionSummary = await screen.findByTestId('rehearsal-resolution-summary');
    expect(within(resolutionSummary).getByText('Resolution: Paid in full')).toBeTruthy();
    expect(within(resolutionSummary).getByText('Reference: Case 55')).toBeTruthy();
    const history = screen.getByLabelText('Rehearsal event history');
    expect(within(history).getByText('Dispute resolved')).toBeTruthy();
    expect(within(history).getByText('Conceded payment recorded')).toBeTruthy();
    expect(within(history).getByText('Worker notice recorded')).toBeTruthy();
    expect(within(history).getByText('Director of Labor notice recorded')).toBeTruthy();
  });

  it('surfaces 422 validation errors plainly without crashing and hides on runtime 404 module_switched_off', async () => {
    const base = calculatedRehearsal();
    apiMocks.list.mockResolvedValueOnce([base]);
    apiMocks.get.mockResolvedValueOnce(base);
    apiMocks.openDispute.mockRejectedValueOnce(
      new ApiError(
        'Conceded wages must be paid unconditionally, with no release, waiver or other condition attached.',
        422,
        undefined,
        { code: 'conditional_payment_refused' },
      ),
    );

    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByTestId('selected-rehearsal-detail');

    fireEvent.click(screen.getByRole('tab', { name: 'Open wage dispute' }));
    fireEvent.change(screen.getByLabelText('Total claimed ($)'), { target: { value: '1000.00' } });
    fireEvent.change(screen.getByLabelText('Conceded amount ($)'), { target: { value: '800.00' } });
    fireEvent.click(screen.getByLabelText('Requires a release or waiver (server refuses conditional payments)'));
    fireEvent.click(screen.getByRole('button', { name: 'Open wage dispute' }));

    expect(await screen.findByRole('alert')).toHaveProperty(
      'textContent',
      expect.stringContaining('Conceded wages must be paid unconditionally'),
    );

    // If the switch is turned off mid-session, fail closed cleanly
    apiMocks.previewSeparation.mockRejectedValueOnce(
      new ApiError('Final pay rehearsal is switched off for this company.', 404, undefined, { code: 'module_switched_off' }),
    );
    fireEvent.click(screen.getByRole('button', { name: 'Run separation preview' }));

    await waitFor(() => expect(container.firstChild).toBeNull());
  });
});
