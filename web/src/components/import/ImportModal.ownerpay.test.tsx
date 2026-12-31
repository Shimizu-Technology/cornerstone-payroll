// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { ImportModal } from './ImportModal';
import { ApiError, payrollIntakeImportsApi } from '@/services/api';
import type { PayrollIntakeImportData } from '@/services/api';
import type { ImportPreviewResponse, ImportPreviewRow } from '@/services/api';

const mocks = vi.hoisted(() => ({
  currentImport: vi.fn(), applyImport: vi.fn(), setUpImportInstallmentLoan: vi.fn(), previewPortalSubmission: vi.fn(),
  listItems: vi.fn(), createItem: vi.fn(), updateItem: vi.fn(),
}));
vi.mock('@/services/api', async original => ({
  ...await original<typeof import('@/services/api')>(),
  payrollIntakeImportsApi: { list: vi.fn().mockResolvedValue({ imports: [] }) },
  payPeriodsApi: {
    currentImport: mocks.currentImport,
    applyImport: mocks.applyImport,
    setUpImportInstallmentLoan: mocks.setUpImportInstallmentLoan,
    previewPortalSubmission: mocks.previewPortalSubmission,
  },
  payrollItemsApi: { list: mocks.listItems, create: mocks.createItem, update: mocks.updateItem },
}));

function row(overrides: Partial<ImportPreviewRow>): ImportPreviewRow {
  return {
    source_row_id: 1, employee_id: 1, employee_name: 'Avery Server', employment_type: 'hourly', pay_rate: 10, confidence: 1,
    matched_name: 'Avery Server', regular_hours: 40, overtime_hours: 0, total_hours: 40, pdf_employee_name: 'Server, Avery',
    total_tips: 0, tip_pool: null, loan_deduction: 0, ...overrides,
  };
}
const sourceRow = (id: number, name: string, employeeId: number) => ({
  id, position: id, source_employee_name: name, employee_id: employeeId, row_kind: 'matched', disposition: 'pending' as const, errors: [], warnings: [],
});
const unmatchedRow = { id: 9, position: 9, source_employee_name: 'Ghost, Gary', employee_id: null, row_kind: 'unmatched_revel', disposition: 'pending' as const, errors: [], warnings: [] };
function preview(owners: ImportPreviewRow[], extraRows: typeof unmatchedRow[] = []): ImportPreviewResponse {
  return {
    import_id: 30,
    source_package: { id: 1, package_id: 'abcdef123456', package_revision: 1, package_schema_version: '1', current: true, verified_source_count: 1, source_count: 1, disposition_targets: [] },
    portal_source: { selection_id: 5, submission_id: 20, revision: 2, period_id: 90, current: true, no_changes: true, changes: [] },
    preview: {
      matched: [row({ source_row_id: 1 }), ...owners], unmatched_pdf_names: [], unmatched_excel_names: [], duplicate_employee_matches: [], low_confidence_matches: [],
      pdf_count: 2, excel_count: 0, matched_count: 2, can_apply: true, tips_paid_out_from_tips: false,
      source_rows: [sourceRow(1, 'Server, Avery', 1), ...owners.map(owner => sourceRow(owner.source_row_id, owner.pdf_employee_name || owner.employee_name, owner.employee_id)), ...extraRows],
    },
  };
}
const ownerMissing = row({ source_row_id: 2, employee_id: 2, employee_name: 'Morgan Owner', pdf_employee_name: 'Owner, Morgan', employment_type: 'salary', regular_hours: 0, total_hours: 0, period_pay_required: true, period_pay_missing: true, current_period_pay: null });
const ownerSaved = { ...ownerMissing, period_pay_missing: false, current_period_pay: '4500.00', period_pay_source: 'payroll_worksheet' as const, overwrite_required: true };

function open(initial: ImportPreviewResponse) {
  const onImportComplete = vi.fn();
  render(<MemoryRouter><ImportModal open payPeriodId={9} companyId={7} initialPreview={initial} onOpenChange={vi.fn()} onImportComplete={onImportComplete} /></MemoryRouter>);
  return onImportComplete;
}
const applyButton = () => screen.getByRole('button', { name: /Apply Import/ }) as HTMLButtonElement;
// The phone cards and the desktop table both render; jsdom shows both.
const ownerInput = () => screen.getByLabelText('Pay for Morgan Owner this period') as HTMLInputElement;

beforeEach(() => { mocks.listItems.mockResolvedValue({ payroll_items: [] }); });
afterEach(() => { cleanup(); vi.clearAllMocks(); });

it('keeps Apply off and says why until each owner has their own pay, with no dead-end button', () => {
  open(preview([ownerMissing]));
  expect(applyButton().disabled).toBe(true);
  expect(screen.getByText('Apply is off: pay is missing for Morgan Owner.')).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Return to payroll worksheet' })).toBeNull();
  expect(screen.getByText(/A combined amount for several owners is not accepted/)).toBeTruthy();
  expect((screen.getByRole('button', { name: 'Save pay for Morgan Owner' }) as HTMLButtonElement).disabled).toBe(true);
});

