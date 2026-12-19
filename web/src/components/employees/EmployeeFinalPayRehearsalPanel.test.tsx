// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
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
  isClerkImpersonating: false,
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
    isClerkImpersonating: envState.isClerkImpersonating,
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
    final_pay_rehearsal_enabled: true,
    test_workspace: false,
    phone_clock_on: true,
    workspace_can_write: true,
    client_capabilities: ['manage_client_administration'],
    ...overrides,
  };
}

// An active real client whose admin turned on Final pay rehearsal.
function realCompany(overrides: Partial<CompanyListItem> = {}): CompanyListItem {
  return demoCompany({ name: 'Sample Client', demo: false, final_pay_rehearsal_enabled: false, final_pay_rehearsal_on: true, ...overrides });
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
  cycle: 'regular',
  correction_status: null,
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

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

describe('EmployeeFinalPayRehearsalPanel strict dark gate', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    envState.user = { id: 1, role: 'org_admin' };
    envState.isClient = false;
    envState.isClerkImpersonating = false;
    envState.activeCompany = demoCompany();
    envState.hasClientAdminCapability = true;
    envState.supportToken = null;
    apiMocks.list.mockResolvedValue([]);
    apiMocks.listPayPeriods.mockResolvedValue({ pay_periods: [sampleFinalPayPeriod] });
  });

  it('opens for an active real company only with Final pay rehearsal and the phone clock both on', () => {
    const allowed = (company: CompanyListItem, overrides = {}) => canAccessFinalPayRehearsal({
      company, userRole: 'org_admin', hasClientAdminCapability: true, isClient: false, isImpersonated: false, ...overrides,
    });
    expect(allowed(realCompany())).toBe(true);
    // Switch off or not sent, whatever else is on
    expect(allowed(realCompany({ final_pay_rehearsal_on: false, cutoff_controls_on: true, clock_rules_on: true }))).toBe(false);
    expect(allowed(realCompany({ final_pay_rehearsal_on: undefined }))).toBe(false);
    expect(allowed(realCompany({ final_pay_rehearsal_on: undefined, final_pay_rehearsal_enabled: true }))).toBe(false);
    expect(allowed(realCompany({ phone_clock_on: false }))).toBe(false);
    expect(allowed(realCompany({ active: false }))).toBe(false);
    expect(allowed(realCompany({ demo: undefined }))).toBe(false);
    // The switch never opens a legacy demo, a practice copy or a practice portal
    expect(allowed(realCompany({ demo: true }))).toBe(false);
    expect(allowed(realCompany({ test_workspace: true }))).toBe(false);
    expect(allowed(realCompany({ payroll_environment: 'migration_rehearsal', test_workspace: undefined }))).toBe(false);
    expect(allowed(realCompany({ practice_portal: true }))).toBe(false);
    expect(allowed(realCompany({ workspace_can_write: false }))).toBe(false);
    // Same people as on a demo company
    expect(allowed(realCompany(), { userRole: 'time_supervisor' })).toBe(false);
    expect(allowed(realCompany(), { userRole: 'client', isClient: true })).toBe(false);
    expect(allowed(realCompany(), { hasClientAdminCapability: false })).toBe(false);
    expect(allowed(realCompany(), { isImpersonated: true })).toBe(false);
  });

  it('shows an opted-in real company the rehearsal-only notice without any demo wording', async () => {
    envState.activeCompany = realCompany();
    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    const note = await screen.findByRole('note');
    expect(note.textContent).toContain('Rehearsal only — does not move money');
    expect(note.textContent).toContain('Records separation checks and final-pay rehearsal evidence for this client. It never changes payroll, disburses wages');
    expect(screen.getByRole('button', { name: 'Create final-pay rehearsal' })).toBeTruthy();
    expect(container.textContent).not.toMatch(/demo/i);
  });

  it('keeps demo wording off the load-error card of a real company', async () => {
    envState.activeCompany = realCompany();
    apiMocks.list.mockRejectedValueOnce(new ApiError('Temporary outage', 500));
    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    expect(await screen.findByRole('alert')).toBeTruthy();
    expect(screen.getByText('Rehearsal only')).toBeTruthy();
    expect(container.textContent).not.toMatch(/demo/i);
  });

  it('still labels a demo company as a demo', async () => {
    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    expect((await screen.findByRole('note')).textContent).toContain('in this demo workspace only');
    expect(screen.getByText('Demo company')).toBeTruthy();
  });

  it('denies real companies, legacy demos, practice copies, phone-clock-off, non-admin roles, read-only, and impersonation', () => {
    const base = {
      company: demoCompany(),
      userRole: 'org_admin',
      hasClientAdminCapability: true,
      isClient: false,
      isImpersonated: false,
    };
    expect(canAccessFinalPayRehearsal(base)).toBe(true);
    // Real company with only the phone clock on -> not allowed
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ demo: false, final_pay_rehearsal_enabled: false, phone_clock_on: true }) })).toBe(false);
    // Legacy demo (demo: true, final_pay_rehearsal_enabled: false) -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ demo: true, final_pay_rehearsal_enabled: false, phone_clock_on: true }) })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ final_pay_rehearsal_enabled: undefined }) })).toBe(false);
    // Practice copy / test workspace -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ test_workspace: true }) })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ payroll_environment: 'migration_rehearsal' }) })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ practice_portal: true }) })).toBe(false);
    // Phone clock off -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ phone_clock_on: false }) })).toBe(false);
    // Disallowed roles & missing capability / write permission -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'time_supervisor' })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'employee' })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'client', isClient: true })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'accountant', hasClientAdminCapability: false })).toBe(false);
    expect(canAccessFinalPayRehearsal({ ...base, company: demoCompany({ workspace_can_write: false }) })).toBe(false);
    // Accountant WITH delegated client management capability is allowed on eligible demo + phone_clock
    expect(canAccessFinalPayRehearsal({ ...base, userRole: 'accountant', hasClientAdminCapability: true })).toBe(true);
    // Impersonation (View As or Clerk act) -> NEVER allowed
    expect(canAccessFinalPayRehearsal({ ...base, isImpersonated: true })).toBe(false);
  });

  it.each([
    {
      label: 'real company with Final pay rehearsal OFF and every other time switch on',
      setup: () => { envState.activeCompany = realCompany({ final_pay_rehearsal_on: false, cutoff_controls_on: true, clock_rules_on: true }); },
    },
    {
      label: 'inactive real company with Final pay rehearsal ON',
      setup: () => { envState.activeCompany = realCompany({ active: false }); },
    },
    {
      label: 'legacy demo company with the Final pay rehearsal switch ON',
      setup: () => { envState.activeCompany = realCompany({ demo: true }); },
    },
    {
      label: 'practice copy with the Final pay rehearsal switch ON',
      setup: () => { envState.activeCompany = realCompany({ test_workspace: true, payroll_environment: 'migration_rehearsal' }); },
    },
    {
      label: 'real company with phone clock ON',
      setup: () => { envState.activeCompany = demoCompany({ demo: false, final_pay_rehearsal_enabled: false, phone_clock_on: true }); },
    },
    {
      label: 'legacy demo company (demo: true, final_pay_rehearsal_enabled: false)',
      setup: () => { envState.activeCompany = demoCompany({ demo: true, final_pay_rehearsal_enabled: false, phone_clock_on: true }); },
    },
    {
      label: 'practice copy',
      setup: () => { envState.activeCompany = demoCompany({ test_workspace: true, payroll_environment: 'migration_rehearsal', final_pay_rehearsal_enabled: false }); },
    },
    {
      label: 'demo company with phone clock OFF',
      setup: () => { envState.activeCompany = demoCompany({ phone_clock_on: false }); },
    },
    {
      label: 'time_supervisor role',
      setup: () => { envState.user = { id: 9, role: 'time_supervisor' }; },
    },
    {
      label: 'accountant without client management capability',
      setup: () => { envState.user = { id: 10, role: 'accountant' }; envState.hasClientAdminCapability = false; },
    },
    {
      label: 'client portal user',
      setup: () => { envState.user = { id: 11, role: 'client' }; envState.isClient = true; },
    },
    {
      label: 'read-only company (no write permission)',
      setup: () => { envState.activeCompany = demoCompany({ workspace_can_write: false }); },
    },
    {
      label: 'View As support session',
      setup: () => { envState.supportToken = 'view-as-token-123'; },
    },
    {
      label: 'Clerk act impersonation with no supportToken',
      setup: () => { envState.supportToken = null; envState.isClerkImpersonating = true; },
    },
  ])('renders nothing and fires zero API calls for $label', ({ setup }) => {
    setup();
    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    expect(container.firstChild).toBeNull();
    expect(apiMocks.list).not.toHaveBeenCalled();
    expect(apiMocks.listPayPeriods).not.toHaveBeenCalled();
    expect(apiMocks.get).not.toHaveBeenCalled();
  });

  it('fails closed cleanly without rendering errors on initial 404 module_switched_off', async () => {
    apiMocks.list.mockRejectedValueOnce(new ApiError('Final pay rehearsal is switched off for this company.', 404, undefined, { code: 'module_switched_off' }));
    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await waitFor(() => expect(apiMocks.list).toHaveBeenCalledTimes(1));
    expect(container.firstChild).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('fails closed cleanly without rendering errors on initial 403 list response', async () => {
    apiMocks.list.mockRejectedValueOnce(new ApiError('Authorization required.', 403, undefined, { code: 'forbidden' }));
    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await waitFor(() => expect(apiMocks.list).toHaveBeenCalledTimes(1));
    expect(container.firstChild).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('fails closed and clears state when payPeriodsApi.list returns 403 or 404 module_switched_off while rehearsals list succeeds', async () => {
    const base = calculatedRehearsal();
    apiMocks.list.mockResolvedValueOnce([base]);
    apiMocks.listPayPeriods.mockRejectedValueOnce(new ApiError('Authorization required.', 403, undefined, { code: 'forbidden' }));
    const first = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await waitFor(() => expect(apiMocks.listPayPeriods).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(first.container.firstChild).toBeNull());
    expect(screen.queryByTestId('selected-rehearsal-detail')).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
    first.unmount();

    apiMocks.list.mockResolvedValueOnce([base]);
    apiMocks.listPayPeriods.mockRejectedValueOnce(new ApiError('Module switched off.', 404, undefined, { code: 'module_switched_off' }));
    const second = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await waitFor(() => expect(apiMocks.listPayPeriods).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(second.container.firstChild).toBeNull());
    expect(screen.queryByTestId('selected-rehearsal-detail')).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
    second.unmount();
  });

  it.each([
    {
      label: 'list 500 + payPeriods 403',
      listError: () => new ApiError('Server error', 500),
      periodsError: () => new ApiError('Authorization required.', 403, undefined, { code: 'forbidden' }),
    },
    {
      label: 'list 403 + payPeriods 500',
      listError: () => new ApiError('Authorization required.', 403, undefined, { code: 'forbidden' }),
      periodsError: () => new ApiError('Server error', 500),
    },
    {
      label: 'list 500 + payPeriods 404 module_switched_off',
      listError: () => new ApiError('Server error', 500),
      periodsError: () => new ApiError('Module switched off.', 404, undefined, { code: 'module_switched_off' }),
    },
  ])('fails closed after both startup requests settle for mixed denial ($label)', async ({ listError, periodsError }) => {
    const listDeferred = deferred<FinalPayRehearsal[]>();
    const periodsDeferred = deferred<{ pay_periods: PayPeriod[] }>();
    apiMocks.list.mockReturnValueOnce(listDeferred.promise);
    apiMocks.listPayPeriods.mockReturnValueOnce(periodsDeferred.promise);

    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await waitFor(() => {
      expect(apiMocks.list).toHaveBeenCalledTimes(1);
      expect(apiMocks.listPayPeriods).toHaveBeenCalledTimes(1);
    });

    await act(async () => {
      listDeferred.reject(listError());
      periodsDeferred.reject(periodsError());
      await Promise.resolve();
      await Promise.resolve();
    });

    expect(container.firstChild).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Run separation preview' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Create final-pay rehearsal' })).toBeNull();
  });

  it('renders only a load-error card with Retry and hides all workflow forms on initial list or detail 500', async () => {
    // 1) Initial list 500 -> error state, zero workflow controls, Retry recovers
    apiMocks.list.mockRejectedValueOnce(new ApiError('Temporary outage', 500));
    const first = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('Temporary outage'));
    expect(screen.queryByRole('button', { name: 'Run separation preview' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Create final-pay rehearsal' })).toBeNull();
    expect(screen.queryByTestId('selected-rehearsal-detail')).toBeNull();

    apiMocks.list.mockResolvedValueOnce([]);
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('button', { name: 'Run separation preview' })).toBeTruthy();
    first.unmount();

    // 2) Initial list succeeds with items, initial detail 500 -> error state, NO fallback to list row
    const base = calculatedRehearsal();
    apiMocks.list.mockResolvedValueOnce([base]);
    apiMocks.get.mockRejectedValueOnce(new ApiError('Detail read failed', 500));
    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('Detail read failed'));
    expect(screen.queryByRole('button', { name: 'Run separation preview' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Create final-pay rehearsal' })).toBeNull();
    expect(screen.queryByTestId('selected-rehearsal-detail')).toBeNull();
  });

  it('keeps panel hidden until initial detail completes and fails closed on initial detail 403', async () => {
    const base = calculatedRehearsal();
    const detailDeferred = deferred<FinalPayRehearsal>();
    apiMocks.list.mockResolvedValueOnce([base]);
    apiMocks.get.mockReturnValueOnce(detailDeferred.promise);

    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(22, 77, 10, expect.any(AbortSignal)));
    // Must NOT flash restricted UI while initial detail read is still pending
    expect(container.firstChild).toBeNull();

    await act(async () => {
      detailDeferred.reject(new ApiError('Authorization required.', 403, undefined, { code: 'forbidden' }));
      await Promise.resolve();
    });

    await waitFor(() => expect(container.firstChild).toBeNull());
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('fails closed and clears restricted state on runtime 403 during detail load, preview, and mutation', async () => {
    const r1 = calculatedRehearsal({ id: 77, pay_period_id: 404 });
    const r2 = calculatedRehearsal({ id: 78, pay_period_id: 405 });

    // 1) Runtime 403 during detail switch
    apiMocks.list.mockResolvedValueOnce([r1, r2]);
    apiMocks.get.mockResolvedValueOnce(r2).mockRejectedValueOnce(new ApiError('Forbidden', 403, undefined, { code: 'forbidden' }));
    const first = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByTestId('selected-rehearsal-detail');
    fireEvent.click(screen.getByRole('button', { name: 'Inspect rehearsal #77' }));
    await waitFor(() => expect(first.container.firstChild).toBeNull());
    first.unmount();

    // 2) Runtime 403 during preview
    apiMocks.list.mockResolvedValueOnce([r1]);
    apiMocks.get.mockResolvedValueOnce(r1);
    apiMocks.previewSeparation.mockRejectedValueOnce(new ApiError('Forbidden', 403, undefined, { code: 'forbidden' }));
    const second = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByTestId('selected-rehearsal-detail');
    fireEvent.click(screen.getByRole('button', { name: 'Run separation preview' }));
    await waitFor(() => expect(second.container.firstChild).toBeNull());
    second.unmount();

    // 3) Runtime 403 during mutation (delivery)
    apiMocks.list.mockResolvedValueOnce([r1]);
    apiMocks.get.mockResolvedValueOnce(r1);
    apiMocks.recordDelivery.mockRejectedValueOnce(new ApiError('Access revoked', 403, undefined, { code: 'company_context_unavailable' }));
    const third = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByTestId('selected-rehearsal-detail');
    fireEvent.change(screen.getByLabelText('Delivery reference'), { target: { value: 'CHK-900' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record delivery' }));
    await waitFor(() => expect(third.container.firstChild).toBeNull());
    third.unmount();
  });
});

describe('EmployeeFinalPayRehearsalPanel J5 workflows & edge cases', () => {
  afterEach(cleanup);

  beforeEach(() => {
    vi.clearAllMocks();
    envState.user = { id: 1, role: 'org_admin' };
    envState.isClient = false;
    envState.isClerkImpersonating = false;
    envState.activeCompany = demoCompany();
    envState.hasClientAdminCapability = true;
    envState.supportToken = null;
    apiMocks.list.mockResolvedValue([]);
    apiMocks.listPayPeriods.mockResolvedValue({ pay_periods: [sampleFinalPayPeriod] });
  });

  it('filters final pay periods to regular-cycle non-correction calculated/approved/committed final runs', async () => {
    apiMocks.listPayPeriods.mockResolvedValueOnce({
      pay_periods: [
        sampleFinalPayPeriod,
        { ...sampleFinalPayPeriod, id: 405, cycle: 'supplemental' },
        { ...sampleFinalPayPeriod, id: 406, correction_status: 'voided' },
        { ...sampleFinalPayPeriod, id: 407, correction_status: 'correction' },
        { ...sampleFinalPayPeriod, id: 408, parallel_run: true },
        { ...sampleFinalPayPeriod, id: 409, status: 'draft' },
        { ...sampleFinalPayPeriod, id: 410, run_purpose: 'regular' },
        { ...sampleFinalPayPeriod, id: 411, status: 'committed' },
      ],
    });

    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    const select = await screen.findByLabelText('Final pay period');
    const optionValues = Array.from((select as HTMLSelectElement).options).map((option) => option.value);
    expect(optionValues).toEqual(['404', '411', '__manual__']);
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
      expect.any(AbortSignal),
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

  it('creates a rehearsal and records timely or late delivery evidence with server-computed on_time badge', async () => {
    const created = calculatedRehearsal();
    const lateDelivered = calculatedRehearsal({
      status: 'delivered',
      delivery: {
        method: 'paper_check',
        delivered_at: '2026-12-16T05:00:00Z',
        reference: 'CHK-1042',
        proof_reference: 'Receipt #14',
        on_time: false,
      },
      events: [
        ...(created.events ?? []),
        {
          id: 2,
          event_type: 'delivery_recorded',
          occurred_at: '2026-12-16T05:01:00Z',
          actor_id: 1,
          payload: { method: 'paper_check', on_time: false },
        },
      ],
    });
    apiMocks.create.mockResolvedValueOnce({ replayed: false, final_pay_rehearsal: created });
    apiMocks.recordDelivery.mockResolvedValueOnce(lateDelivered);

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

    fireEvent.change(screen.getByLabelText('Delivered at (Guam time)'), { target: { value: '2026-12-16T15:00' } });
    fireEvent.change(screen.getByLabelText('Delivery reference'), { target: { value: 'CHK-1042' } });
    fireEvent.change(screen.getByLabelText('Proof reference (optional)'), { target: { value: 'Receipt #14' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record delivery' }));

    await waitFor(() => expect(apiMocks.recordDelivery).toHaveBeenCalledWith(
      22,
      77,
      {
        method: 'paper_check',
        delivered_at: '2026-12-16T15:00:00+10:00',
        reference: 'CHK-1042',
        proof_reference: 'Receipt #14',
      },
      10,
    ));

    const deliverySummary = await screen.findByTestId('rehearsal-delivery-summary');
    expect(within(deliverySummary).getByText('Late')).toBeTruthy();
    expect(within(deliverySummary).getByText('CHK-1042')).toBeTruthy();
    expect(screen.getByText('Delivered late')).toBeTruthy();
  });

  it('walks a disputed wage rehearsal through notices, unconditional conceded payment, and resolution, plus late conceded copy', async () => {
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
    // Conceded payment delivered LATE -> missing is [], complete is false, conceded_paid_on_time is false
    const afterLateConcededPayment: FinalPayRehearsal = {
      ...afterGdolNotice,
      dispute: {
        ...afterGdolNotice.dispute!,
        conceded_payment: {
          method: 'paper_check',
          delivered_at: '2026-12-16T03:00:00Z',
          reference: 'CHK-2001',
          proof_reference: null,
          on_time: false,
        },
        compliance: { missing: [], conceded_paid_on_time: false, complete: false },
      },
      events: [
        ...(afterGdolNotice.events ?? []),
        { id: 5, event_type: 'conceded_payment_recorded', occurred_at: '2026-12-16T03:00:00Z', actor_id: 1, payload: { amount_cents: 80000, on_time: false } },
      ],
    };
    const resolved: FinalPayRehearsal = {
      ...afterLateConcededPayment,
      status: 'resolved',
      dispute: {
        ...afterLateConcededPayment.dispute!,
        open_amount_status: 'resolved',
        resolution: {
          kind: 'paid_in_full',
          note: 'Remaining disputed wages paid after payroll audit.',
          reference: 'Case 55',
          resolved_at: '2026-12-17T01:00:00Z',
        },
      },
      events: [
        ...(afterLateConcededPayment.events ?? []),
        { id: 6, event_type: 'resolved', occurred_at: '2026-12-17T01:00:00Z', actor_id: 1, payload: { resolution_kind: 'paid_in_full', reference: 'Case 55' } },
      ],
    };

    apiMocks.list.mockResolvedValueOnce([base]);
    apiMocks.get.mockResolvedValueOnce(base);
    apiMocks.openDispute.mockResolvedValueOnce(disputed);
    apiMocks.recordNotice.mockResolvedValueOnce(afterWorkerNotice).mockResolvedValueOnce(afterGdolNotice);
    apiMocks.recordConcededPayment.mockResolvedValueOnce(afterLateConcededPayment);
    apiMocks.resolveDispute.mockResolvedValueOnce(resolved);

    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByTestId('selected-rehearsal-detail');

    expect(screen.queryByRole('tablist')).toBeNull();
    const deliveryToggle = screen.getByRole('button', { name: 'Delivery evidence' });
    const disputeToggle = screen.getByRole('button', { name: 'Wage dispute' });
    expect(deliveryToggle.getAttribute('aria-pressed')).toBe('true');
    expect(disputeToggle.getAttribute('aria-pressed')).toBe('false');
    fireEvent.click(disputeToggle);
    expect(disputeToggle.getAttribute('aria-pressed')).toBe('true');

    fireEvent.change(screen.getByLabelText('Total claimed ($)'), { target: { value: '1,000.00' } });
    fireEvent.change(screen.getByLabelText('Conceded amount ($)'), { target: { value: '800.00' } });
    fireEvent.click(screen.getByRole('button', { name: 'Open wage dispute' }));

    await waitFor(() => expect(apiMocks.openDispute).toHaveBeenCalledWith(
      22,
      77,
      { total_claimed_cents: 100000, conceded_amount_cents: 80000, unconditional: true, release_required: false },
      10,
    ));

    const disputeSection = await screen.findByTestId('rehearsal-dispute-section');
    expect(within(disputeSection).getByText('Disputed open balance')).toBeTruthy();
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

    fireEvent.change(screen.getByLabelText('Notice recorded at (Guam time)'), { target: { value: '2026-12-14T12:15' } });
    fireEvent.change(screen.getByLabelText('Notice reference'), { target: { value: 'Letter-GDOL-1' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record notice' }));
    await waitFor(() => expect(apiMocks.recordNotice).toHaveBeenLastCalledWith(
      22,
      77,
      { recipient: 'director_of_labor', recorded_at: '2026-12-14T12:15:00+10:00', reference: 'Letter-GDOL-1' },
      10,
    ));

    fireEvent.change(screen.getByLabelText('Conceded payment delivered at (Guam time)'), { target: { value: '2026-12-16T13:00' } });
    fireEvent.change(screen.getByLabelText('Conceded payment reference'), { target: { value: 'CHK-2001' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record conceded payment' }));

    await waitFor(() => expect(apiMocks.recordConcededPayment).toHaveBeenCalledWith(
      22,
      77,
      {
        amount_cents: 80000,
        method: 'paper_check',
        delivered_at: '2026-12-16T13:00:00+10:00',
        reference: 'CHK-2001',
        proof_reference: undefined,
        unconditional: true,
        release_required: false,
      },
      10,
    ));

    // Verify late conceded payment copy NEVER says "0 step(s) remaining"
    expect(await screen.findByText('Missed statutory deadline (conceded payment late)')).toBeTruthy();
    expect(screen.queryByText(/0 step\(s\) remaining/)).toBeNull();
    expect(screen.getByText(/Conceded wages were delivered after the statutory deadline/)).toBeTruthy();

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
    expect(within(screen.getByTestId('rehearsal-dispute-section')).getByText('Original disputed amount')).toBeTruthy();
    expect(within(screen.getByTestId('rehearsal-dispute-section')).queryByText('Disputed open balance')).toBeNull();
    const history = screen.getByLabelText('Rehearsal event history');
    expect(within(history).getByText('Dispute resolved')).toBeTruthy();
  });

  it('supports a zero-conceded dispute without showing a conceded payment form', async () => {
    const zeroConceded = calculatedRehearsal({
      status: 'disputed_open',
      dispute: {
        citation: '22 GCA § 3202',
        opened_at: '2026-12-14T01:00:00Z',
        total_claimed_cents: 50000,
        conceded_amount_cents: 0,
        conceded_unconditional: true,
        disputed_open_amount_cents: 50000,
        open_amount_status: 'open',
        worker_notice: { recorded_at: '2026-12-14T02:00:00Z', reference: 'Worker-1' },
        director_of_labor_notice: { recorded_at: '2026-12-14T02:10:00Z', reference: 'GDOL-1' },
        conceded_payment: null,
        compliance: { missing: [], conceded_paid_on_time: null, complete: true },
        resolution: null,
      },
    });
    apiMocks.list.mockResolvedValueOnce([zeroConceded]);
    apiMocks.get.mockResolvedValueOnce(zeroConceded);

    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    const disputeSection = await screen.findByTestId('rehearsal-dispute-section');
    expect(within(disputeSection).getByText('Compliance complete')).toBeTruthy();
    expect(within(disputeSection).getByText('No conceded wages ($0.00)')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Record conceded payment' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Record resolution' })).toBeTruthy();
  });

  it('surfaces 422 and 409 API errors plainly without crashing and hides on runtime 404 module_switched_off', async () => {
    const base = calculatedRehearsal();
    apiMocks.list.mockResolvedValueOnce([base]);
    apiMocks.get.mockResolvedValueOnce(base);
    apiMocks.openDispute.mockRejectedValueOnce(
      new ApiError('Conceded wages must be paid unconditionally.', 422, undefined, { code: 'conditional_payment_refused' }),
    );
    apiMocks.create.mockRejectedValueOnce(
      new ApiError('This worker\'s final pay was already rehearsed for this payroll as a discharge.', 409, undefined, { code: 'rehearsal_exists' }),
    );

    const { container } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByTestId('selected-rehearsal-detail');

    fireEvent.click(screen.getByRole('button', { name: 'Wage dispute' }));
    fireEvent.change(screen.getByLabelText('Total claimed ($)'), { target: { value: '1000.00' } });
    fireEvent.change(screen.getByLabelText('Conceded amount ($)'), { target: { value: '800.00' } });
    fireEvent.click(screen.getByRole('button', { name: 'Open wage dispute' }));
    expect(await screen.findByText(/Conceded wages must be paid unconditionally/)).toBeTruthy();

    // Form-scoped error clears when editing an input in that form
    fireEvent.change(screen.getByLabelText('Total claimed ($)'), { target: { value: '1100.00' } });
    expect(screen.queryByText(/Conceded wages must be paid unconditionally/)).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Create final-pay rehearsal' }));
    expect(await screen.findByText(/already rehearsed/)).toBeTruthy();

    apiMocks.previewSeparation.mockRejectedValueOnce(
      new ApiError('Final pay rehearsal is switched off for this company.', 404, undefined, { code: 'module_switched_off' }),
    );
    fireEvent.click(screen.getByRole('button', { name: 'Run separation preview' }));
    await waitFor(() => expect(container.firstChild).toBeNull());
  });

  it('rejects malformed manual pay-period IDs like 1e2 and accepts valid decimal IDs like 100', async () => {
    apiMocks.listPayPeriods.mockResolvedValueOnce({ pay_periods: [] });
    const created = calculatedRehearsal({ id: 90, pay_period_id: 100 });
    apiMocks.create.mockResolvedValueOnce({ replayed: false, final_pay_rehearsal: created });

    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    const input = await screen.findByLabelText('Final pay period ID');

    fireEvent.change(input, { target: { value: '1e2' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create final-pay rehearsal' }));
    expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('positive whole-number pay period ID'));
    expect(apiMocks.create).not.toHaveBeenCalled();

    // Editing the input clears the form-scoped error
    fireEvent.change(input, { target: { value: '100' } });
    expect(screen.queryByRole('alert')).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Create final-pay rehearsal' }));
    await waitFor(() => expect(apiMocks.create).toHaveBeenCalledWith(
      22,
      { pay_period_id: 100, separation_kind: 'discharge', notice_given_at: undefined },
      10,
    ));
  });

  it('upserts fresher detail state into the rehearsals list on initial load and on Inspect', async () => {
    const staleRow1 = calculatedRehearsal({ id: 77, pay_period_id: 404, status: 'calculated' });
    const staleRow2 = calculatedRehearsal({ id: 78, pay_period_id: 405, status: 'calculated' });
    const freshRow2 = calculatedRehearsal({
      id: 78,
      pay_period_id: 405,
      status: 'delivered',
      delivery: { method: 'paper_check', delivered_at: '2026-12-14T05:00:00Z', reference: 'CHK-78', proof_reference: null, on_time: true },
    });
    const freshRow1 = calculatedRehearsal({
      id: 77,
      pay_period_id: 404,
      status: 'delivered',
      delivery: { method: 'paper_check', delivered_at: '2026-12-14T05:00:00Z', reference: 'CHK-77', proof_reference: null, on_time: true },
    });

    apiMocks.list.mockResolvedValueOnce([staleRow1, staleRow2]);
    apiMocks.get.mockResolvedValueOnce(freshRow2).mockResolvedValueOnce(freshRow1);

    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    const listRegion = await screen.findByLabelText('Recorded final-pay rehearsals');
    // Initial detail fetch updated row #78 in the list from Calculated -> Delivered
    expect(within(listRegion).getAllByText('Delivered')).toHaveLength(1);
    expect(within(listRegion).getAllByText('Calculated')).toHaveLength(1);

    // Inspecting row #77 updates row #77 in the list from Calculated -> Delivered
    fireEvent.click(screen.getByRole('button', { name: 'Inspect rehearsal #77' }));
    await waitFor(() => expect(within(listRegion).getAllByText('Delivered')).toHaveLength(2));
    expect(within(listRegion).queryByText('Calculated')).toBeNull();
  });

  it('clears rehearsal-specific form errors when creating and switching to a different rehearsal', async () => {
    const rehearsalA = calculatedRehearsal({ id: 77, pay_period_id: 404 });
    const rehearsalB = calculatedRehearsal({ id: 78, pay_period_id: 405 });
    apiMocks.list.mockResolvedValueOnce([rehearsalA]);
    apiMocks.get.mockResolvedValueOnce(rehearsalA);
    apiMocks.recordDelivery.mockRejectedValueOnce(
      new ApiError('Delivery cannot be earlier than the separation date.', 422, undefined, { code: 'delivery_before_separation' }),
    );
    apiMocks.create.mockResolvedValueOnce({ replayed: false, final_pay_rehearsal: rehearsalB });

    render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByText('Rehearsal #77 (Pay period #404)');

    // Trigger a failed delivery submission on rehearsal A
    fireEvent.change(screen.getByLabelText('Delivery reference'), { target: { value: 'CHK-BAD' } });
    fireEvent.click(screen.getByRole('button', { name: 'Record delivery' }));
    expect(await screen.findByText(/Delivery cannot be earlier than the separation date/)).toBeTruthy();

    // Create rehearsal B -> selected rehearsal switches to #78 and rehearsal A's delivery error is cleared
    fireEvent.click(screen.getByRole('button', { name: 'Create final-pay rehearsal' }));
    expect(await screen.findByText('Rehearsal #78 (Pay period #405)')).toBeTruthy();
    expect(screen.queryByText(/Delivery cannot be earlier than the separation date/)).toBeNull();
  });

  it('resets draft form fields on rehearsal switch, prevents out-of-order detail clobbering, ignores stale employee responses, and prevents double submission', async () => {
    const r1 = calculatedRehearsal({ id: 77, pay_period_id: 404, calculation: { earned_gross_cents: 80000, digest: 'a'.repeat(64), evidence: {} } });
    const r2 = calculatedRehearsal({ id: 78, pay_period_id: 405, calculation: { earned_gross_cents: 95000, digest: 'b'.repeat(64), evidence: {} } });

    const r1Deferred = deferred<FinalPayRehearsal>();
    apiMocks.list.mockResolvedValueOnce([r1, r2]);
    apiMocks.get.mockResolvedValueOnce(r2).mockReturnValueOnce(r1Deferred.promise);

    const { rerender } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await screen.findByTestId('selected-rehearsal-detail');

    // Type draft delivery reference on rehearsal #78
    const refInput = screen.getByLabelText('Delivery reference') as HTMLInputElement;
    fireEvent.change(refInput, { target: { value: 'STALE-REF-78' } });
    expect(refInput.value).toBe('STALE-REF-78');

    // Start loading rehearsal #77 -> controls become disabled while detail fetch is pending
    const inspect77 = screen.getByRole('button', { name: 'Inspect rehearsal #77' }) as HTMLButtonElement;
    fireEvent.click(inspect77);
    await waitFor(() => expect(inspect77.disabled).toBe(true));
    expect((screen.getByRole('button', { name: 'Record delivery' }) as HTMLButtonElement).disabled).toBe(true);

    // Resolve rehearsal #77 -> draft delivery reference resets to empty!
    await act(async () => {
      r1Deferred.resolve(r1);
      await Promise.resolve();
    });
    await waitFor(() => expect(screen.getByText('Rehearsal #77 (Pay period #404)')).toBeTruthy());
    expect((screen.getByLabelText('Delivery reference') as HTMLInputElement).value).toBe('');

    // Prevent double submission on rapid clicks during create
    const createDeferred = deferred<{ replayed: boolean; final_pay_rehearsal: FinalPayRehearsal }>();
    apiMocks.create.mockReturnValueOnce(createDeferred.promise);
    const createBtn = screen.getByRole('button', { name: 'Create final-pay rehearsal' });
    fireEvent.click(createBtn);
    fireEvent.click(createBtn);
    expect(apiMocks.create).toHaveBeenCalledTimes(1);

    // Switch employee while create is still pending -> stale response from employee 22 is ignored!
    const otherEmployee = { ...sampleEmployee, id: 99, first_name: 'Ben', last_name: 'Santos' } as Employee;
    const emp99Rehearsal = calculatedRehearsal({ id: 201, employee_id: 99, pay_period_id: 500 });
    apiMocks.list.mockResolvedValueOnce([emp99Rehearsal]);
    apiMocks.get.mockResolvedValueOnce(emp99Rehearsal);

    rerender(<EmployeeFinalPayRehearsalPanel employee={otherEmployee} companyId={10} />);

    // Resolve employee 22's late create response AFTER employee 99 mounted
    await act(async () => {
      createDeferred.resolve({ replayed: false, final_pay_rehearsal: r2 });
      await Promise.resolve();
    });

    expect(await screen.findByText('Rehearsal #201 (Pay period #500)')).toBeTruthy();
    expect(screen.queryByText('Rehearsal #78 (Pay period #405)')).toBeNull();
  });

  it('ignores an out-of-order initial detail response when switching employees before the first detail settles', async () => {
    const slowDetail = deferred<FinalPayRehearsal>();
    const emp22Rehearsal = calculatedRehearsal({ id: 77, employee_id: 22, pay_period_id: 404 });
    const emp99Rehearsal = calculatedRehearsal({ id: 305, employee_id: 99, pay_period_id: 600 });

    apiMocks.list.mockResolvedValueOnce([emp22Rehearsal]);
    apiMocks.get.mockReturnValueOnce(slowDetail.promise);

    const { rerender } = render(<EmployeeFinalPayRehearsalPanel employee={sampleEmployee} companyId={10} />);
    await waitFor(() => expect(apiMocks.get).toHaveBeenCalledWith(22, 77, 10, expect.any(AbortSignal)));

    const otherEmployee = { ...sampleEmployee, id: 99, first_name: 'Ben', last_name: 'Santos' } as Employee;
    apiMocks.list.mockResolvedValueOnce([emp99Rehearsal]);
    apiMocks.get.mockResolvedValueOnce(emp99Rehearsal);
    rerender(<EmployeeFinalPayRehearsalPanel employee={otherEmployee} companyId={10} />);

    expect(await screen.findByText('Rehearsal #305 (Pay period #600)')).toBeTruthy();

    // Now the earlier slow detail request for employee 22 resolves out of order
    await act(async () => {
      slowDetail.resolve(emp22Rehearsal);
      await Promise.resolve();
    });

    expect(screen.getByText('Rehearsal #305 (Pay period #600)')).toBeTruthy();
    expect(screen.queryByText('Rehearsal #77 (Pay period #404)')).toBeNull();
  });
});
