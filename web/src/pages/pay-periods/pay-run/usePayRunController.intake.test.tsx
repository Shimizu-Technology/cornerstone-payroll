// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { ApiError, type PayrollIntakeDescriptor } from '@/services/api';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import type { PayPeriod } from '@/types';
import { PayPeriodDetail } from '@/pages/PayPeriodDetail';

const apiMocks = vi.hoisted(() => ({
  get: vi.fn(),
  runPayroll: vi.fn(),
  employeesList: vi.fn(),
  liabilities: vi.fn(),
  payrollFieldInputs: vi.fn(),
  comparison: vi.fn(),
  supplementalPayPeriods: vi.fn(),
  nonEmployeeChecksList: vi.fn(),
}));

vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return {
    ...actual,
    payPeriodsApi: {
      ...actual.payPeriodsApi,
      get: apiMocks.get,
      runPayroll: apiMocks.runPayroll,
      liabilities: apiMocks.liabilities,
      payrollFieldInputs: apiMocks.payrollFieldInputs,
      comparison: (...args: unknown[]) => apiMocks.comparison(...args) ?? Promise.resolve(null),
      supplementalPayPeriods: (...args: unknown[]) =>
        apiMocks.supplementalPayPeriods(...args) ?? Promise.resolve({ supplemental_pay_periods: [] }),
    },
    employeesApi: {
      ...actual.employeesApi,
      list: apiMocks.employeesList,
    },
    nonEmployeeChecksApi: {
      ...actual.nonEmployeeChecksApi,
      list: (...args: unknown[]) => apiMocks.nonEmployeeChecksList(...args) ?? Promise.resolve({ non_employee_checks: [] }),
    },
  };
});

vi.mock('@/components/import/ImportModal', () => ({
  ImportModal: ({ open, descriptor, onOpenChange }: { open: boolean; descriptor?: PayrollIntakeDescriptor | null; onOpenChange: (open: boolean) => void }) =>
    open ? (
      <div role="dialog" aria-label="Reviewed-hours import modal" data-descriptor-key={descriptor?.key || ''}>
        <span>Active descriptor: {descriptor?.key}</span>
        <button type="button" onClick={() => onOpenChange(false)}>Close modal</button>
      </div>
    ) : null,
}));

vi.mock('@/components/import/PayrollIntakeImportModal', () => ({ PayrollIntakeImportModal: () => null }));
vi.mock('@/components/payroll/TimeTrackingImportModal', () => ({ TimeTrackingImportModal: () => null }));
vi.mock('@/components/payroll/AirePayrollRecordsDialog', () => ({ AirePayrollRecordsDialog: () => null }));
vi.mock('@/components/checks/UnifiedCheckPrintDialog', () => ({ UnifiedCheckPrintDialog: () => null }));

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

const mosaDescriptor: PayrollIntakeDescriptor = {
  key: 'mosa_revel',
  label: 'Revel hours + Cornerstone workbook',
  source_label: 'Revel Payroll + Cornerstone Workbook',
  parser_version: 'mosa_revel:v1',
  extraction: 'deterministic',
  accepts_pasted_text: false,
  tracks_reviewed_hours: true,
  employee_match: 'name_fuzzy',
  idempotency: 'files_period_roster_loans_and_workweek',
  reports_overtime: true,
  tips_default: 'paid_in_check',
  overtime_mode: 'source_reports',
  workweek_alignment: 'warn_if_offset',
  required_sources: ['revel_hours', 'supplemental_workbook'],
  files: [],
  portal: { submittable: true, role_map: {} },
};

const secondReviewedDescriptor: PayrollIntakeDescriptor = {
  ...mosaDescriptor,
  key: 'custom_reviewed_workbook',
  label: 'Custom reviewed workbook',
  source_label: 'Custom Reviewed Workbook',
  parser_version: 'custom_reviewed_workbook:v1',
};

it('passes the selected second reviewed-hours descriptor to ImportModal when multiple reviewed-hours adapters are enabled', async () => {
  const period = {
    id: 12,
    company_id: 7,
    start_date: '2026-09-07',
    end_date: '2026-09-20',
    pay_date: '2026-09-24',
    status: 'draft',
    cycle: 'regular',
    run_purpose: 'regular',
    payroll_items: [],
    payroll_intake_source_types: ['mosa_revel', 'custom_reviewed_workbook'],
    payroll_intake_adapters: [mosaDescriptor, secondReviewedDescriptor],
    time_tracking: { active_source_types: [], linked_aire_records: [] },
  } as unknown as PayPeriod;

  apiMocks.employeesList.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });

  render(
    <MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}>
      <Routes>
        <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} activeTab="work" />} />
      </Routes>
    </MemoryRouter>,
  );

  const moreActions = await screen.findByLabelText('More payroll actions');
  fireEvent.click(moreActions);
  fireEvent.click(screen.getByRole('button', { name: 'Import (Custom reviewed workbook)' }));

  const dialog = await screen.findByRole('dialog', { name: 'Reviewed-hours import modal' });
  expect(dialog.getAttribute('data-descriptor-key')).toBe('custom_reviewed_workbook');
  expect(screen.getByText('Active descriptor: custom_reviewed_workbook')).toBeTruthy();

  fireEvent.click(screen.getByRole('button', { name: 'Close modal' }));
  await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Reviewed-hours import modal' })).toBeNull());

  fireEvent.click(moreActions);
  fireEvent.click(screen.getByRole('button', { name: 'Import Revel hours' }));
  const firstDialog = await screen.findByRole('dialog', { name: 'Reviewed-hours import modal' });
  expect(firstDialog.getAttribute('data-descriptor-key')).toBe('mosa_revel');
});