it('saves one person’s pay on their own paycheck row, stays in the review, and then allows Apply', async () => {
  mocks.createItem.mockResolvedValue({ payroll_item: { id: 70 } });
  mocks.currentImport.mockResolvedValue(preview([ownerSaved]));
  open(preview([ownerMissing]));
  fireEvent.change(ownerInput(), { target: { value: '4500' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  await waitFor(() => expect(mocks.createItem).toHaveBeenCalledWith(9, { employee_id: 2, salary_override: 4500 }, { expectedImportId: 30 }));
  expect(mocks.currentImport).toHaveBeenCalledWith(9);
  await waitFor(() => expect(screen.queryByRole('alert', { name: 'Pay needed' })).toBeNull());
  // Saved pay sits on an existing non-import row, so replacing it must be confirmed.
  expect(applyButton().disabled).toBe(true);
  expect(screen.getByText('Apply is off: “Replace existing hours, tips and direct loan deductions” isn’t ticked.')).toBeTruthy();
  fireEvent.click(screen.getByLabelText(/Replace existing hours, tips and direct loan deductions/));
  await waitFor(() => expect(applyButton().disabled).toBe(false));
  expect(screen.queryByText(/^Apply is off/)).toBeNull();
});

it('offers each variable-pay employee separately, including one absent from the files', () => {
  const second = { ...ownerMissing, source_row_id: 3, employee_id: 3, employee_name: 'Sloane Owner', payroll_setup_only: true };
  open(preview([ownerMissing, second]));
  expect(screen.getByLabelText('Pay for Morgan Owner this period')).toBeTruthy();
  expect(screen.getByLabelText('Pay for Sloane Owner this period')).toBeTruthy();
  expect(screen.getAllByText('From payroll setup, absent from source files. Review this person’s period pay.')).toHaveLength(2);
  expect(applyButton().disabled).toBe(true);
});

it('updates the paycheck row that already exists instead of creating a second one', async () => {
  mocks.listItems.mockResolvedValue({ payroll_items: [{ id: 71, employee_id: 2 }] });
  mocks.updateItem.mockResolvedValue({ payroll_item: { id: 71 } });
  mocks.currentImport.mockResolvedValue(preview([ownerSaved]));
  open(preview([ownerMissing]));
  fireEvent.change(ownerInput(), { target: { value: '1200.5' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  await waitFor(() => expect(mocks.updateItem).toHaveBeenCalledWith(9, 71, { salary_override: 1200.5 }, { expectedImportId: 30 }));
  expect(mocks.createItem).not.toHaveBeenCalled();
});

it('keeps the typed pay and shows the problem when the save fails', async () => {
  mocks.createItem.mockRejectedValue(new Error('Pay this period must be greater than zero'));
  open(preview([ownerMissing]));
  fireEvent.change(ownerInput(), { target: { value: '10' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  expect((await screen.findAllByText(/Could not save pay for Morgan Owner/)).length).toBeGreaterThan(0);
  expect(Number(ownerInput().value)).toBe(10);
  expect(mocks.currentImport).not.toHaveBeenCalled();
  expect(applyButton().disabled).toBe(true);
});

it('does not replace the review if the saved review changed underneath it', async () => {
  mocks.createItem.mockResolvedValue({ payroll_item: { id: 70 } });
  mocks.currentImport.mockResolvedValue({ ...preview([ownerSaved]), import_id: 99 });
  open(preview([ownerMissing]));
  fireEvent.change(ownerInput(), { target: { value: '4500' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  expect((await screen.findAllByText(/saved review changed/)).length).toBeGreaterThan(0);
  expect(applyButton().disabled).toBe(true);
});

it('lists what blocks Apply, jumps to each item, and keeps outcomes already chosen when it reloads', async () => {
  mocks.createItem.mockResolvedValue({ payroll_item: { id: 70 } });
  mocks.currentImport.mockResolvedValue(preview([ownerSaved], [unmatchedRow]));
  const scrolled = vi.fn();
  Element.prototype.scrollIntoView = scrolled;
  open(preview([ownerMissing], [unmatchedRow]));
  const needs = screen.getByRole('region', { name: 'Needs your action' });
  expect(within(needs).getByRole('heading', { name: 'Needs your action (2)' })).toBeTruthy();
  expect(screen.getByText('Apply is off: pay is missing for Morgan Owner, and 1 more to do after that.')).toBeTruthy();
  fireEvent.click(within(needs).getByRole('button', { name: 'Enter pay for Morgan Owner' }));
  expect(scrolled).toHaveBeenCalled();
  expect(document.activeElement).toBe(screen.getByRole('alert', { name: 'Pay needed' }));
  fireEvent.click(within(needs).getByRole('button', { name: 'Next row needing attention (1)' }));
  expect((document.activeElement as HTMLElement).getAttribute('aria-label')).toBe('Outcome for Ghost, Gary');
  fireEvent.change(document.activeElement as HTMLSelectElement, { target: { value: 'informational' } });
  fireEvent.change(screen.getAllByLabelText('Reason for Ghost, Gary')[0], { target: { value: 'Not on this payroll' } });
  fireEvent.change(ownerInput(), { target: { value: '4500' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  await waitFor(() => expect(mocks.currentImport).toHaveBeenCalled());
  await waitFor(() => expect(screen.queryByRole('alert', { name: 'Pay needed' })).toBeNull());
  expect((screen.getAllByLabelText('Outcome for Ghost, Gary')[0] as HTMLSelectElement).value).toBe('informational');
  expect((screen.getAllByLabelText('Reason for Ghost, Gary')[0] as HTMLInputElement).value).toBe('Not on this payroll');
});

it('keeps an outcome changed while the pay save is still running', async () => {
  let finishSave: (value: unknown) => void = () => undefined;
  mocks.createItem.mockReturnValue(new Promise((resolve) => { finishSave = resolve; }));
  mocks.currentImport.mockResolvedValue(preview([ownerSaved], [unmatchedRow]));
  open(preview([ownerMissing], [unmatchedRow]));
  fireEvent.change(ownerInput(), { target: { value: '4500' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  await waitFor(() => expect(mocks.createItem).toHaveBeenCalled());
  fireEvent.change(screen.getAllByLabelText('Outcome for Ghost, Gary')[0], { target: { value: 'informational' } });
  fireEvent.change(screen.getAllByLabelText('Reason for Ghost, Gary')[0], { target: { value: 'Not on this payroll' } });
  finishSave({ payroll_item: { id: 70 } });
  await waitFor(() => expect(screen.queryByRole('alert', { name: 'Pay needed' })).toBeNull());
  expect((screen.getAllByLabelText('Outcome for Ghost, Gary')[0] as HTMLSelectElement).value).toBe('informational');
  expect((screen.getAllByLabelText('Reason for Ghost, Gary')[0] as HTMLInputElement).value).toBe('Not on this payroll');
});

it('reloads the current amounts when the server refuses a stale save', async () => {
  mocks.createItem.mockRejectedValue(new ApiError('This review is out of date or someone already entered this pay. Nothing was saved.', 409));
  mocks.currentImport.mockResolvedValue(preview([ownerSaved]));
  open(preview([ownerMissing]));
  fireEvent.change(ownerInput(), { target: { value: '9999' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  expect((await screen.findAllByText(/Nothing was saved/)).length).toBeGreaterThan(0);
  await waitFor(() => expect(mocks.currentImport).toHaveBeenCalledWith(9));
  await waitFor(() => expect(screen.queryByRole('alert', { name: 'Pay needed' })).toBeNull());
});

it('lists a missing job and rate choice among the things to finish', () => {
  const twoRates = row({ source_row_id: 1, wage_rate_options: [{ id: 11, label: 'Main Kitchen', rate: 15.5 }, { id: 12, label: 'Shared Kitchen', rate: 16.5 }], selected_wage_rate_id: null, wage_rate_default_source: 'Choose a job and rate' });
  const initial = preview([]);
  initial.preview.matched = [twoRates];
  open(initial);
  const needs = screen.getByRole('region', { name: 'Needs your action' });
  expect(within(needs).getByRole('button', { name: 'Choose job and rate for Avery Server' })).toBeTruthy();
  expect(screen.getByText(/Apply is off: no job and rate chosen for Avery Server/)).toBeTruthy();
});

it('says the pay was saved and offers a reload when only the review reload fails', async () => {
  mocks.createItem.mockResolvedValue({ payroll_item: { id: 70 } });
  mocks.currentImport.mockRejectedValueOnce(new Error('Network error')).mockResolvedValueOnce(preview([ownerSaved]));
  open(preview([ownerMissing]));
  fireEvent.change(ownerInput(), { target: { value: '4500' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  expect((await screen.findAllByText(/Pay for Morgan Owner was saved, but the review could not reload/)).length).toBeGreaterThan(0);
  fireEvent.click(screen.getAllByRole('button', { name: 'Reload review' })[0]);
  await waitFor(() => expect(screen.queryByRole('alert', { name: 'Pay needed' })).toBeNull());
  expect(mocks.createItem).toHaveBeenCalledTimes(1);
  expect(screen.queryByText(/could not reload/)).toBeNull();
});

it('ignores a pay save that finishes after the review was closed and reopened', async () => {
  // The pay-run import reuses one modal instance; the portal mounts a new one each time.
  vi.mocked(payrollIntakeImportsApi.list).mockResolvedValue({ imports: [
    { id: 1, source_type: 'mosa_revel', current: true, status: 'previewed', package_revision: 1 } as PayrollIntakeImportData,
  ], disposition_targets: [] });
  let finishSave: (value: unknown) => void = () => undefined;
  mocks.createItem.mockReturnValue(new Promise((resolve) => { finishSave = resolve; }));
  mocks.currentImport.mockResolvedValue(preview([ownerMissing]));
  const props = { payPeriodId: 9, companyId: 7, onOpenChange: vi.fn(), onImportComplete: vi.fn() };
  const { rerender } = render(<MemoryRouter><ImportModal open {...props} /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: /Continue import version 1/ }));
  fireEvent.change(await screen.findByLabelText('Pay for Morgan Owner this period'), { target: { value: '4500' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }));
  await waitFor(() => expect(mocks.createItem).toHaveBeenCalled());

  fireEvent.keyDown(document, { key: 'Escape' });
  expect(props.onOpenChange).toHaveBeenCalledWith(false);
  rerender(<MemoryRouter><ImportModal open={false} {...props} /></MemoryRouter>);
  rerender(<MemoryRouter><ImportModal open {...props} /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: /Continue import version 1/ }));
  expect(await screen.findByRole('alert', { name: 'Pay needed' })).toBeTruthy();
  expect(mocks.currentImport).toHaveBeenCalledTimes(2);

  finishSave({ payroll_item: { id: 70 } });
  await new Promise((resolve) => setTimeout(resolve, 20));
  // The old save neither reloads nor changes the reopened review.
  expect(mocks.currentImport).toHaveBeenCalledTimes(2);
  expect(screen.getByRole('alert', { name: 'Pay needed' })).toBeTruthy();
  expect(ownerInput().value).toBe('');
  expect(screen.getByRole('button', { name: 'Save pay for Morgan Owner' }).textContent).not.toMatch(/Saving/);
  expect(screen.queryByText(/Could not save|was saved/)).toBeNull();
});

it('fills per-owner boxes from client changes, permits edits and requires explicit confirmation without worksheet writes', async () => {
  const data = preview([ownerMissing]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: 0, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', amount: '4500.00' },
    { change_index: 1, kind: 'extra_hours', employee_id: 1, employee_name: 'Avery Server', hours: '68', extra_hours_mode: 'split', regular_hours: '68', overtime_hours: '0', employee_wage_rate_id: 7, wage_rate_label: 'Maintenance', wage_rate: '35.0', baseline_regular_hours: '40.0', baseline_overtime_hours: '0.0' },
  ] };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: { id: 9 } });
  open(data);
  expect(ownerInput().value).toBe('4500.00');
  expect((screen.getByLabelText('Regular hours for Avery Server') as HTMLInputElement).value).toBe('68');
  expect((screen.getByLabelText('Overtime hours for Avery Server') as HTMLInputElement).value).toBe('0');
  expect(applyButton().disabled).toBe(true);
  fireEvent.change(ownerInput(), { target: { value: '4495.00' } });
  fireEvent.change(screen.getByLabelText("Reason for changing Morgan Owner's entry"), { target: { value: 'Client confirmed correction' } });
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    confirm_client_changes: true,
    reviewed_changes: [
      { change_index: 0, amount: '4495.00', reason: 'Client confirmed correction' },
      { change_index: 1, regular_hours: '68', overtime_hours: '0', hours: '68', baseline_regular_hours: '40.0', baseline_overtime_hours: '0.0' },
    ],
  }), expect.any(Function)));
  expect(mocks.createItem).not.toHaveBeenCalled(); expect(mocks.updateItem).not.toHaveBeenCalled();
});

it('keeps edited hours in the file review when staff go back from a high-hours question', async () => {
  const data = preview([]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: 0, kind: 'extra_hours', employee_id: 1, employee_name: 'Avery Server', hours: '120',
      extra_hours_mode: 'split', regular_hours: '120', overtime_hours: '0', employee_wage_rate_id: 7,
      wage_rate_label: 'Maintenance', wage_rate: '35.0', baseline_regular_hours: '40.0', baseline_overtime_hours: '0.0' },
  ] };
  mocks.applyImport.mockImplementation(async (_runId, _data, confirmHighHours) => {
    if (!await confirmHighHours({ employeeId: 1, name: 'Avery Server', message: '170 hours in 14 days is more than 12 hours a day.' })) {
      throw new ApiError('Canceled', 422, undefined, { code: 'high_hours_canceled' });
    }
    return { results: { success: [], errors: [] }, pay_period: { id: 9 } };
  });
  const applied = open(data);
  const hours = screen.getByLabelText('Regular hours for Avery Server') as HTMLInputElement;
  fireEvent.change(hours, { target: { value: '130' } });
  fireEvent.change(screen.getByLabelText("Reason for changing Avery Server's entry"), { target: { value: 'Reviewed with the client' } });
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  fireEvent.click(applyButton());
  expect(await screen.findByText('170 hours in 14 days is more than 12 hours a day.')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Go back and fix' }));
  await waitFor(() => expect(applyButton().disabled).toBe(false));
  expect(hours.value).toBe('130');
  expect(applied).not.toHaveBeenCalled();
  fireEvent.click(applyButton());
  fireEvent.click(await screen.findByRole('button', { name: 'These hours are right' }));
  await waitFor(() => expect(applied).toHaveBeenCalledOnce());
});

it('offers prefill only after selecting the pending revision on the pay-run route', () => {
  const data = preview([ownerMissing]);
  data.portal_source = null;
  data.pending_portal_source = { submission_id: 20, revision: 2, period_id: 90, changes: [], no_changes: false };
  data.pending_change_prefill = { submission_id: 20, revision: 2, rows: [{ change_index: 0, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', amount: '4500.00' }] };
  open(data);
  expect(ownerInput().value).toBe('');
  fireEvent.click(screen.getByLabelText(/Use this import for the client’s /));
  expect(ownerInput().value).toBe('4500.00');
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.change(ownerInput(), { target: { value: '4495.00' } });
  fireEvent.change(screen.getByLabelText("Reason for changing Morgan Owner's entry"), { target: { value: 'Client confirmed correction' } });
  expect(applyButton().disabled).toBe(true);
});

it('blocks client changes with a missing employee or job and retains legacy total/each display', () => {
  const data = preview([]);
  data.portal_source!.changes = [{ kind: 'owner_pay', amount: '1200', basis: 'each', note: 'Both owners' }];
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [{ change_index: 0, kind: 'extra_hours', employee_id: 1, employee_name: 'Avery Server', hours: '68', error: 'Saved job and rate are missing or inactive.' }] };
  open(data);
  expect(screen.getByText(/\$1200 for each owner/)).toBeTruthy();
  expect(screen.getByText('Saved job and rate are missing or inactive.')).toBeTruthy();
  expect(applyButton().disabled).toBe(true);
});

it('counts employees present only in the client changes in the Apply total', () => {
  const data = preview([ownerMissing]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: 0, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', amount: '4500.00' },
    { change_index: 1, kind: 'extra_hours', employee_id: 99, employee_name: 'Jordan Worker', hours: '68', extra_hours_mode: 'split', regular_hours: '68', overtime_hours: '0', employee_wage_rate_id: 7, wage_rate_label: 'Maintenance', wage_rate: '35.0' },
  ] };
  open(data);
  expect(screen.getByRole('button', { name: 'Apply Import (3 employees)' })).toBeTruthy();
});
it('requires overwrite confirmation for an existing worksheet employee absent from both files', () => {
  const data = preview([]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: 0, kind: 'extra_hours', employee_id: 99, employee_name: 'Jordan Worker', hours: '68', extra_hours_mode: 'split', regular_hours: '68', overtime_hours: '0', employee_wage_rate_id: 7, wage_rate_label: 'Maintenance', wage_rate: '35.0', overwrite_required: true, saved_regular_hours: '2.0', saved_overtime_hours: '0.0' },
  ] };
  open(data);
  expect(screen.getByText('Baseline before client hours: 2.0 regular hours · 0.0 overtime hours.')).toBeTruthy();
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  expect(applyButton().disabled).toBe(true);
  fireEvent.click(screen.getByLabelText(/Replace existing hours, tips and direct loan deductions/));
  expect(applyButton().disabled).toBe(false);
});

it('requires renewed overwrite confirmation when selecting a revision adds an existing client-only employee', () => {
  const data = preview([]);
  data.portal_source = null;
  data.preview.matched[0].overwrite_required = true;
  data.pending_portal_source = { submission_id: 20, revision: 2, period_id: 90, changes: [], no_changes: false };
  data.pending_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: 0, kind: 'extra_hours', employee_id: 99, employee_name: 'Jordan Worker', hours: '68', extra_hours_mode: 'split', regular_hours: '68', overtime_hours: '0', employee_wage_rate_id: 7, wage_rate_label: 'Maintenance', wage_rate: '35.0', overwrite_required: true, saved_regular_hours: '2.0', saved_overtime_hours: '0.0' },
  ] };
  open(data);
  fireEvent.click(screen.getByLabelText(/Replace existing hours, tips and direct loan deductions/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(screen.getByLabelText(/Use this import for the client’s /));
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  expect((screen.getByLabelText(/Replace existing hours, tips and direct loan deductions/) as HTMLInputElement).checked).toBe(false);
  expect(applyButton().disabled).toBe(true);
  fireEvent.click(screen.getByLabelText(/Replace existing hours, tips and direct loan deductions/));
  expect(applyButton().disabled).toBe(false);
});


it('requires a deliberate pay choice when client and existing or workbook pay differ', async () => {
  const data = preview([ownerSaved]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: 0, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', amount: '5000', saved_period_pay: '4500.0', workbook_period_pay: '4000', pay_conflict: true },
  ] };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  open(data);
  expect(screen.getByText('Existing pay: $4,500.00')).toBeTruthy();
  expect(screen.getByText('Workbook pay: $4,000.00')).toBeTruthy();
  expect((screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement).disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Pay choice for Morgan Owner'), { target: { value: 'workbook' } });
  expect((screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement).disabled).toBe(true);
  fireEvent.change(screen.getByLabelText("Reason for changing Morgan Owner's entry"), { target: { value: 'Verified workbook pay' } });
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  fireEvent.click(screen.getByLabelText(/Replace existing hours, tips and direct loan deductions/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({ reviewed_changes: [expect.objectContaining({ pay_choice: 'workbook', saved_period_pay: '4500.0', workbook_period_pay: '4000' })] }), expect.any(Function)));
});

it('asks before the client’s owner pay replaces saved pay even when the owner’s file row replaces nothing', async () => {
  // Saved pay alone isn't replaced by the files, so only the client change needs the confirmation.
  const data = preview([{ ...ownerSaved, current_period_pay: '3000.00', overwrite_required: false }]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: 0, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', amount: '4500.00', saved_period_pay: '3000.0', pay_conflict: true, overwrite_required: true },
  ] };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  open(data);
  fireEvent.change(screen.getByLabelText('Pay choice for Morgan Owner'), { target: { value: 'client' } });
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  expect(applyButton().disabled).toBe(true);
  expect(screen.getByText('Apply is off: “Replace existing hours, tips and direct loan deductions” isn’t ticked.')).toBeTruthy();
  fireEvent.click(screen.getByLabelText(/Replace existing hours, tips and direct loan deductions with the reviewed source values for Morgan Owner\./));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({ force_overwrite: true, overwrite_employee_ids: [2] }), expect.any(Function)));
});

it('names each person once in the replace confirmation', async () => {
  const data = preview([{ ...ownerSaved, overwrite_required: true }]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: 0, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', amount: '4500.00', saved_period_pay: '4500.0', overwrite_required: true },
    { change_index: 1, kind: 'extra_hours', employee_id: 99, employee_name: 'Jordan Worker', hours: '8', extra_hours_mode: 'split', regular_hours: '8', overtime_hours: '0', employee_wage_rate_id: 7, wage_rate_label: 'Maintenance', wage_rate: '35.0', overwrite_required: true, saved_regular_hours: '2.0', saved_overtime_hours: '0.0' },
    { change_index: 2, kind: 'extra_hours', employee_id: 99, employee_name: 'Jordan Worker', hours: '4', extra_hours_mode: 'split', regular_hours: '4', overtime_hours: '0', employee_wage_rate_id: 8, wage_rate_label: 'Front desk', wage_rate: '30.0', overwrite_required: true, saved_regular_hours: '2.0', saved_overtime_hours: '0.0' },
  ] };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  open(data);
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  fireEvent.click(screen.getByLabelText(/Replace existing hours, tips and direct loan deductions with the reviewed source values for Morgan Owner, Jordan Worker\./));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({ force_overwrite: true, overwrite_employee_ids: [2, 99] }), expect.any(Function)));
});

it('lets staff decline an invalid client row with a required reason and records the decision', async () => {
  const data = preview([]);
  data.client_change_prefill = { submission_id: 20, revision: 2, earlier_extra_hours: [
    { employee_id: 99, employee_name: 'Jordan Worker', hours: '68', keep_counts: [1, 0] },
  ], rows: [
    { change_index: 0, kind: 'extra_hours', employee_id: 99, employee_name: 'Jordan Worker', hours: '68', extra_hours_mode: 'split', regular_hours: '68', overtime_hours: '0', error: 'Employee is excluded' },
  ] };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  open(data);
  expect(screen.queryByText('Hours to remove')).toBeNull();
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Jordan Worker'));
  expect((screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement).disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Reason for declining Jordan Worker'), { target: { value: 'Not working this period' } });
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    confirmed_extra_hours_removal_employee_ids: [], reviewed_changes: [{ change_index: 0, hours: '68', decision: 'decline', reason: 'Not working this period' }],
  }), expect.any(Function)));
});

it('requires confirmation when the only client change is removal of earlier extra hours', async () => {
  const data = preview([]);
  const removal = 'Avery Example: remove the 4 extra hours previously sent for this payroll.';
  data.client_change_prefill = { submission_id: 20, revision: 2, earlier_extra_hours: [
    { employee_id: 99, employee_name: 'Avery Example', hours: '4', keep_counts: [] },
  ], rows: [] };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  open(data);
  expect(screen.getByText(removal)).toBeTruthy();
  expect(applyButton().disabled).toBe(true);
  fireEvent.click(screen.getByLabelText(/Remove these hours from this payroll/));
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    confirm_client_changes: true, confirmed_extra_hours_removal_employee_ids: [99], reviewed_changes: [],
  }), expect.any(Function)));
});

