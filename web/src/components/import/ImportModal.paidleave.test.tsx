// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { ImportModal } from './ImportModal';
import type { ClientChangePrefill, ClientChangePrefillRow, ImportPreviewResponse, ImportPreviewRow } from '@/services/api';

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

function open(rows: ClientChangePrefillRow[], extra: Partial<ClientChangePrefill> = {}, notInRevel = false, row: Partial<ImportPreviewRow> = {}) {
  const data: ImportPreviewResponse = {
    import_id: 30,
    source_package: { id: 1, package_id: 'abcdef123456', package_revision: 1, package_schema_version: '1', current: true, verified_source_count: 1, source_count: 1, disposition_targets: [] },
    portal_source: { selection_id: 5, submission_id: 20, revision: 2, period_id: 90, current: true, no_changes: false, changes: [] },
    client_change_prefill: { submission_id: 20, revision: 2, rows, ...extra },
    preview: {
      matched: [{ source_row_id: 1, employee_id: 1, employee_name: 'Avery Server', employment_type: 'hourly', pay_rate: 10, confidence: 1, matched_name: 'Avery Server', regular_hours: 40, overtime_hours: 0,
        total_hours: 40, pdf_employee_name: 'Server, Avery', total_tips: 0, tip_pool: null, loan_deduction: 0,
        ...(notInRevel ? { regular_hours: 0, total_hours: 0, workbook_only: true, missing_revel_hours_with_deductions: true, loan_deduction: 25 } : {}), ...row }],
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
  regions.forEach(region => expect(within(region).getByText(/^All of Avery Server’s paid time off: 24 hours × \$10\.00 \(Server\) =/).textContent).toContain('$240.00'));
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

it('shows the selector when only one job’s rate can be used and staff still have to choose it', async () => {
  open([leave({ wage_rate_options: [{ id: 8, label: 'Vacation', rate: '20.0' }], selected_wage_rate_id: undefined, wage_rate_chosen: false })]);
  expect(screen.getByText(/^Only the Vacation job’s rate can be used here\./)).toBeTruthy();
  expect(confirmation().disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Job that pays it for Avery Server'), { target: { value: '8' } });
  expect((await applied()).reviewed_changes[0].employee_wage_rate_id).toBe(8);
});

it('holds Apply until all of one person’s time off is on one job', () => {
  const jobs = [{ id: 7, label: 'Server', rate: '20.01' }, { id: 8, label: 'Cook', rate: '20.01' }];
  open([leave({ hours: '0.5', wage_rate_options: jobs }), leave({ change_index: 1, hours: '0.5', wage_rate_options: jobs })]);
  fireEvent.change(screen.getAllByLabelText('Job that pays it for Avery Server')[1], { target: { value: '8' } });
  expect(screen.getAllByText('Choose the same job for all of Avery Server’s paid time off.')).toHaveLength(2);
  expect(confirmation().disabled).toBe(true);
  fireEvent.change(screen.getAllByLabelText('Job that pays it for Avery Server')[1], { target: { value: '7' } });
  // One hour at $20.01, not $10.01 twice.
  expect(screen.getAllByRole('region', { name: 'Paid time off for Avery Server' })[0].textContent).toContain('1 hours × $20.01 (Server) = $20.01');
  expect(confirmation().disabled).toBe(false);
});

it('says so when the client had sent no paid time off', () => {
  open([], { changed_paid_leave: [{ employee_id: 2, employee_name: 'Sam Cook', had_sent: '0', sends_now: '8', on_paycheck: '10' }] });
  expect(screen.getByText(/^Sam Cook: the client had sent none and now sends 8\. The paycheck has 10 hours/)).toBeTruthy();
});

it('names paychecks whose hours staff set, and holds Apply until staff confirm', async () => {
  open([], { changed_paid_leave: [{ employee_id: 2, employee_name: 'Sam Cook', had_sent: '8', sends_now: '0', on_paycheck: '10' }] });
  expect(screen.getByText('Paychecks to check yourself')).toBeTruthy();
  expect(screen.getByText(/^Sam Cook: the client had sent 8 hours and now sends none\. The paycheck has 10 hours of paid time off that staff set\. This import leaves that as it is\./)).toBeTruthy();
  expect(applyButton().disabled).toBe(true);
  fireEvent.click(screen.getByLabelText(/I’ll check the listed paychecks myself\./));
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalled());
  expect(mocks.applyImport.mock.calls[0][1]).toMatchObject({ confirm_client_changes: true, confirmed_changed_paid_leave_employee_ids: [2], confirmed_paid_leave_removal_employee_ids: [] });
});

it.each([
  ['its own hours', '5.0', 'The payroll file has 5, which replaces it only if you confirm replacing their saved entries.'],
  ['the same hours', '10.0', 'This import leaves that as it is.'],
  ['none', '0.0', 'This import leaves that as it is.'],
])('says what happens to staff’s hours when the file has %s', (_file, pto_hours, note) => {
  open([], { changed_paid_leave: [{ employee_id: 1, employee_name: 'Avery Server', had_sent: '8', sends_now: '0', on_paycheck: '10' }] }, false, { pto_hours });
  expect(screen.getByText(/^Avery Server: the client had sent 8 hours/).textContent).toContain(`that staff set. ${note} If it’s wrong`);
});

const oldNote = 'No Revel hours. Enter the hours from the client before calculating. Hours already in the worksheet will be kept.';
const extraHours = (overrides: Partial<ClientChangePrefillRow> = {}): ClientChangePrefillRow => ({
  change_index: 1, kind: 'extra_hours', label: 'Hours not in the Revel report', employee_id: 1, employee_name: 'Avery Server', hours: '10', employee_wage_rate_id: 7,
  wage_rate_label: 'Server', wage_rate: '10.0', extra_hours_mode: 'split', regular_hours: '10', overtime_hours: '0', baseline_regular_hours: '0.0', baseline_overtime_hours: '0.0', ...overrides,
} as ClientChangePrefillRow);

it('says a person outside Revel uses the client’s hours, and follows staff’s choice', () => {
  open([extraHours()], {}, true);
  const note = 'Not in the Revel report. Uses the client’s 10 hours above.';
  expect(screen.getAllByText(note).length).toBeGreaterThan(0);
  expect(screen.queryByText(oldNote)).toBeNull();
  const decline = screen.getByLabelText('Don’t apply this change for Avery Server');
  fireEvent.click(decline);
  expect(screen.queryByText(note)).toBeNull();
  expect(screen.getAllByText(oldNote).length).toBeGreaterThan(0);
  fireEvent.click(decline);
  expect(screen.getAllByText(note).length).toBeGreaterThan(0);
});

it('names the paid time off in that note, and says typed worked hours stay when only that was sent', () => {
  open([leave({ in_files: false }), extraHours()], {}, true);
  expect(screen.getAllByText('Not in the Revel report. Uses the client’s 10 hours and 16 hours of paid time off above.').length).toBeGreaterThan(0);
  cleanup();
  open([leave({ in_files: false })], {}, true);
  expect(screen.getAllByText('Not in the Revel report. Uses the client’s 16 hours of paid time off above. Worked hours already in the worksheet will be kept.').length).toBeGreaterThan(0);
});

it('keeps the old note when the client’s hours can’t be used', () => {
  open([extraHours({ error: 'Enter the extra hours on the payroll worksheet.' })], {}, true);
  expect(screen.getAllByText(oldNote).length).toBeGreaterThan(0);
});
