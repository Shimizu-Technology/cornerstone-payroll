// @vitest-environment jsdom
// docs/certified-payroll/CALCULATION_DESIGN.md §1.4 step 2: certified-calculated hours are read-only on the worksheet.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { PayRunHoursWorksheet } from './PayRunHoursWorksheet';
import { nativeTimePayApi, type NativeTimePayAvailability } from '@/services/native-time-pay';

vi.mock('@/services/native-time-pay', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/native-time-pay')>()),
  nativeTimePayApi: { getAvailability: vi.fn(), apply: vi.fn() },
}));

vi.mock('@/services/native-hours-preview', () => ({
  nativeHoursPreviewApi: { getPreview: vi.fn(), generatePreview: vi.fn() },
}));


const enabled: NativeTimePayAvailability = {
  enabled: true,
  reason: null,
  message: null,
  authorization: { id: 3, starts_on: '2026-12-06', ends_on: null },
  latest_application: null,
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

describe('PayRunHoursWorksheet with certified hours', () => {
  beforeEach(() => {
    vi.mocked(nativeTimePayApi.getAvailability).mockResolvedValue({ ...enabled, enabled: false });
  });

  afterEach(() => {
    cleanup();
    vi.clearAllMocks();
  });

  function renderWith(certified: boolean) {
    const employee = { id: 5, first_name: 'Joaquin', last_name: 'Cruz', employment_type: 'hourly', pay_rate: 15, pay_frequency: 'weekly',
      department_id: null } as never;
    const savedItem = { id: 21, employee_id: 5, pay_rate: 15, hours_worked: 40, overtime_hours: 0, certified_hours: certified } as never;
    const props = worksheetProps(vi.fn(async () => 'loaded' as LoadResult));
    render(<MemoryRouter><PayRunHoursWorksheet {...props} employees={[ employee ]} displayEmployeesForHours={[ employee ]}
      hoursMap={{ '5': { regular: 40, overtime: 0 } } as never} payrollItems={[ savedItem ]}
      payrollItemByEmployeeId={new Map([ [ 5, savedItem ] ])} /></MemoryRouter>);
  }

  it('locks regular and overtime hours that came from certified hours and points to Reset', () => {
    renderWith(true);
    const regular = screen.getAllByLabelText('Regular hours for Joaquin Cruz') as HTMLInputElement[];
    const overtime = screen.getAllByLabelText('Overtime hours for Joaquin Cruz') as HTMLInputElement[];
    expect(regular.length).toBeGreaterThan(0);
    expect(regular.every((input) => input.disabled)).toBe(true);
    expect(overtime.every((input) => input.disabled)).toBe(true);
    expect(screen.getAllByText(/From certified hours\. Change them on the certified hours grid, or reset certified pay on this paycheck/).length)
      .toBeGreaterThan(0);
  });

  it('leaves ordinary hours editable', () => {
    renderWith(false);
    const regular = screen.getAllByLabelText('Regular hours for Joaquin Cruz') as HTMLInputElement[];
    expect(regular.some((input) => !input.disabled)).toBe(true);
    expect(screen.queryByText(/From certified hours/)).toBeNull();
  });
});