it('rechecks the people losing earlier hours when their file or client row decisions change', () => {
  const data = preview([]);
  Object.assign(data.preview.matched[0], { pdf_employee_name: null, regular_hours: 0, total_hours: 0, total_tips: 80, loan_deduction: 25 });
  data.client_change_prefill = { submission_id: 20, revision: 2, earlier_extra_hours: [
    { employee_id: 1, employee_name: 'Avery Server', hours: '68', keep_counts: [1] },
  ], rows: [
    { change_index: 0, kind: 'extra_hours', employee_id: 1, employee_name: 'Avery Server', hours: '70', in_files: true,
      extra_hours_mode: 'split', regular_hours: '70', overtime_hours: '0' },
  ] };
  open(data);
  const confirmation = () => screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement;
  const outcome = () => screen.getAllByLabelText('Outcome for Server, Avery')[0];
  const removal = 'Avery Server: remove the 68 extra hours previously sent for this payroll.';
  expect(screen.queryByText(removal)).toBeNull();
  for (const disposition of ['excluded', 'deferred']) {
    fireEvent.click(confirmation());
    expect(confirmation().checked).toBe(true);
    fireEvent.change(outcome(), { target: { value: disposition } });
    expect(screen.getByText(removal)).toBeTruthy();
    expect(screen.getByText(/so their new extra hours can’t be paid here/)).toBeTruthy();
    expect(confirmation().checked).toBe(false);
    fireEvent.click(confirmation());
    // Leaving the row out isn't an answer about the client's hours.
    expect(applyButton()).toHaveProperty('disabled', true);
    fireEvent.change(outcome(), { target: { value: 'included' } });
    expect(screen.queryByText(/so their new extra hours can’t be paid here/)).toBeNull();
    expect(screen.queryByText(removal)).toBeNull();
    expect(confirmation().checked).toBe(false);
  }
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Avery Server'));
  expect(screen.getByText(removal)).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Reason for declining Avery Server'), { target: { value: 'Use the corrected file' } });
  fireEvent.click(confirmation());
  expect(confirmation().checked).toBe(true);
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Avery Server'));
  expect(screen.queryByText(removal)).toBeNull();
  expect(confirmation().checked).toBe(false);
});