it('runs one recalculation from concurrent header and alert clicks and retains untouched aggregate hours', async () => {
  const employee = {
    id: 7, first_name: 'Example', last_name: 'Worker', employment_type: 'hourly', pay_rate: 10.25,
    wage_rates: [
      { id: 9, label: 'Hourly rate', rate: 10.25, is_primary: true, active: true },
      { id: 10, label: 'Other duties', rate: 10.25, is_primary: false, active: true },
    ],
  };
  const period = {
    id: 12, company_id: 7, start_date: '2026-11-16', end_date: '2026-11-29', pay_date: '2026-12-03',
    status: 'calculated', cycle: 'regular', run_purpose: 'regular',
    payroll_items: [{ id: 15, employee_id: 7, employee_name: 'Example Worker', employment_type: 'hourly', pay_rate: 9.25,
      hours_worked: 8, gross_pay: 74, wage_rate_hours: [] }],
    stale_calculation_employees: [{ payroll_item_id: 15, employee_id: 7, name: 'Example Worker', reason: 'Pay changed' }],
    time_tracking: { active_source_types: [], linked_aire_records: [] },
  } as unknown as PayPeriod;

  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockResolvedValue({
    pay_period: { ...period, stale_calculation_employees: [] },
    results: { success: [{ employee_id: 7 }], errors: [], skipped: [] },
  });

  render(<MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes>
    <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} activeTab="work" />} />
  </Routes></MemoryRouter>);

  const header = await screen.findByRole('region', { name: 'Payroll processing actions' });
  const alert = await screen.findByText('Recalculate payroll — employee details changed after calculation');
  const headerAction = within(header).getAllByRole('button', { name: 'Recalculate' })
    .find(action => !action.closest('details'))!;
  const alertAction = within(alert.closest('[role="alert"]') as HTMLElement).getByRole('button', { name: 'Recalculate' });
  act(() => {
    headerAction.click();
    alertAction.click();
  });

  await waitFor(() => expect(screen.queryByText('Recalculate payroll — employee details changed after calculation')).toBeNull());
  expect(apiMocks.runPayroll).toHaveBeenCalledOnce();
  expect(apiMocks.runPayroll).toHaveBeenCalledWith(12, expect.objectContaining({ employee_ids: [7], hours: {} }));
});

it('retains the worksheet edit with a neutral message when staff cancel the hours source choice', async () => {
  const employee = { id: 7, first_name: 'Example', last_name: 'Worker', employment_type: 'hourly', pay_rate: 10.25 };
  const period = {
    id: 12, company_id: 7, start_date: '2026-11-16', end_date: '2026-11-29', pay_date: '2026-12-03',
    status: 'draft', cycle: 'regular', run_purpose: 'regular',
    payroll_items: [{ id: 15, employee_id: 7, employee_name: 'Example Worker', employment_type: 'hourly', pay_rate: 10.25,
      hours_worked: 8, gross_pay: 82, wage_rate_hours: [] }],
    time_tracking: { active_source_types: [], linked_aire_records: [] },
  } as unknown as PayPeriod;
  apiMocks.employeesList.mockResolvedValue({ data: [employee], meta: { total_pages: 1 } });
  apiMocks.liabilities.mockResolvedValue({ payroll_liability_reconciliation: null });
  apiMocks.payrollFieldInputs.mockResolvedValue({ payroll_field_inputs: { fields: [], assignments: [] } });
  apiMocks.runPayroll.mockRejectedValueOnce(new ApiError('Hours source selection canceled.', 409, undefined, { code: 'hours_source_canceled' }));
  render(<FeedbackProvider><MemoryRouter initialEntries={['/companies/7/pay-runs/12/work']}><Routes>
    <Route path="/companies/:companyId/pay-runs/:id/:tab" element={<PayPeriodDetail initialPayPeriod={period} activeTab="work" />} />
  </Routes></MemoryRouter></FeedbackProvider>);
  const [hours] = await screen.findAllByRole('textbox', { name: 'Regular hours for Example Worker' });
  fireEvent.change(hours, { target: { value: '9' } });
  fireEvent.blur(hours);
  fireEvent.click(within(screen.getByRole('region', { name: 'Payroll processing actions' })).getByRole('button', { name: 'Calculate Payroll' }));
  expect(await screen.findByText('Recalculation canceled. You can keep editing the worksheet.')).toBeTruthy();
  expect((hours as HTMLInputElement).value).toBe('9');
  expect(screen.queryByText('Hours source selection canceled.')).toBeNull();
});
