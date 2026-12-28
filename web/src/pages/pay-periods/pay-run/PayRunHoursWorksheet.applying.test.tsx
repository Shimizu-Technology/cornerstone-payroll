// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { PayRunHoursWorksheet } from './PayRunHoursWorksheet';
import { nativeTimePayApi, type NativeTimePayAvailability } from '@/services/native-time-pay';
import { nativeHoursPreviewApi } from '@/services/native-hours-preview';

vi.mock('@/services/native-time-pay', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/native-time-pay')>()),
  nativeTimePayApi: { getAvailability: vi.fn(), apply: vi.fn() },
}));

vi.mock('@/services/native-hours-preview', () => ({
  nativeHoursPreviewApi: { getPreview: vi.fn(), generatePreview: vi.fn() },
}));

const DIGEST = 'abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890';

const enabled: NativeTimePayAvailability = {
  enabled: true,
  reason: null,
  message: null,
  authorization: { id: 3, starts_on: '2026-12-06', ends_on: null },
  latest_application: null,
};

const application = {
  id: 9, manifest_digest: DIGEST, source_digest: 'f'.repeat(64), employee_count: 1, day_count: 5,
  applied_at: '2026-12-20T00:30:00Z', applied_by_name: 'Rosa Admin', lines: [],
};

type LoadResult = 'loaded' | 'superseded' | 'failed';

function worksheetProps(loadPayPeriod: () => Promise<LoadResult>) {
  return {
    additionalEmployeeIds: new Set<number>(),
    bonusEdits: {},
    bonusMap: {},
    companyId: 1,
    currentPath: '/companies/1/pay-runs/42',
    departmentFilter: 'all',
    departmentOptions: [],
    displayEmployeesForHours: [],
    employeeTypeFilter: 'all' as const,
    employees: [],
    employmentGroupKey: () => 'w2' as const,
    employmentGroupLabel: () => 'W-2 Employees' as const,
    employmentGroupTone: () => ({ row: '', text: '' }),
    estimateWorksheetGross: () => 0,
    hoursMap: {},
    hasStagedWorksheetChanges: false,
    hoursSortBy: 'name' as const,
    hoursSortDirection: 'asc' as const,
    hoursTableOpen: true,
    isCalculated: false,
    isDraft: true,
    loadPayPeriod,
    loansMap: {},
    namedLoanDrafts: {},
    namedLoanOptions: [],
    payPeriod: {
      id: 42,
      company_id: 1,
      run_purpose: 'regular',
      native_hours_preview_available: true,
      native_time_pay_available: true,
      excluded_employee_ids: [],
    } as never,
    payrollFieldAssignmentLookup: new Map(),
    payrollFieldDrafts: {},
    payrollItemByEmployeeId: new Map(),
    payrollItems: [],
    resetPayrollFieldDraft: vi.fn(),
    retainedRetirementEntries: [],
    salaryOverrideMap: {},
    searchTerm: '',
    setBonusEdits: vi.fn(),
    setBonusMap: vi.fn(),
    setDepartmentFilter: vi.fn(),
    setEmployeeTypeFilter: vi.fn(),
    setHoursSortBy: vi.fn(),
    setHoursSortDirection: vi.fn(),
    setHoursTableOpen: vi.fn(),
    setNamedLoanDrafts: vi.fn(),
    setSearchTerm: vi.fn(),
    setShowPayrollFields: vi.fn(),
    setShowTipsLoans: vi.fn(),
    showPayrollFields: false,
    showTipsLoans: false,
    tipsLoansVisibilityModeRef: { current: 'auto' as const },
    tipsMap: {},
    tipsPaidOutMap: {},
    updateHours: vi.fn(),
    updateLoan: vi.fn(),
    updatePayrollFieldDraft: vi.fn(),
    updateSalaryOverride: vi.fn(),
    updateTip: vi.fn(),
    updateTipsPaidOut: vi.fn(),
    updateWageRateHours: vi.fn(),
    restoreSavedHours: vi.fn(),
    worksheetDraftBar: null,
    hasUnsavedWorksheetChanges: false,
    worksheetPayrollFields: [],
  };
}

describe('PayRunHoursWorksheet while Payroll time is applied', () => {
  beforeEach(() => {
    vi.mocked(nativeTimePayApi.getAvailability).mockResolvedValue(enabled);
    vi.mocked(nativeHoursPreviewApi.getPreview).mockResolvedValue({
      adapter_key: 'native_clock_preview', preview_only: true, payable: false, authority_level: 'preview_only', demo_only: true,
      persisted: false, company_id: 1, pay_period_id: 42, pay_period_start_date: '2026-12-06', pay_period_end_date: '2026-12-19',
      timezone: 'Pacific/Guam',
      manifest: {
        manifest_version: 4, manifest_digest: DIGEST, projected_day_count: 0, pending_projection_day_count: 0, held_day_count: 0,
        daily_time_record_revisions: [], boundary_workweek_revisions: [], pending_projection_days: [], held_days: [],
        generated_at: '2026-12-20T00:00:00Z',
      },
      employees: [],
    });
  });

  afterEach(() => {
    cleanup();
    vi.clearAllMocks();
  });

  it('takes no worksheet edits from the apply until the reload after it has finished', async () => {
    let finishApply: (value: Awaited<ReturnType<typeof nativeTimePayApi.apply>>) => void = () => {};
    vi.mocked(nativeTimePayApi.apply).mockReturnValue(new Promise((resolve) => { finishApply = resolve; }));
    let finishReload: () => void = () => {};
    const loadPayPeriod = vi.fn(() => new Promise<LoadResult>((resolve) => { finishReload = () => resolve('loaded'); }));
    render(<PayRunHoursWorksheet {...worksheetProps(loadPayPeriod)} />);
    const worksheet = screen.getByRole('group', { name: 'Hours worksheet' }) as HTMLFieldSetElement;
    expect(worksheet.disabled).toBe(false);
    const button = await screen.findByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));

    fireEvent.click(button);
    await waitFor(() => expect(worksheet.disabled).toBe(true));

    finishApply({ replayed: false, application, native_time_pay: { ...enabled, latest_application: application } });
    await waitFor(() => expect(loadPayPeriod).toHaveBeenCalledWith(42, true));
    expect(worksheet.disabled).toBe(true);

    finishReload();
    await waitFor(() => expect(worksheet.disabled).toBe(false));
  });

  it('opens the worksheet again when the apply fails', async () => {
    vi.mocked(nativeTimePayApi.apply).mockRejectedValue(new Error('Payroll time was not applied.'));
    const loadPayPeriod = vi.fn(async (): Promise<LoadResult> => 'loaded');
    render(<PayRunHoursWorksheet {...worksheetProps(loadPayPeriod)} />);
    const worksheet = screen.getByRole('group', { name: 'Hours worksheet' }) as HTMLFieldSetElement;
    const button = await screen.findByRole('button', { name: 'Apply Payroll time' });
    await waitFor(() => expect((button as HTMLButtonElement).disabled).toBe(false));

    fireEvent.click(button);

    expect(await screen.findByText('Payroll time was not applied.')).toBeTruthy();
    expect(worksheet.disabled).toBe(false);
    expect(loadPayPeriod).not.toHaveBeenCalled();
  });
});