it('needs an answer about the client’s hours when a finished file row is left out, then applies the decline', async () => {
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  const data = preview([row({ source_row_id: 2, employee_id: 3, employee_name: 'Jordan Cook', pdf_employee_name: 'Cook, Jordan' })]);
  data.client_change_prefill = { submission_id: 20, revision: 2, earlier_extra_hours: [
    { employee_id: 1, employee_name: 'Avery Server', hours: '68', keep_counts: [1] },
  ], rows: [
    { change_index: 0, kind: 'extra_hours', employee_id: 1, employee_name: 'Avery Server', hours: '70', in_files: true,
      extra_hours_mode: 'split', regular_hours: '70', overtime_hours: '0' },
  ] };
  open(data);
  const confirmation = () => screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement;
  fireEvent.click(confirmation());
  expect(applyButton().disabled).toBe(false);
  fireEvent.change(screen.getAllByLabelText('Outcome for Server, Avery')[0], { target: { value: 'excluded' } });
  fireEvent.change(screen.getAllByLabelText('Reason for Server, Avery')[0], { target: { value: 'Pay this person next run' } });
  fireEvent.click(confirmation());
  expect(applyButton().disabled).toBe(true);
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Avery Server'));
  fireEvent.change(screen.getByLabelText('Reason for declining Avery Server'), { target: { value: 'Pay these hours next run' } });
  if (!confirmation().checked) fireEvent.click(confirmation());
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    confirmed_extra_hours_removal_employee_ids: [1],
    reviewed_changes: [expect.objectContaining({ change_index: 0, decision: 'decline', reason: 'Pay these hours next run' })],
  }), expect.any(Function)));
});

