// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { ImportModal } from './ImportModal';
import type { ClientChangePrefill, ClientChangePrefillRow, ImportPreviewResponse } from '@/services/api';

const mocks = vi.hoisted(() => ({ applyImport: vi.fn() }));
vi.mock('@/services/api', async original => ({
  ...await original<typeof import('@/services/api')>(),
  payrollIntakeImportsApi: { list: vi.fn().mockResolvedValue({ imports: [] }) },
  payPeriodsApi: { applyImport: mocks.applyImport },
}));

const leave = (overrides: Partial<ClientChangePrefillRow> = {}): ClientChangePrefillRow => ({
  change_index: 0, kind: 'paid_leave', label: 'Vacation or other paid time off', employee_id: 1, employee_name: 'Avery Server', hours: '16', in_files: true,
  wage_rate_options: [{ id: 7, label: 'Server', rate: '10.0' }], selected_wage_rate_id: 7, wage_rate_chosen: true, preview_token: 'abc', ...overrides,
});

function open(rows: ClientChangePrefillRow[], extra: Partial<ClientChangePrefill> = {}) {
  const data: ImportPreviewResponse = {
    import_id: 30,
    source_package: { id: 1, package_id: 'abcdef123456', package_revision: 1, package_schema_version: '1', current: true, verified_source_count: 1, source_count: 1, disposition_targets: [] },
    portal_source: { selection_id: 5, submission_id: 20, revision: 2, period_id: 90, current: true, no_changes: false, changes: [] },
    client_change_prefill: { submission_id: 20, revision: 2, rows, ...extra },
    preview: {
      matched: [{ source_row_id: 1, employee_id: 1, employee_name: 'Avery Server', employment_type: 'hourly', pay_rate: 10, confidence: 1, matched_name: 'Avery Server', regular_hours: 40, overtime_hours: 0,
        total_hours: 40, pdf_employee_name: 'Server, Avery', total_tips: 0, tip_pool: null, loan_deduction: 0 }],
      unmatched_pdf_names: [], unmatched_excel_names: [], duplicate_employee_matches: [], low_confidence_matches: [],
      pdf_count: 1, excel_count: 0, matched_count: 1, can_apply: true, tips_paid_out_from_tips: false,
      source_rows: [{ id: 1, position: 1, source_employee_name: 'Server, Avery', employee_id: 1, row_kind: 'matched', disposition: 'pending', errors: [], warnings: [] }],
    },
  };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  render(<MemoryRouter><ImportModal open payPeriodId={9} companyId={7} initialPreview={data} onOpenChange={vi.fn()} onImportComplete={vi.fn()} /></MemoryRouter>);
}
const applyButton = () => screen.getByRole('button', { name: /Apply Import/ }) as HTMLButtonElement;
const confirmation = () => screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement;
const applied = async () => {
  fireEvent.click(confirmation());
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalled());
  return mocks.applyImport.mock.calls[0][1];
};
afterEach(() => { cleanup(); vi.clearAllMocks(); });

it('shows the person, hours and pay, and holds Apply until staff check them', async () => {
  open([leave({ note: 'Family trip' })]);
  expect(screen.getByRole('heading', { name: 'Vacation or other paid time off: Avery Server' })).toBeTruthy();
  expect(screen.getByText('Client’s note: Family trip')).toBeTruthy();
  const result = screen.getByRole('region', { name: 'Paid time off for Avery Server' });
  expect(result.textContent).toContain('16 hours × $10.00 (Server) = $160.00');
  expect(result.textContent).toContain('It never counts toward overtime.');
  expect(applyButton().disabled).toBe(true);
  expect(await applied()).toMatchObject({
    confirm_client_changes: true, confirmed_paid_leave_removal_employee_ids: [],
    reviewed_changes: [{ change_index: 0, hours: '16', employee_wage_rate_id: 7, preview_token: 'abc' }],
  });
});

it('makes staff choose the job when the rates differ', async () => {
  open([leave({ wage_rate_options: [{ id: 7, label: 'Server', rate: '10.0' }, { id: 8, label: 'Cook', rate: '14.5' }], selected_wage_rate_id: undefined, wage_rate_chosen: false })]);
  expect(screen.getByText('Their jobs pay different rates. Choose which job’s rate pays this time off.')).toBeTruthy();
  expect(confirmation().disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Job that pays it for Avery Server'), { target: { value: '8' } });
  expect(screen.getByRole('region', { name: 'Paid time off for Avery Server' }).textContent).toContain('$232.00');
  expect((await applied()).reviewed_changes[0].employee_wage_rate_id).toBe(8);
});

it('needs a reason to change the hours or turn them down', async () => {
  open([leave()]);
  fireEvent.change(screen.getByLabelText('Paid time off hours for Avery Server'), { target: { value: '8' } });
  expect(confirmation().disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Reason for changing Avery Server\'s entry'), { target: { value: 'One day only' } });
  expect(confirmation().disabled).toBe(false);
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Avery Server'));
  expect(confirmation().disabled).toBe(true);
  expect(screen.queryByRole('region', { name: 'Paid time off for Avery Server' })).toBeNull();
  fireEvent.change(screen.getByLabelText('Reason for declining Avery Server'), { target: { value: 'Already paid' } });
  expect((await applied()).reviewed_changes).toEqual([{ change_index: 0, decision: 'decline', reason: 'Already paid', hours: '16' }]);
});

it('says why paid time off can’t be added, and lets staff turn it down', () => {
  open([leave({ error: 'Avery Server is on a salary, so these hours add no pay. Cornerstone handles their time off.', wage_rate_options: [], wage_rate_chosen: false })]);
  expect(screen.getByRole('alert').textContent).toContain('is on a salary');
  expect(screen.queryByLabelText('Paid time off hours for Avery Server')).toBeNull();
  expect(confirmation().disabled).toBe(true);
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Avery Server'));
  fireEvent.change(screen.getByLabelText('Reason for declining Avery Server'), { target: { value: 'Salary covers it' } });
  expect(confirmation().disabled).toBe(false);
});

it('totals several rows for one person', () => {
  open([leave(), leave({ change_index: 1, hours: '8' })]);
  const regions = screen.getAllByRole('region', { name: 'Paid time off for Avery Server' });
  regions.forEach(region => expect(within(region).getByText('All of Avery Server’s paid time off: 24 hours, $240.00')).toBeTruthy());
});

it('names earlier paid time off that comes off, whether the client dropped it or staff turned it down', async () => {
  open([leave()], { earlier_paid_leave: [
    { employee_id: 1, employee_name: 'Avery Server', hours: '16' }, { employee_id: 2, employee_name: 'Sam Cook', hours: '8' },
  ] });
  const line = (name: string, hours: string) => `${name}: remove the ${hours} hours of vacation or other paid time off previously sent for this payroll.`;
  expect(screen.getByText(line('Sam Cook', '8'))).toBeTruthy();
  expect(screen.queryByText(line('Avery Server', '16'))).toBeNull();
  fireEvent.click(confirmation());
  // The list changes, so staff confirm it again.
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Avery Server'));
  expect(confirmation().checked).toBe(false);
  expect(screen.getByText(line('Avery Server', '16'))).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Reason for declining Avery Server'), { target: { value: 'Worked instead' } });
  expect((await applied()).confirmed_paid_leave_removal_employee_ids).toEqual([1, 2]);
});