it.each([true, false])('names a worker with a partial decline and clears confirmation (file row: %s)', async (inFiles) => {
  const data = preview(inFiles ? [row({ source_row_id: 2, employee_id: 99, employee_name: 'Jordan Worker',
    pdf_employee_name: null, regular_hours: 0, total_hours: 0, total_tips: 80, loan_deduction: 25 })] : []);
  data.client_change_prefill = { submission_id: 20, revision: 2, earlier_extra_hours: [
    { employee_id: 99, employee_name: 'Jordan Worker', hours: '68', keep_counts: inFiles ? [2] : [2, 0] },
  ], rows: ['30', '40'].map((hours, change_index) => ({
    change_index, kind: 'extra_hours', employee_id: 99, employee_name: 'Jordan Worker', hours, in_files: inFiles,
    extra_hours_mode: 'split', regular_hours: hours, overtime_hours: '0', wage_rate: '35',
  })) };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  open(data);
  const confirmation = () => screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement;
  const removal = 'Jordan Worker: remove the 68 extra hours previously sent for this payroll.';
  const declines = () => screen.getAllByRole('checkbox', { name: 'Don’t apply this change for Jordan Worker' });
  const reasons = () => screen.getAllByLabelText('Reason for declining Jordan Worker');
  expect(screen.queryByText(removal)).toBeNull();
  fireEvent.click(confirmation());
  fireEvent.click(declines()[1]);
  fireEvent.change(reasons()[0], { target: { value: 'Use only the first entry' } });
  expect(screen.getByText(removal)).toBeTruthy();
  expect(confirmation().checked).toBe(false);

  fireEvent.click(confirmation());
  fireEvent.click(declines()[0]);
  fireEvent.change(reasons()[0], { target: { value: 'Leave the earlier pay in place' } });
  expect(screen.queryByText(removal) !== null).toBe(inFiles);
  expect(confirmation().checked).toBe(false);
  fireEvent.click(declines()[0]);
  expect(screen.getByText(removal)).toBeTruthy();
  expect(confirmation().checked).toBe(false);

  fireEvent.click(confirmation());
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    confirmed_extra_hours_removal_employee_ids: [99],
    reviewed_changes: [expect.objectContaining({ change_index: 0, regular_hours: '30' }),
      expect.objectContaining({ change_index: 1, decision: 'decline' })],
  }), expect.any(Function)));
});

function skippedOwnerPreview() {
  const data = preview([ownerMissing]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [
    { change_index: -2, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', requires_pay_decision: true },
  ] };
  return data;
}

it('requires a fresh amount or reasoned no-pay decision for earlier client owner pay', async () => {
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: { id: 9 } });
  open(skippedOwnerPreview());
  expect(ownerInput().value).toBe('');
  expect(applyButton().disabled).toBe(true);
  expect(screen.getByText(/Earlier client pay is no longer selected/)).toBeTruthy();
  fireEvent.change(ownerInput(), { target: { value: '3000' } });
  fireEvent.click(screen.getByLabelText(/I checked the pay/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({ reviewed_changes: [{ change_index: -2, amount: '3000' }] }), expect.any(Function)));
  expect(mocks.updateItem).not.toHaveBeenCalled();
});

it.each(['no-pay choice', 'row exclusion'])('applies %s as a reasoned no-pay decision inside the review', async mode => {
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: { id: 9 } });
  open(skippedOwnerPreview());
  if (mode === 'no-pay choice') {
    fireEvent.click(screen.getByLabelText('No pay this period for Morgan Owner'));
  } else {
    fireEvent.change(screen.getAllByLabelText('Outcome for Owner, Morgan')[0], { target: { value: 'excluded' } });
  }
  expect(applyButton().disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Reason for no pay for Morgan Owner'), { target: { value: 'Client confirmed no pay' } });
  fireEvent.click(screen.getByLabelText(/I checked the pay/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    reviewed_changes: [{ change_index: -2, amount: '', decision: 'no_pay', reason: 'Client confirmed no pay' }],
    rows: expect.arrayContaining([expect.objectContaining({ id: 2, disposition: 'excluded', disposition_reason: 'Client confirmed no pay' })]),
  }), expect.any(Function)));
});

it('keeps adjustment and decline reasons independent', () => {
  const data = preview([ownerMissing]);
  data.client_change_prefill = { submission_id: 20, revision: 2, rows: [{ change_index: 0, kind: 'owner_pay', employee_id: 2, employee_name: 'Morgan Owner', amount: '5000' }] };
  open(data);
  fireEvent.change(ownerInput(), { target: { value: '4900' } });
  fireEvent.change(screen.getByLabelText("Reason for changing Morgan Owner's entry"), { target: { value: 'Corrected amount' } });
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Morgan Owner'));
  const decline = screen.getByLabelText('Reason for declining Morgan Owner');
  expect(decline).toHaveProperty('value', '');
  fireEvent.change(decline, { target: { value: 'Not applicable' } });
  fireEvent.click(screen.getByLabelText('Don’t apply this change for Morgan Owner'));
  expect(screen.getByLabelText("Reason for changing Morgan Owner's entry")).toHaveProperty('value', 'Corrected amount');
});

it('keeps the reviewed import in place, shows a busy Apply button, and permits retry after failure', async () => {
  let fail!: (error: Error) => void;
  mocks.applyImport.mockImplementationOnce(() => new Promise((_, reject) => { fail = reject; }));
  open(preview([]));
  await waitFor(() => expect(applyButton().disabled).toBe(false));
  fireEvent.click(applyButton());
  const applying = screen.getByRole('button', { name: 'Applying import…' });
  expect(applying.getAttribute('aria-busy')).toBe('true');
  expect(applying).toHaveProperty('disabled', true);
  expect(screen.getByRole('button', { name: 'Back' })).toHaveProperty('disabled', true);
  expect(screen.getAllByRole('status').some(status => status.lastElementChild?.textContent === 'Importing payroll data and calculating taxes…')).toBe(true);
  expect(screen.getByRole('region', { name: 'Source row for Avery Server' }).closest('[inert]')).toBeTruthy();
  fireEvent.click(applying);
  expect(mocks.applyImport).toHaveBeenCalledOnce();
  fail(new Error('Synthetic import failure'));
  await waitFor(() => expect(applyButton().disabled).toBe(false));
  expect(screen.getByText('Synthetic import failure')).toBeTruthy();
});

it('shows live regular/overtime hours and gross pay delta for biweekly workweek changes and updates when switching weeks', async () => {
  const data = preview([]);
  data.client_change_prefill = {
    submission_id: 20,
    revision: 2,
    rows: [
      {
        change_index: 0,
        kind: 'extra_hours',
        employee_id: 1,
        employee_name: 'Avery Server',
        hours: '6.5',
        extra_hours_mode: 'workweek',
        workweek: 2,
        workweeks: [
          { index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' },
          { index: 2, start_date: '2026-06-21', end_date: '2026-06-27', label: 'Jun 21–27' },
        ],
        employee_wage_rate_id: 7,
        wage_rate_label: 'Primary',
        wage_rate: '20.0',
        baseline_regular_hours: '75.0',
        baseline_overtime_hours: '5.0',
        baseline_week1_hours: '45.0',
        baseline_week2_hours: '35.0',
      },
    ],
  };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: { id: 9 } });
  open(data);

  const previewBox = screen.getByRole('region', { name: 'Resulting hours and gross pay difference for Avery Server' });
  expect(previewBox.textContent).toContain('80.00 regular · 6.50 overtime');
  expect(previewBox.textContent).toContain('+$145.00');

  fireEvent.click(screen.getByRole('button', { name: 'Week 1 (Jun 14–20)' }));
  expect(previewBox.textContent).toContain('75.00 regular · 11.50 overtime');
  expect(previewBox.textContent).toContain('+$195.00');

  // Changing the workweek requires an edit reason before confirmation
  expect((screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement).disabled).toBe(true);
  fireEvent.change(screen.getByLabelText("Reason for changing Avery Server's entry"), { target: { value: 'Worked in week 1 per timesheet' } });
  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    confirm_client_changes: true,
    reviewed_changes: [{ change_index: 0, hours: '6.5', workweek: 1, baseline_regular_hours: '75.0', baseline_overtime_hours: '5.0', reason: 'Worked in week 1 per timesheet' }],
  }), expect.any(Function)));
});

it('shows live split preview (+$155.00 for 4 reg + 2.5 OT at $20/hr) and blocks pending unclassified rows until staff picks a week or split', async () => {
  const data = preview([]);
  data.client_change_prefill = {
    submission_id: 20,
    revision: 2,
    rows: [
      {
        change_index: 0,
        kind: 'extra_hours',
        employee_id: 1,
        employee_name: 'Avery Server',
        hours: '6.5',
        extra_hours_mode: 'split',
        needs_classification: true,
        employee_wage_rate_id: 7,
        wage_rate_label: 'Service',
        wage_rate: '20.0',
        baseline_regular_hours: '70.0',
        baseline_overtime_hours: '2.0',
      },
    ],
  };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: { id: 9 } });
  open(data);

  expect(screen.getByText(/without a regular\/overtime split/)).toBeTruthy();
  expect((screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement).disabled).toBe(true);
  expect(applyButton().disabled).toBe(true);

  fireEvent.change(screen.getByLabelText('Regular hours for Avery Server'), { target: { value: '4' } });
  fireEvent.change(screen.getByLabelText('Overtime hours for Avery Server'), { target: { value: '2.5' } });
  const previewBox = screen.getByRole('region', { name: 'Resulting hours and gross pay difference for Avery Server' });
  expect(previewBox.textContent).toContain('74.00 regular · 4.50 overtime');
  expect(previewBox.textContent).toContain('+$155.00');

  fireEvent.click(screen.getByLabelText(/I checked the pay, hours and vacation/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    reviewed_changes: [{ change_index: 0, regular_hours: '4', overtime_hours: '2.5', hours: '6.5', baseline_regular_hours: '70.0', baseline_overtime_hours: '2.0' }],
  }), expect.any(Function)));
});

it('shows straight-time preview with 0 OT for 1099 contractors', () => {
  const data = preview([]);
  data.client_change_prefill = {
    submission_id: 20,
    revision: 2,
    rows: [
      {
        change_index: 0,
        kind: 'extra_hours',
        employee_id: 99,
        employee_name: 'Casey Contractor',
        hours: '6.5',
        extra_hours_mode: 'straight_time',
        is_contractor: true,
        employee_wage_rate_id: 8,
        wage_rate_label: 'Contract',
        wage_rate: '20.0',
        baseline_regular_hours: '75.0',
        baseline_overtime_hours: '0.0',
      },
    ],
  };
  open(data);
  const previewBox = screen.getByRole('region', { name: 'Resulting hours and gross pay difference for Casey Contractor' });
  expect(previewBox.textContent).toContain('81.50 regular · 0.00 overtime');
  expect(previewBox.textContent).toContain('+$130.00');
  expect(previewBox.textContent).toContain('(straight time)');
  expect(screen.getByText(/1099 contractor · straight time only/)).toBeTruthy();
});

it('shows exact gross pay delta for rates with more than two decimals ($20.125/hr -> +$60.38) and per-line rounding ($10.50 -> +$0.52)', () => {
  const data = preview([]);
  data.client_change_prefill = {
    submission_id: 20,
    revision: 2,
    rows: [
      {
        change_index: 0,
        kind: 'extra_hours',
        employee_id: 1,
        employee_name: 'Avery Server',
        hours: '2',
        extra_hours_mode: 'split',
        regular_hours: '0',
        overtime_hours: '2',
        employee_wage_rate_id: 7,
        wage_rate_label: 'Service',
        wage_rate: '20.125',
        baseline_regular_hours: '40.0',
        baseline_overtime_hours: '0.0',
      },
      {
        change_index: 1,
        kind: 'extra_hours',
        employee_id: 99,
        employee_name: 'Jordan Worker',
        hours: '0.05',
        extra_hours_mode: 'split',
        regular_hours: '0.05',
        overtime_hours: '0',
        employee_wage_rate_id: 8,
        wage_rate_label: 'Primary',
        wage_rate: '10.50',
        baseline_regular_hours: '0.01',
        baseline_overtime_hours: '0.00',
        baseline_line_regular_hours: '0.01',
        baseline_line_overtime_hours: '0.00',
      },
    ],
  };
  open(data);
  const fractionalRateBox = screen.getByRole('region', { name: 'Resulting hours and gross pay difference for Avery Server' });
  expect(fractionalRateBox.textContent).toContain('+$60.39');
  const roundingBox = screen.getByRole('region', { name: 'Resulting hours and gross pay difference for Jordan Worker' });
  expect(roundingBox.textContent).toContain('+$0.52');
});

it('shows cumulative regular/overtime hours and combined gross delta when two split rows target the same employee', () => {
  const data = preview([]);
  data.client_change_prefill = {
    submission_id: 20,
    revision: 2,
    rows: [
      {
        change_index: 0,
        kind: 'extra_hours',
        employee_id: 1,
        employee_name: 'Avery Server',
        hours: '1',
        extra_hours_mode: 'split',
        regular_hours: '1',
        overtime_hours: '0',
        employee_wage_rate_id: 7,
        wage_rate_label: 'Service',
        wage_rate: '20.0',
        baseline_regular_hours: '39.0',
        baseline_overtime_hours: '0.0',
      },
      {
        change_index: 1,
        kind: 'extra_hours',
        employee_id: 1,
        employee_name: 'Avery Server',
        hours: '1',
        extra_hours_mode: 'split',
        regular_hours: '1',
        overtime_hours: '0',
        employee_wage_rate_id: 7,
        wage_rate_label: 'Service',
        wage_rate: '20.0',
        baseline_regular_hours: '39.0',
        baseline_overtime_hours: '0.0',
      },
    ],
  };
  open(data);
  const boxes = screen.getAllByRole('region', { name: 'Resulting hours and gross pay difference for Avery Server' });
  expect(boxes).toHaveLength(2);
  expect(boxes[0].textContent).toContain('40.00 regular · 0.00 overtime');
  expect(boxes[0].textContent).toContain('+$20.00');
  expect(boxes[1].textContent).toContain('41.00 regular · 0.00 overtime');
  expect(boxes[1].textContent).toContain('Combined for Avery Server: +$40.00');
});

it('shows cumulative regular/overtime hours and combined gross delta when two workweek rows target the same employee', () => {
  const data = preview([]);
  data.client_change_prefill = {
    submission_id: 20,
    revision: 2,
    rows: [
      {
        change_index: 0,
        kind: 'extra_hours',
        employee_id: 1,
        employee_name: 'Avery Server',
        hours: '4',
        extra_hours_mode: 'workweek',
        workweek: 1,
        workweeks: [
          { index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' },
          { index: 2, start_date: '2026-06-21', end_date: '2026-06-27', label: 'Jun 21–27' },
        ],
        employee_wage_rate_id: 7,
        wage_rate_label: 'Primary',
        wage_rate: '20.0',
        baseline_regular_hours: '73.0',
        baseline_overtime_hours: '0.0',
        baseline_week1_hours: '38.0',
        baseline_week2_hours: '35.0',
      },
      {
        change_index: 1,
        kind: 'extra_hours',
        employee_id: 1,
        employee_name: 'Avery Server',
        hours: '6.5',
        extra_hours_mode: 'workweek',
        workweek: 2,
        workweeks: [
          { index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' },
          { index: 2, start_date: '2026-06-21', end_date: '2026-06-27', label: 'Jun 21–27' },
        ],
        employee_wage_rate_id: 7,
        wage_rate_label: 'Primary',
        wage_rate: '20.0',
        baseline_regular_hours: '73.0',
        baseline_overtime_hours: '0.0',
        baseline_week1_hours: '38.0',
        baseline_week2_hours: '35.0',
      },
    ],
  };
  open(data);
  const boxes = screen.getAllByRole('region', { name: 'Resulting hours and gross pay difference for Avery Server' });
  expect(boxes).toHaveLength(2);
  expect(boxes[0].textContent).toContain('75.00 regular · 2.00 overtime');
  expect(boxes[0].textContent).toContain('+$100.00');
  expect(boxes[1].textContent).toContain('80.00 regular · 3.50 overtime');
  expect(boxes[1].textContent).toContain('+$145.00');
  expect(boxes[1].textContent).toContain('Combined for Avery Server: +$245.00');
});

it('clamps single-workweek Apply payload to week 1 and clears client-change confirmation when job selection changes', async () => {
  const twoRates = row({
    source_row_id: 1,
    wage_rate_options: [{ id: 11, label: 'Main Kitchen', rate: 20 }, { id: 12, label: 'Shared Kitchen', rate: 20 }],
    selected_wage_rate_id: 11,
  });
  const data = preview([]);
  data.preview.matched = [twoRates];
  data.client_change_prefill = {
    submission_id: 20,
    revision: 2,
    rows: [
      {
        change_index: 0,
        kind: 'extra_hours',
        employee_id: 1,
        employee_name: 'Avery Server',
        hours: '2',
        extra_hours_mode: 'workweek',
        workweek: 2,
        workweeks: [{ index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' }],
        employee_wage_rate_id: 11,
        wage_rate_label: 'Main Kitchen',
        wage_rate: '20.0',
        baseline_regular_hours: '38.0',
        baseline_overtime_hours: '0.0',
        baseline_week1_hours: '38.0',
        baseline_week2_hours: '0.0',
        preview_token: 'tok-single-week',
      },
    ],
  };
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: { id: 9 } });
  open(data);

  const confirmBox = screen.getByLabelText(/I checked the pay, hours and vacation/) as HTMLInputElement;
  fireEvent.click(confirmBox);
  expect(confirmBox.checked).toBe(true);
  expect(applyButton().disabled).toBe(false);

  // Changing the job selector clears the confirmation checkbox
  fireEvent.change(screen.getAllByLabelText('Job and rate for Avery Server')[0], { target: { value: '12' } });
  expect(confirmBox.checked).toBe(false);
  expect(applyButton().disabled).toBe(true);

  fireEvent.click(confirmBox);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({
    reviewed_changes: [expect.objectContaining({ change_index: 0, workweek: 1, preview_token: 'tok-single-week' })],
  }), expect.any(Function)));
});

it('disables the job and rate selector while a rematch is loading', async () => {
  const withLoanAndRates = row({
    source_row_id: 1,
    wage_rate_options: [{ id: 11, label: 'Main Kitchen', rate: 20 }, { id: 12, label: 'Shared Kitchen', rate: 20 }],
    selected_wage_rate_id: 11,
    installment_loan_setup: {
      action: 'resume',
      employee_loan_id: 42,
      name: 'Car Loan',
      current_balance: '100.00',
      payment_amount: '50.00',
      message: 'Car Loan is paused.',
    },
  });
  const data = preview([]);
  data.preview.matched = [withLoanAndRates];
  data.source_package.documents = [{ id: 1, source_role: 'revel_hours', filename: 'revel.pdf', content_type: 'application/pdf', byte_size: 100 }];
  data.loan_setup = { allowed: true, reason: null };

  let resolveRematch!: (value: ImportPreviewResponse) => void;
  mocks.setUpImportInstallmentLoan.mockResolvedValue({ already_set_up: false });
  mocks.previewPortalSubmission.mockReturnValue(new Promise<ImportPreviewResponse>((resolve) => {
    resolveRematch = resolve;
  }));

  open(data);
  const jobSelect = screen.getAllByLabelText('Job and rate for Avery Server')[0] as HTMLSelectElement;
  expect(jobSelect.disabled).toBe(false);

  fireEvent.click(screen.getAllByRole('button', { name: 'Resume Car Loan' })[0]);
  await waitFor(() => expect(mocks.previewPortalSubmission).toHaveBeenCalled());
  expect(jobSelect.disabled).toBe(true);

  const refreshed = preview([]);
  refreshed.preview.matched = [{ ...withLoanAndRates, installment_loan_setup: undefined }];
  refreshed.source_package.documents = data.source_package.documents;
  resolveRematch(refreshed);

  await waitFor(() => expect((screen.getAllByLabelText('Job and rate for Avery Server')[0] as HTMLSelectElement).disabled).toBe(false));
});

it('asks before replacing a row another import saved and sends only the people it named', async () => {
  const data = preview([]);
  data.preview.matched[0].overwrite_required = true;
  mocks.applyImport.mockResolvedValue({ results: { success: [], errors: [] }, pay_period: {} });
  open(data);
  expect(applyButton().disabled).toBe(true);
  expect(screen.getByText('Apply is off: “Replace existing hours, tips and direct loan deductions” isn’t ticked.')).toBeTruthy();
  fireEvent.click(screen.getByLabelText(/Replace existing hours, tips and direct loan deductions with the reviewed source values for Avery Server/));
  expect(applyButton().disabled).toBe(false);
  fireEvent.click(applyButton());
  await waitFor(() => expect(mocks.applyImport).toHaveBeenCalledWith(9, expect.objectContaining({ force_overwrite: true, overwrite_employee_ids: [1] }), expect.any(Function)));
});

it('shows each row’s tips and whether they go on the check or were already paid out', () => {
  const paidOut = row({ source_row_id: 2, employee_id: 2, employee_name: 'Blake Runner', pdf_employee_name: 'Runner, Blake', total_tips: 30, tips_already_paid: true });
  const data = preview([paidOut]);
  data.preview.matched[0] = { ...data.preview.matched[0], total_tips: 45.5, tips_already_paid: false };
  open(data);
  // The phone cards and the desktop table both render in jsdom.
  expect(screen.getAllByText('$45.50').length).toBeGreaterThan(0);
  expect(screen.getAllByText('Paid in check').length).toBeGreaterThan(0);
  expect(screen.getAllByText('$30.00').length).toBeGreaterThan(0);
  expect(screen.getAllByText('Already paid out').length).toBeGreaterThan(0);
});
