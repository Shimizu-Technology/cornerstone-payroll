// @vitest-environment jsdom
import { act, cleanup, fireEvent, render as rtlRender, screen, waitFor, within } from '@testing-library/react';
import type { ReactElement } from 'react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { webcrypto } from 'node:crypto';
import { DEFAULT_CORNERSTONE_WORKBOOK_DESCRIPTOR, DEFAULT_MOSA_DESCRIPTOR } from '@/lib/importSources';
import { MemoryRouter } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { SubmissionForm } from './SubmissionForm';
import { changeSummary } from '@/lib/payrollSubmissionFormat';
import type { PeriodDetail, SubmissionRevision } from '@/services/payrollSubmissions';
import type { ClientDocument } from '@/services/api';

const mocks = vi.hoisted(() => ({ submit: vi.fn(), employees: vi.fn(), downloadTemplate: vi.fn(), checkHoursReport: vi.fn(), loans: vi.fn() }));
const viewer = vi.hoisted(() => ({ only: false, messagesOff: false }));
vi.mock('@/hooks/useMessageFirmBlock', () => ({ useMessageFirmBlock: () => viewer.messagesOff ? 'no_messages' : null }));
vi.mock('@/hooks/useFirmContact', () => ({ useFirmContact: () => ({
  ready: true, contact: { firm_name: 'Tasa Bookkeeping', support_phone: '671-555-0100', support_email: 'office@example.test' },
}) }));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => viewer.only }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeOrganizationName: 'Tasa Bookkeeping' }) }));
vi.mock('@/services/payrollSubmissions', async original => ({
  ...await original<typeof import('@/services/payrollSubmissions')>(),
  clientPayrollSubmissionsApi: mocks,
}));
const render = (ui: ReactElement) => rtlRender(ui, { wrapper: ({ children }) => <MemoryRouter><FeedbackProvider>{children}</FeedbackProvider></MemoryRouter> });
// The message beside the field; the toast is a separate alert.
const fieldError = (): HTMLElement => document.querySelector<HTMLElement>('[data-field-error]')!;
const findFieldError = (): Promise<HTMLElement> => waitFor(() => { const node = fieldError(); if (!node) throw new Error('No field error'); return node; });
const period = { ref: '9', submissions: [] } as unknown as PeriodDetail;
const pdf = () => new File(['%PDF'], 'revel.pdf', { type: 'application/pdf' });
const workbook = () => new File(['workbook'], 'tips.XLSX');
beforeEach(() => { viewer.only = false; viewer.messagesOff = false; vi.stubGlobal('crypto', webcrypto); vi.clearAllMocks(); mocks.employees.mockResolvedValue([]); mocks.loans.mockResolvedValue([]); mocks.submit.mockResolvedValue({ data: period, outcome: 'created' }); mocks.downloadTemplate.mockResolvedValue({ blob: new Blob(['csv']), filename: 'workbook.csv' }); mocks.checkHoursReport.mockResolvedValue({ data: { start_date: null, end_date: null, matches: null } }); });
afterEach(() => { cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });
const send = () => fireEvent.click(screen.getByRole('button', { name: 'Send to Tasa Bookkeeping' }));
const add = (name: string | RegExp) => fireEvent.click(within(screen.getByRole('group', { name: 'Add something else' })).getByRole('button', { name }));
const uploadPdf = () => fireEvent.change(screen.getByLabelText('Revel hours report (PDF)'), { target: { files: [pdf()] } });

it('starts a first send on Attach with the file button showing, and still needs the tips sheet', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  expect(screen.getByLabelText('Attach the Excel file')).toHaveProperty('checked', true);
  expect(screen.getByLabelText('Tips & loans Excel file')).toBeTruthy();
  uploadPdf(); fireEvent.click(screen.getByLabelText('No, nothing else changed')); send();
  expect(await findFieldError()).toHaveProperty('textContent', 'Attach the tips & loans Excel file');
  expect(mocks.submit).not.toHaveBeenCalled();
});

it.each(['attach', 'link', 'none'] as const)('sends an explicit %s choice independently of no changes', async choice => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf(); fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText({ attach: 'Attach the Excel file', link: 'Send a link instead', none: 'No tips or loans this period' }[choice]));
  if (choice === 'attach') fireEvent.change(screen.getByLabelText('Tips & loans Excel file'), { target: { files: [workbook()] } });
  if (choice === 'link') fireEvent.change(screen.getByLabelText('Link to the Excel file (https://)'), { target: { value: 'https://example.test/workbook' } });
  send(); await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.get('intake_source_type')).toBe('mosa_revel');
  expect(form.get('workbook_choice')).toBe(choice); expect(form.get('no_changes')).toBe('true');
  expect(form.get('changes')).toBe('[]');
  expect(form.get('changes_workbook') !== null).toBe(choice === 'attach');
  expect(form.get('changes_link_url') !== null).toBe(choice === 'link');
});

it('asks about Excel in Other files and moves it into the visible workbook slot', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  const otherFiles = screen.getByLabelText('Other files') as HTMLInputElement;
  await userEvent.upload(otherFiles, workbook());
  expect(within(screen.getByRole('list', { name: 'Other files to send' })).getByText('tips.XLSX')).toBeTruthy();
  expect(screen.getByText(/Is this the tips & loans Excel file/)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Yes, use it as the tips & loans Excel file' }));
  expect(screen.getByLabelText('Attach the Excel file')).toHaveProperty('checked', true);
  expect(within(screen.getByRole('list', { name: 'Tips & loans Excel file: chosen file' })).getByRole('button', { name: 'Remove tips.XLSX' })).toBeTruthy();
  expect(screen.queryByRole('list', { name: 'Other files to send' })).toBeNull();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  send(); await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.get('changes_workbook')).toBeTruthy(); expect(form.getAll('attachments[]')).toEqual([]);
});

it('carries both source slots forward and lets the client explicitly replace the workbook choice', async () => {
  const current = { id: 1, revision: 1, current: true, superseded: false, submitted_at: '2026-11-14T00:00:00Z', no_changes: true, workbook_choice: 'attach', changes: [], documents: [
    { role: 'revel_payroll', file_size: 1, file_name: 'revel.pdf', document: { id: 1 } as ClientDocument },
    { role: 'changes_workbook', file_size: 1, file_name: 'tips.xlsx', document: { id: 2 } as ClientDocument },
  ] } as SubmissionRevision;
  render(<SubmissionForm period={period} current={current} onSent={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect((mocks.submit.mock.calls[0][1] as FormData).getAll('keep_document_ids[]')).toEqual(['1', '2']);
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledTimes(2));
  expect((mocks.submit.mock.calls[1][1] as FormData).getAll('keep_document_ids[]')).toEqual(['1']);
});

it('reuses an interrupted submission key only for identical bytes', async () => {
  mocks.submit.mockRejectedValue(new Error('Connection interrupted'));
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('Attach the Excel file'));
  const input = screen.getByLabelText('Tips & loans Excel file');
  fireEvent.change(input, { target: { files: [new File(['original'], 'tips.xlsx', { lastModified: 1 })] } });
  send(); await screen.findByText('Connection interrupted');
  const firstKey = (mocks.submit.mock.calls[0][1] as FormData).get('idempotency_key');
  send(); await waitFor(() => expect(mocks.submit).toHaveBeenCalledTimes(2));
  await screen.findByText('Connection interrupted');
  expect((mocks.submit.mock.calls[1][1] as FormData).get('idempotency_key')).toBe(firstKey);
  fireEvent.change(input, { target: { files: [new File(['correct!'], 'tips.xlsx', { lastModified: 1 })] } });
  send(); await waitFor(() => expect(mocks.submit).toHaveBeenCalledTimes(3));
  expect((mocks.submit.mock.calls[2][1] as FormData).get('idempotency_key')).not.toBe(firstKey);
});

const keptRevision = { id: 1, revision: 1, current: true, superseded: false, submitted_at: '2026-11-14T00:00:00Z', no_changes: true, workbook_choice: 'attach', changes: [], documents: [
  { role: 'revel_payroll', file_size: 1, file_name: 'revel.pdf', document: { id: 1 } as ClientDocument },
  { role: 'changes_workbook', file_size: 1, file_name: 'old.xlsx', document: { id: 2 } as ClientDocument },
] } as SubmissionRevision;

it('downloads a blank sheet under the name the page uses, and exposes no CSV copy', async () => {
  const blob = new Blob(['synthetic workbook']);
  mocks.downloadTemplate.mockResolvedValue({ blob, filename: 'change-workbook.xlsx' });
  const createObjectURL = vi.fn(() => 'blob:change-workbook');
  const revokeObjectURL = vi.fn();
  vi.stubGlobal('URL', { ...URL, createObjectURL, revokeObjectURL });
  const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(function (this: HTMLAnchorElement) {
    expect(this.download).toBe('Tips & loans Excel file 2026-12-18.xlsx');
  });
  render(<SubmissionForm period={{ ...period, pay_date: '2026-12-18', intake_descriptor: DEFAULT_MOSA_DESCRIPTOR }} onSent={vi.fn()} />);

  expect(screen.queryByRole('button', { name: /CSV/ })).toBeNull();
  const slot = screen.getByRole('group', { name: '2. Tips & loans Excel file' });
  expect(within(slot).getByText('Hours, vacation and raises go on this page, not in the sheet.')).toBeTruthy();
  fireEvent.click(within(slot).getByRole('button', { name: /^Download a blank tips & loans Excel file/ }));

  await waitFor(() => expect(click).toHaveBeenCalledOnce());
  expect(mocks.downloadTemplate).toHaveBeenCalledWith('9', 'xlsx');
  expect(createObjectURL).toHaveBeenCalledWith(blob);
  expect(revokeObjectURL).toHaveBeenCalledWith('blob:change-workbook');
});

it('only carries supporting attachments from the previous Revel revision after a format switch', async () => {
  const current: SubmissionRevision = { ...keptRevision, documents: [
    ...keptRevision.documents,
    { role: 'attachment', file_size: 1, file_name: 'support.txt', document: { id: 3 } as ClientDocument },
  ] };
  const onSent = vi.fn();
  const { rerender } = render(<SubmissionForm period={{ ...period, intake_descriptor: DEFAULT_MOSA_DESCRIPTOR }} current={current} onSent={onSent} />);
  expect(screen.getByText(/Keeping revel.pdf from what you sent/)).toBeTruthy();
  rerender(<SubmissionForm period={{ ...period, intake_descriptor: DEFAULT_CORNERSTONE_WORKBOOK_DESCRIPTOR }} current={current} onSent={onSent} />);
  expect(screen.queryByText(/Keeping (revel.pdf|old.xlsx)/)).toBeNull();
  expect(screen.getByRole('checkbox', { name: 'Keep support.txt' })).toHaveProperty('checked', true);

  await userEvent.upload(screen.getByLabelText('Hours workbook (Excel)'), workbook());
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));

  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.getAll('keep_document_ids[]')).toEqual(['3']);
  expect(form.get('intake_source_type')).toBe('cornerstone_workbook');
  expect((form.get('payroll_workbook') as File).name).toBe('tips.XLSX');
});

it('offers only this period’s Excel hours template, explains tips per whole row, and passes on upload notices', async () => {
  const notice = 'Cornerstone is still setting up your workweek, which it needs to work out overtime, so it will check these hours by hand. You don’t need to do anything.';
  mocks.submit.mockResolvedValue({ data: period, outcome: 'created', notices: [notice] });
  const onSent = vi.fn();
  render(<SubmissionForm period={{ ...period, intake_descriptor: DEFAULT_CORNERSTONE_WORKBOOK_DESCRIPTOR }} onSent={onSent} />);

  expect(screen.getByRole('button', { name: /^Download a blank hours workbook \(Excel\)/ })).toBeTruthy();
  // This one is for the hours, so nothing sends people away from it.
  expect(screen.queryByText(/not in the sheet/)).toBeNull();
  expect(screen.queryByRole('button', { name: /CSV/ })).toBeNull();
  expect((screen.getByLabelText('Hours workbook (Excel)') as HTMLInputElement).accept).toBe('.xlsx');
  expect(screen.getByText(/^Tips Already Paid is about the whole Tips amount on that row\. YES = the whole amount was already paid/).textContent)
    .toContain('NO = pay the whole amount in this check.');

  await userEvent.upload(screen.getByLabelText('Hours workbook (Excel)'), workbook());
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByRole('button', { name: /Send/ }));
  await waitFor(() => expect(onSent).toHaveBeenCalledWith(period, 'created', [notice]));
});

it('lists each workbook problem under the file, says the files were not sent, and clears both on a successful retry', async () => {
  const problems = ['Fix these in your workbook, then upload it again:', 'Row 2 (Employee 01): Week 1 Hours (7:30) was saved by Excel as a clock time.', 'Row 3: Employee ID 99 isn’t on your Cornerstone employee list.'];
  mocks.submit.mockRejectedValueOnce({ message: 'Invalid', data: { details: { payroll_workbook: problems } } });
  const onSent = vi.fn();
  render(<SubmissionForm period={{ ...period, intake_descriptor: DEFAULT_CORNERSTONE_WORKBOOK_DESCRIPTOR }} onSent={onSent} />);
  await userEvent.upload(screen.getByLabelText('Hours workbook (Excel)'), workbook());
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByRole('button', { name: /Send/ }));

  expect(await screen.findByText('Your files were not sent. Fix the items marked in the form, then send again.')).toBeTruthy();
  const list = screen.getByText(problems[0]).closest('[role="alert"]') as HTMLElement;
  expect(Array.from(list.querySelectorAll('li'), item => item.textContent)).toEqual(problems.slice(1));

  fireEvent.click(screen.getByRole('button', { name: /Send/ }));
  await waitFor(() => expect(onSent).toHaveBeenCalledOnce());
  expect(screen.queryByText(problems[1])).toBeNull();
  expect(screen.queryByText(/Your files were not sent/)).toBeNull();
});

it('prompts for corrected Excel despite a kept workbook and replaces the kept source', async () => {
  render(<SubmissionForm period={period} current={keptRevision} onSent={vi.fn()} />);
  await userEvent.upload(screen.getByLabelText('Other files'), workbook());
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(fieldError().textContent).toContain('confirm it is supporting material');
  fireEvent.click(screen.getByRole('button', { name: 'Use this as the tips & loans Excel file (replaces the one you sent Nov 14, 10:00 AM Guam time)' }));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.getAll('keep_document_ids[]')).toEqual(['1']);
  expect((form.get('changes_workbook') as File).name).toBe('tips.XLSX');
  expect(form.getAll('attachments[]')).toEqual([]);
});

it('retains new Excel with the old workbook only after explicit supporting-material confirmation', async () => {
  render(<SubmissionForm period={period} current={keptRevision} onSent={vi.fn()} />);
  await userEvent.upload(screen.getByLabelText('Other files'), workbook());
  fireEvent.click(screen.getByLabelText('These Excel files are supporting material, not the tips & loans Excel file'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.get('excel_attachments_supporting')).toBe('true');
  expect(form.getAll('keep_document_ids[]')).toEqual(['1', '2']);
  expect(form.getAll('attachments[]')).toHaveLength(1);
});

it('asks "Anything else changed?" before sending, without an error', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  expect(screen.getByText('Before you send, answer “Anything else changed this payday?”')).toBeTruthy();
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(fieldError()).toBeNull();
  expect(screen.queryByText(/were not sent/)).toBeNull();
  // Screen readers hear why Send didn't go through.
  expect(document.getElementById('anything-else-ask')).toHaveProperty('textContent', 'Answer this, then press Send again.');
  expect(document.getElementById('anything-else-ask')!.getAttribute('role')).toBe('status');
  expect(document.activeElement).toBe(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No, nothing else changed')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect((mocks.submit.mock.calls[0][1] as FormData).get('no_changes')).toBe('true');
});

it('asks for the change after a Yes with nothing added', () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('Yes, add what changed')); send();
  expect(fieldError().textContent).toBe('Add what changed, or answer No to “Anything else changed?”');
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(screen.getByRole('group', { name: 'Add something else' })).toBeTruthy();
});

it('warns, without blocking, when the hours report is for other dates', async () => {
  mocks.checkHoursReport.mockResolvedValue({ data: { start_date: '2026-10-19', end_date: '2026-11-01', matches: false } });
  const payday = { ...period, start_date: '2026-11-02', end_date: '2026-11-15', pay_date: '2026-11-20' } as PeriodDetail;
  render(<SubmissionForm period={payday} onSent={vi.fn()} />);
  uploadPdf();
  const warning = await screen.findByText(/The hours report you chose .* is for Oct 19/);
  expect(warning.textContent).toContain('but the Nov 20, 2026 payday is for Nov 2');
  expect(warning.textContent).toContain('You can still send it.');
  expect(mocks.checkHoursReport).toHaveBeenCalledWith('9', expect.any(File));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('No, nothing else changed')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
});

it('says nothing when the hours report matches or can’t be read', async () => {
  mocks.checkHoursReport.mockResolvedValue({ data: { start_date: '2026-11-02', end_date: '2026-11-15', matches: true } });
  render(<SubmissionForm period={{ ...period, start_date: '2026-11-02', end_date: '2026-11-15' } as PeriodDetail} onSent={vi.fn()} />);
  uploadPdf();
  await waitFor(() => expect(mocks.checkHoursReport).toHaveBeenCalledOnce());
  expect(screen.queryByText(/The hours report you chose/)).toBeNull();
});

it('Replace opens on that file and leaves the old one out', async () => {
  render(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'revel_payroll', documentId: 1, seq: 1 }} onSent={vi.fn()} />);
  expect(screen.getByRole('heading', { name: 'Replace revel.pdf' })).toBeTruthy();
  expect(screen.getByText('This replaces revel.pdf once you send it. Choose the new file.')).toBeTruthy();
  expect(document.activeElement).toBe(screen.getByLabelText('Revel hours report (PDF)'));
  expect(screen.queryByText(/Keeping revel.pdf/)).toBeNull();
  send2();
  expect(mocks.submit).not.toHaveBeenCalled();
  uploadPdf(); send2();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.getAll('keep_document_ids[]')).not.toContain('1');
  expect(form.get('revel_payroll')).toBeInstanceOf(File);
});
const send2 = () => fireEvent.click(screen.getByRole('button', { name: 'Send update' }));

it('a second Replace keeps the first: replace the hours report and the workbook, then send exactly those', async () => {
  const onSent = vi.fn();
  const { rerender } = render(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'revel_payroll', documentId: 1, seq: 1 }} onSent={onSent} />);
  fireEvent.change(screen.getByLabelText('Revel hours report (PDF)'), { target: { files: [new File(['%PDF'], 'revel-new.pdf', { type: 'application/pdf' })] } });
  rerender(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'changes_workbook', documentId: 2, seq: 2 }} onSent={onSent} />);
  expect(screen.getByRole('heading', { name: 'Replace files' })).toBeTruthy();
  expect(within(screen.getByRole('list', { name: 'Revel hours report (PDF): chosen file' })).getByText('revel-new.pdf')).toBeTruthy();
  expect(screen.getByLabelText('Attach the Excel file')).toHaveProperty('checked', true);
  expect(screen.getByText('This replaces old.xlsx once you send it. Choose the new file.')).toBeTruthy();
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Tips & loans Excel file')));
  fireEvent.change(screen.getByLabelText('Tips & loans Excel file'), { target: { files: [new File(['workbook'], 'tips-new.xlsx')] } });
  expect(screen.queryByText(/This replaces/)).toBeNull();
  send2();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect((form.get('revel_payroll') as File).name).toBe('revel-new.pdf');
  expect((form.get('changes_workbook') as File).name).toBe('tips-new.xlsx');
  expect(form.get('workbook_choice')).toBe('attach');
  expect(form.getAll('keep_document_ids[]')).toEqual([]);
});

it('while one file is replaced, the kept one shows its own name, not an empty file picker', () => {
  render(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'revel_payroll', documentId: 1, seq: 1 }} onSent={vi.fn()} />);
  expect(screen.getByText('Kept: old.xlsx')).toBeTruthy();
  expect(screen.getByLabelText('Tips & loans Excel file')).toBeTruthy();
});

it('keeps the same file picker when a kept file is swapped for a new one, with focus on the new file’s Remove', async () => {
  render(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'revel_payroll', documentId: 1, seq: 1 }} onSent={vi.fn()} />);
  const input = screen.getByLabelText('Tips & loans Excel file');
  input.focus();
  fireEvent.change(input, { target: { files: [new File(['workbook'], 'tips-new.xlsx')] } });
  expect(screen.queryByText('Kept: old.xlsx')).toBeNull();
  expect(screen.getByLabelText('Tips & loans Excel file')).toBe(input);
  await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Remove tips-new.xlsx' })));
});

it('Replace on the same file twice moves to it again', async () => {
  const { rerender } = render(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'revel_payroll', documentId: 1, seq: 1 }} onSent={vi.fn()} />);
  const input = screen.getByLabelText('Revel hours report (PDF)');
  await waitFor(() => expect(document.activeElement).toBe(input));
  screen.getByLabelText('No, nothing else changed').focus();
  rerender(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'revel_payroll', documentId: 1, seq: 2 }} onSent={vi.fn()} />);
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Revel hours report (PDF)')));
  expect(screen.getByRole('heading', { name: 'Replace revel.pdf' })).toBeTruthy();
});

it('Replace on the workbook keeps the hours report', async () => {
  render(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'changes_workbook', documentId: 2, seq: 1 }} onSent={vi.fn()} />);
  expect(screen.getByRole('heading', { name: 'Replace old.xlsx' })).toBeTruthy();
  expect(screen.getByText(/Keeping revel.pdf from what you sent/)).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Tips & loans Excel file'), { target: { files: [workbook()] } });
  send2();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.getAll('keep_document_ids[]')).toEqual(['1']);
  expect((form.get('changes_workbook') as File).name).toBe('tips.XLSX');
  expect(form.get('revel_payroll')).toBeNull();
  // Says what is true: the new files replace the old ones; staff still choose which to bring in.
  expect(await screen.findByText('Update sent to Tasa Bookkeeping. It replaces what you sent Nov 14, 10:00 AM Guam time.')).toBeTruthy();
  expect(screen.getByText('What you send now replaces what you sent Nov 14, 10:00 AM Guam time.')).toBeTruthy();
  // The old workbook won't go again, so the form names it instead of "sent again as they were".
  expect(screen.getByRole('list', { name: 'Sent files that won’t go again' }).textContent).toBe('old.xlsx won’t be sent again: the new file you chose replaces it.');
  expect(screen.queryByText(/sent again as they were/)).toBeNull();
  expect(document.body.textContent).not.toMatch(/will use/);
});

it('Replace on one other file keeps the rest', async () => {
  const current: SubmissionRevision = { ...keptRevision, documents: [
    ...keptRevision.documents,
    { role: 'attachment', file_size: 1, file_name: 'support.txt', document: { id: 3 } as ClientDocument },
    { role: 'attachment', file_size: 1, file_name: 'schedule.pdf', document: { id: 4 } as ClientDocument },
  ] };
  render(<SubmissionForm period={period} current={current} replace={{ role: 'attachment', documentId: 3, seq: 1 }} onSent={vi.fn()} />);
  expect(screen.getByRole('checkbox', { name: 'Keep support.txt' })).toHaveProperty('checked', false);
  expect(screen.getByRole('checkbox', { name: 'Keep schedule.pdf' })).toHaveProperty('checked', true);
  expect(screen.getByText('This replaces support.txt once you send it. Choose the new file.')).toBeTruthy();
  await userEvent.upload(screen.getByLabelText('Other files') as HTMLInputElement, new File(['notes'], 'support-new.txt', { type: 'text/plain' }));
  expect(screen.getByText('This replaces support.txt once you send it.')).toBeTruthy();
  send2();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.getAll('keep_document_ids[]')).toEqual(['1', '2', '4']);
  expect((form.getAll('attachments[]') as File[]).map(file => file.name)).toEqual(['support-new.txt']);
});

it('ticking Keep on a replaced file ends the replace, even if Keep is unticked again', () => {
  const current: SubmissionRevision = { ...keptRevision, documents: [
    ...keptRevision.documents,
    { role: 'attachment', file_size: 1, file_name: 'support.txt', document: { id: 3 } as ClientDocument },
  ] };
  render(<SubmissionForm period={period} current={current} replace={{ role: 'attachment', documentId: 3, seq: 1 }} onSent={vi.fn()} />);
  expect(screen.getByRole('heading', { name: 'Replace support.txt' })).toBeTruthy();
  const keep = screen.getByRole('checkbox', { name: 'Keep support.txt' });
  fireEvent.click(keep);
  fireEvent.click(keep);
  expect(keep).toHaveProperty('checked', false);
  expect(screen.queryByRole('heading', { name: 'Replace support.txt' })).toBeNull();
  expect(screen.getByRole('heading', { name: 'Send an update' })).toBeTruthy();
  expect(screen.queryByText(/This replaces support.txt/)).toBeNull();
});

it('says nothing when the dates check fails, and still sends', async () => {
  mocks.checkHoursReport.mockRejectedValue(new Error('Network down'));
  render(<SubmissionForm period={{ ...period, start_date: '2026-11-02', end_date: '2026-11-15' } as PeriodDetail} onSent={vi.fn()} />);
  uploadPdf();
  await waitFor(() => expect(mocks.checkHoursReport).toHaveBeenCalledOnce());
  expect(screen.queryByText(/The hours report you chose/)).toBeNull();
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('No, nothing else changed')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
});

it('ignores a dates answer for a file the client already swapped out', async () => {
  let answerOld: (value: unknown) => void = () => {};
  mocks.checkHoursReport
    .mockImplementationOnce(() => new Promise(resolve => { answerOld = resolve; }))
    .mockResolvedValueOnce({ data: { start_date: '2026-11-02', end_date: '2026-11-15', matches: true } });
  render(<SubmissionForm period={{ ...period, start_date: '2026-11-02', end_date: '2026-11-15' } as PeriodDetail} onSent={vi.fn()} />);
  const input = screen.getByLabelText('Revel hours report (PDF)');
  fireEvent.change(input, { target: { files: [new File(['%PDF'], 'last-period.pdf', { type: 'application/pdf' })] } });
  fireEvent.change(input, { target: { files: [new File(['%PDF'], 'this-period.pdf', { type: 'application/pdf' })] } });
  await waitFor(() => expect(mocks.checkHoursReport).toHaveBeenCalledTimes(2));
  answerOld({ data: { start_date: '2026-10-19', end_date: '2026-11-01', matches: false } });
  await new Promise(resolve => setTimeout(resolve, 0));
  expect(screen.queryByText(/The hours report you chose/)).toBeNull();
});

it('doesn’t check a file the form already refused', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Revel hours report (PDF)'), { target: { files: [new File(['hours'], 'hours.txt', { type: 'text/plain' })] } });
  expect(screen.getByRole('list', { name: 'Revel hours report (PDF): chosen file' })).toBeTruthy();
  await new Promise(resolve => setTimeout(resolve, 0));
  expect(mocks.checkHoursReport).not.toHaveBeenCalled();
});

it('starts with every-period rows, blank amounts and a last-period hint; sends a filled row and explicit skip', async () => {
  mocks.employees.mockResolvedValue([{ id: 122, name: 'Morgan Owner' }, { id: 135, name: 'Sloane Owner' }]);
  const defaults: PeriodDetail = { ...period, standing_changes: [
    { kind: 'owner_pay', standing_change_id: 1, employee_id: 122, employee_name: 'Morgan Owner', last_period_amount: '4500.00' },
    { kind: 'owner_pay', standing_change_id: 2, employee_id: 135, employee_name: 'Sloane Owner' },
  ] };
  render(<SubmissionForm period={defaults} onSent={vi.fn()} />);
  await screen.findByText('Morgan Owner (optional)');

  expect((screen.getByLabelText('Amount ($): Morgan Owner') as HTMLInputElement).value).toBe('');
  fireEvent.change(screen.getByLabelText('Amount ($): Morgan Owner'), { target: { value: '8000.12' } });
  fireEvent.click(screen.getByLabelText('None this period: Sloane Owner'));
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('No, nothing else changed')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const rows = JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string);
  expect(rows[0]).toMatchObject({ employee_id: 122, standing_change_id: 1, amount: '8000.12' });
  expect(rows[1]).toMatchObject({ employee_id: 135, standing_change_id: 2, skipped: true });
  expect(rows[0].last_period_amount).toBeUndefined();
});

describe('every extra-hours row goes with the rate the client saw', () => {
  const standing = { kind: 'extra_hours' as const, standing_change_id: 5, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', label: 'Jordan Worker · Cook', required: true };
  const carried = { kind: 'extra_hours' as const, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', wage_rate: '17.5', hours: '4', regular_hours: '4', overtime_hours: '0', hours_mode: 'split' as const };
  const lastSend = { ...keptRevision, no_changes: false, changes: [{ ...standing, wage_rate: '17.5', regular_hours: '3', overtime_hours: '0', hours: '3' }, carried] } as SubmissionRevision;

  it.each([
    ['still loading', () => mocks.employees.mockReturnValue(new Promise(() => {})), 'The pay rates are still loading. Wait a moment, then send'],
    ['failed', () => mocks.employees.mockRejectedValue(new Error('offline')), 'The employee list did not load, so the pay rates can’t be shown. Press Try again, then send'],
  ])('waits to send a standing and a carried row while the people list is %s, and says why', async (_state, setUp, message) => {
    setUp();
    render(<SubmissionForm period={{ ...period, standing_changes: [standing] }} current={lastSend} onSent={vi.fn()} />);
    if (_state === 'failed') await screen.findByText(/employee list did not load, so employees cannot be chosen/);
    fireEvent.change(screen.getByLabelText('Regular hours: Jordan Worker · Cook'), { target: { value: '5' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    expect(mocks.submit).not.toHaveBeenCalled();
    expect(await findFieldError()).toHaveProperty('textContent', message);
  });

  it('offers Try again beside an every-period row when the list failed and the client answered No, then sends', async () => {
    mocks.employees.mockRejectedValueOnce(new Error('offline')).mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 7, label: 'Cook', rate: '19.25' }] }]);
    render(<SubmissionForm period={{ ...period, standing_changes: [standing] }} current={{ ...lastSend, changes: [lastSend.changes[0]] } as SubmissionRevision} onSent={vi.fn()} />);
    expect(await screen.findByText('The employee list did not load, so this pay rate can’t be shown.')).toBeTruthy();
    fireEvent.change(screen.getByLabelText('Regular hours: Jordan Worker · Cook'), { target: { value: '5' } });
    fireEvent.click(screen.getByLabelText('No, nothing else changed'));
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    expect(await findFieldError()).toHaveProperty('textContent', 'The employee list did not load, so the pay rates can’t be shown. Press Try again, then send');
    // The Yes section, with its own Try again, is closed: the one beside the row is there.
    expect(screen.queryByText(/so employees cannot be chosen/)).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('Cook · $19.25/hr')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
    const sent = JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string);
    expect(sent).toEqual([expect.objectContaining({ standing_change_id: 5, regular_hours: '5', shown_rate: '19.25' })]);
  });

  it('shows the standing row’s rate now, says it moved since the last send, and sends the shown rate on every row', async () => {
    mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 7, label: 'Cook', rate: '19.25' }] }]);
    render(<SubmissionForm period={{ ...period, standing_changes: [standing] }} current={lastSend} onSent={vi.fn()} />);
    const moved = await screen.findByText(/changed since your last send \(was \$17\.50\/hr\)/);
    expect(moved.parentElement?.textContent).toBe('Cook · $19.25/hr · changed since your last send (was $17.50/hr)');
    fireEvent.change(screen.getByLabelText('Regular hours: Jordan Worker · Cook'), { target: { value: '5' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
    const sent = JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string);
    expect(sent.map((row: { standing_change_id?: number; shown_rate?: string }) => [row.standing_change_id ?? null, row.shown_rate])).toEqual([[5, '19.25'], [null, '19.25']]);
  });
});

it('requires configured answers even when nothing else changed', async () => {
  const defaults: PeriodDetail = { ...period, standing_changes: [{ kind: 'owner_pay', standing_change_id: 1, employee_id: 122, employee_name: 'Morgan Owner', required: true }] };
  render(<SubmissionForm period={defaults} onSent={vi.fn()} />);
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('No, nothing else changed')); send();
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(fieldError().textContent).toContain('Complete each required');
  fireEvent.click(screen.getByLabelText('None this period: Morgan Owner')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([expect.objectContaining({ standing_change_id: 1, skipped: true })]);
});

it('adds per-person owner pay and extra hours split on an explicitly selected saved job for source-reports companies', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', wage_rates: [{ id: 7, label: 'Maintenance', rate: '35.0' }] }]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '173' } });
  fireEvent.change(screen.getByLabelText('Which job (and pay rate)'), { target: { value: '7' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  fireEvent.change(screen.getByLabelText('Overtime hours'), { target: { value: '2.5' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([
    expect.objectContaining({ employee_id: 173, employee_wage_rate_id: 7, regular_hours: '4', overtime_hours: '2.5' }),
  ]);
});

it('says in words when a person has no saved job, and sends a saved job’s rate as shown', async () => {
  mocks.employees.mockResolvedValue([
    { id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] },
    { id: 181, name: 'Noa Nojob', hourly: true, wage_rates: [] },
  ]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  expect(screen.getByText(/Only people paid by the hour are listed/).textContent).toContain('remove this row and write what to pay in “Notes for Tasa Bookkeeping” below; if nothing else changed, answer No above.');
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '181' } });
  const job = screen.getByLabelText('Which job (and pay rate)') as HTMLSelectElement;
  expect(Array.from(job.options).map(option => option.text)).toEqual(['Choose a job']);
  const words = screen.getByText('Noa Nojob has no saved job to add hours to. Remove this row and write the hours in “Notes for Tasa Bookkeeping” below; if nothing else changed, answer No above.');
  expect(job.getAttribute('aria-describedby')).toBe(words.id);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } });
  expect(Array.from(job.options).map(option => option.text)).toEqual(['Choose a job', 'Prep · $18.00/hr']);
  fireEvent.change(job, { target: { value: '9' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const [sent] = JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string);
  expect(sent).toEqual({ kind: 'extra_hours', employee_id: 180, employee_wage_rate_id: 9, regular_hours: '4', overtime_hours: '0', shown_rate: '18.0' });
});

it('shows a rate saved with more than two places at its real precision, and whole cents as before', async () => {
  mocks.employees.mockResolvedValue([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '20.125' }, { id: 10, label: 'Line', rate: '18.0' }] }]);
  const standing = { kind: 'extra_hours' as const, standing_change_id: 5, employee_id: 180, employee_name: 'Ken Sample', employee_wage_rate_id: 9, wage_rate_label: 'Prep', label: 'Ken Sample · Prep', required: false };
  render(<SubmissionForm period={{ ...period, standing_changes: [standing] }} onSent={vi.fn()} />);
  expect(await screen.findByText('Prep · $20.125/hr')).toBeTruthy();
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } });
  const job = screen.getByLabelText('Which job (and pay rate)') as HTMLSelectElement;
  expect(Array.from(job.options).map(option => option.text)).toEqual(['Choose a job', 'Prep · $20.125/hr', 'Line · $18.00/hr']);
});

it('sends the regular rate choice and the rate shown for an hourly employee without a job', async () => {
  mocks.employees.mockResolvedValue([{ id: 181, name: 'Noa Sample', hourly: true, regular_extra_hours_rate: '20.13', wage_rates: [] }]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  await screen.findByRole('option', { name: 'Noa Sample' });
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '181' } });
  expect(screen.getByRole('option', { name: 'Regular pay rate · $20.13/hr' })).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Which job (and pay rate)'), { target: { value: 'regular' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([
    { kind: 'extra_hours', employee_id: 181, rate_source: 'regular', regular_hours: '4', overtime_hours: '0', shown_rate: '20.13' },
  ]);
});

it('says a saved job is no longer there and to choose a current one or use the notes, never to reload', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 8, label: 'Prep', rate: '18.0' }] }]);
  const carried = { kind: 'extra_hours' as const, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', wage_rate: '17.5', hours: '4', regular_hours: '4', overtime_hours: '0', hours_mode: 'split' as const };
  render(<SubmissionForm period={period} current={{ ...keptRevision, no_changes: false, changes: [carried] }} onSent={vi.fn()} />);
  const words = 'The Cook job is no longer one of Jordan Worker’s jobs. Choose one of their current jobs, or remove this row and write the hours in “Notes for Tasa Bookkeeping” below.';
  const said = await screen.findByText(words);
  const job = screen.getByLabelText('Which job (and pay rate)') as HTMLSelectElement;
  expect(job.value).toBe('');
  expect(job.getAttribute('aria-describedby')).toBe(said.id);
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  expect(await findFieldError()).toHaveProperty('textContent', words);
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(document.body.textContent).not.toMatch(/reload/i);
  fireEvent.change(job, { target: { value: '8' } });
  // The row's own words go once a current job is chosen.
  expect(document.getElementById(said.id)).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([expect.objectContaining({ employee_wage_rate_id: 8, shown_rate: '18.0' })]);
});

describe('an every-period entry that can’t be used now', () => {
  const hoursEntry = { kind: 'extra_hours' as const, standing_change_id: 5, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', label: 'Jordan Worker · Cook' };
  const payEntry = { kind: 'owner_pay' as const, standing_change_id: 1, employee_id: 122, employee_name: 'Morgan Owner', label: 'Morgan pay' };
  const noCook = [{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 8, label: 'Prep', rate: '18.0' }] }];
  const notes = (): string => (screen.getByLabelText('Notes for Tasa Bookkeeping (optional)') as HTMLTextAreaElement).value;
  const sentForm = (call = 0): FormData => mocks.submit.mock.calls[call][1] as FormData;

  it.each([
    ['required', { required: true, allow_none: false }],
    ['optional', { required: false, allow_none: true }],
  ])('stops Send, comes off in one press, and moves typed hours to the notes (%s)', async (_name, rules) => {
    mocks.employees.mockResolvedValue(noCook);
    const standing = { ...hoursEntry, ...rules };
    const before = { ...standing, hours: '6', regular_hours: '4', overtime_hours: '2', hours_mode: 'split' as const, wage_rate: '17.5' };
    render(<SubmissionForm period={{ ...period, standing_changes: [standing] }} current={{ ...keptRevision, no_changes: true, notes: 'Reed is on leave', changes: [before] }} onSent={vi.fn()} />);
    const words = 'The Cook job for Jordan Worker’s every-period hours can’t be used now. Take this entry off, and tell Tasa Bookkeeping about any hours in “Notes for Tasa Bookkeeping” below.';
    expect(await screen.findByText(words)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    expect(await findFieldError()).toHaveProperty('textContent', words);
    expect(mocks.submit).not.toHaveBeenCalled();
    // Send stops at the entry itself, on the way out of it.
    const off = screen.getByRole('button', { name: 'Take this entry off: Jordan Worker · Cook' });
    await waitFor(() => expect(document.activeElement).toBe(off));
    fireEvent.click(off);
    expect(screen.queryByText(words)).toBeNull();
    expect(notes()).toBe('Reed is on leave\nJordan Worker · Cook: 4 regular + 2 overtime hours');
    await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Notes for Tasa Bookkeeping (optional)')));
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
    expect(JSON.parse(sentForm().get('changes') as string)).toEqual([]);
    expect(sentForm().get('notes')).toContain('4 regular + 2 overtime hours');
  });

  it.each([
    ['boxes cleared', { regular_hours: '', overtime_hours: '' }, ''],
    ['no overtime', { regular_hours: '4', overtime_hours: '0' }, 'Jordan Worker · Cook: 4 regular hours'],
  ])('writes only what is on screen in the notes (%s)', async (_name, typed, expected) => {
    mocks.employees.mockResolvedValue(noCook);
    const standing = { ...hoursEntry, required: false };
    // The total from last time stays behind the two boxes.
    render(<SubmissionForm period={{ ...period, standing_changes: [standing] }} current={{ ...keptRevision, no_changes: true, changes: [{ ...standing, hours: '4', hours_mode: 'split', regular_hours: '4', overtime_hours: '0' }] }} onSent={vi.fn()} />);
    const off = await screen.findByRole('button', { name: /Take this entry off/ });
    fireEvent.change(screen.getByLabelText('Regular hours: Jordan Worker · Cook'), { target: { value: typed.regular_hours } });
    fireEvent.change(screen.getByLabelText('Overtime hours: Jordan Worker · Cook'), { target: { value: typed.overtime_hours } });
    fireEvent.click(off);
    expect(notes()).toBe(expected);
  });

  it('writes the hours box for someone now on straight time, not the split from last time', async () => {
    mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, contractor: true, wage_rates: [] }]);
    const standing = { ...hoursEntry, required: false };
    render(<SubmissionForm period={{ ...period, standing_changes: [standing] }} current={{ ...keptRevision, no_changes: true, changes: [{ ...standing, hours: '4', hours_mode: 'split', regular_hours: '4', overtime_hours: '0' }] }} onSent={vi.fn()} />);
    const off = await screen.findByRole('button', { name: /Take this entry off/ });
    fireEvent.change(screen.getByLabelText('Hours: Jordan Worker · Cook'), { target: { value: '9' } });
    fireEvent.click(off);
    expect(notes()).toBe('Jordan Worker · Cook: 9 hours');
  });

  it('a slow earlier people list never replaces a newer one', async () => {
    let early: (people: unknown[]) => void = () => undefined;
    mocks.employees.mockReturnValueOnce(new Promise(resolve => { early = resolve; })).mockResolvedValue([]);
    mocks.submit.mockRejectedValueOnce({ message: 'Check changes', data: { details: { 'changes.1': ['Morgan Owner is inactive.'] } } });
    render(<SubmissionForm period={{ ...period, standing_changes: [{ ...payEntry, required: true, allow_none: false }] }} current={{ ...keptRevision, no_changes: true }} onSent={vi.fn()} />);
    fireEvent.change(screen.getByLabelText('Amount ($): Morgan pay'), { target: { value: '1400' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    await screen.findByRole('button', { name: /Take this entry off/ });
    await act(async () => early([{ id: 122, name: 'Morgan Owner', variable_salary: true }]));
    expect(screen.getByRole('button', { name: /Take this entry off/ })).toBeTruthy();
  });

  it('says so, not "complete each required entry", when it was left blank or marked None', async () => {
    mocks.employees.mockResolvedValue(noCook);
    render(<SubmissionForm period={{ ...period, standing_changes: [{ ...hoursEntry, required: true, allow_none: true }] }} current={{ ...keptRevision, no_changes: true }} onSent={vi.fn()} />);
    await screen.findByRole('button', { name: /Take this entry off/ });
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    expect((await findFieldError()).textContent).toContain('Take this entry off');
    fireEvent.click(screen.getByLabelText('None this period: Jordan Worker · Cook'));
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    expect((await findFieldError()).textContent).toContain('Take this entry off');
    expect(mocks.submit).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: /Take this entry off/ }));
    expect(notes()).toBe('');
  });

  it.each([
    ['left', []],
    ['moved off a variable salary', [{ id: 122, name: 'Morgan Owner', variable_salary: false }]],
  ])('does the same for owner pay once the owner has %s', async (_why, people) => {
    mocks.employees.mockResolvedValue(people);
    render(<SubmissionForm period={{ ...period, standing_changes: [{ ...payEntry, required: true, allow_none: false }] }} current={{ ...keptRevision, no_changes: true }} onSent={vi.fn()} />);
    fireEvent.change(screen.getByLabelText('Amount ($): Morgan pay'), { target: { value: '1400' } });
    expect(await screen.findByText('Morgan Owner’s every-period pay can’t be used now. Take this entry off, and tell Tasa Bookkeeping about the pay in “Notes for Tasa Bookkeeping” below.')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    expect((await findFieldError()).textContent).toContain('Take this entry off');
    expect(mocks.submit).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: 'Take this entry off: Morgan pay' }));
    expect(notes()).toBe('Morgan pay: $1400');
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
    expect(JSON.parse(sentForm().get('changes') as string)).toEqual([]);
  });

  it('offers Try again beside owner pay when the server refused it and the list then failed to load', async () => {
    mocks.employees.mockResolvedValueOnce([{ id: 122, name: 'Morgan Owner', variable_salary: true }]).mockRejectedValueOnce(new Error('offline')).mockResolvedValue([]);
    mocks.submit.mockRejectedValueOnce({ message: 'Check changes', data: { details: { 'changes.1': ['Morgan Owner is inactive.'] } } });
    render(<SubmissionForm period={{ ...period, standing_changes: [{ ...payEntry, required: true, allow_none: false }] }} current={{ ...keptRevision, no_changes: true }} onSent={vi.fn()} />);
    await waitFor(() => expect(mocks.employees).toHaveBeenCalledOnce());
    fireEvent.change(screen.getByLabelText('Amount ($): Morgan pay'), { target: { value: '1400' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('button', { name: 'Take this entry off: Morgan pay' })).toBeTruthy();
  });

  it('keeps an entry that can be used on the form', async () => {
    mocks.employees.mockResolvedValue([{ id: 122, name: 'Morgan Owner', variable_salary: true }, { id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }, { id: 174, name: 'Casey Contractor', hourly: true, contractor: true, wage_rates: [{ id: 9, label: 'Cleaning', rate: '20.0' }] }]);
    const contractor = { ...hoursEntry, standing_change_id: 6, employee_id: 174, employee_name: 'Casey Contractor', employee_wage_rate_id: 9, wage_rate_label: 'Cleaning', label: 'Casey · Cleaning', required: false };
    render(<SubmissionForm period={{ ...period, standing_changes: [{ ...payEntry, required: true }, { ...hoursEntry, required: true }, contractor] }} onSent={vi.fn()} />);
    expect(await screen.findByText('Cook · $17.50/hr')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Take this entry off/ })).toBeNull();
  });
});

it('keeps None this period off a required every-period row whose job is there', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }]);
  const standing = { kind: 'extra_hours' as const, standing_change_id: 5, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', label: 'Jordan Worker · Cook', required: true, allow_none: false };
  render(<SubmissionForm period={{ ...period, standing_changes: [standing] }} onSent={vi.fn()} />);
  expect(await screen.findByText('Cook · $17.50/hr')).toBeTruthy();
  expect(screen.queryByLabelText('None this period: Jordan Worker · Cook')).toBeNull();
});

it('says a job has no pay rate, or a person left the list or went on a salary, beside the row, and never sends it', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 8, label: 'Prep', rate: null }] }, { id: 174, name: 'Sam Salary', hourly: false, wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }]);
  const carried = { kind: 'extra_hours' as const, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', wage_rate: '17.5', hours: '4', regular_hours: '4', overtime_hours: '0', hours_mode: 'split' as const };
  const left = { ...carried, employee_id: 999, employee_name: 'Casey Gone' };
  const salaried = { ...carried, employee_id: 174, employee_name: 'Sam Salary' };
  render(<SubmissionForm period={period} current={{ ...keptRevision, no_changes: false, changes: [carried, left, salaried] }} onSent={vi.fn()} />);
  expect(await screen.findByText('Casey Gone isn’t on the employee list now. Remove this row and write the hours in “Notes for Tasa Bookkeeping” below.')).toBeTruthy();
  fireEvent.change(screen.getAllByLabelText('Which job (and pay rate)')[0], { target: { value: '8' } });
  expect(screen.getByText('The Prep job has no pay rate saved for Jordan Worker. Remove this row and write the hours in “Notes for Tasa Bookkeeping” below.')).toBeTruthy();
  expect(screen.getByText('Sam Salary isn’t paid by the hour now. Remove this row and write the hours in “Notes for Tasa Bookkeeping” below.')).toBeTruthy();
  for (let left = 3; left > 0; left -= 1) {
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    expect(await findFieldError()).toBeTruthy();
    expect(mocks.submit).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: 'Remove change 1, Hours not in your files' }));
  }
});

it('says nothing about a job being gone from a list that failed to load again', async () => {
  mocks.employees.mockResolvedValueOnce([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 8, label: 'Prep', rate: '18.0' }] }]).mockRejectedValue(new Error('offline'));
  mocks.submit.mockRejectedValueOnce(Object.assign(new Error('Your files were not sent.'), { data: { details: { changes: ['Something else is wrong.'] } } }));
  const carried = { kind: 'extra_hours' as const, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', wage_rate: '17.5', hours: '4', regular_hours: '4', overtime_hours: '0', hours_mode: 'split' as const };
  render(<SubmissionForm period={period} current={{ ...keptRevision, no_changes: false, changes: [carried] }} onSent={vi.fn()} />);
  expect(await screen.findByText(/The Cook job is no longer one of/)).toBeTruthy();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  expect(screen.getByRole('list', { name: 'Changes taken back' }).textContent).toContain('4 regular hours · Cook');
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.employees).toHaveBeenCalledTimes(2));
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  await waitFor(() => expect(screen.getByText('The employee list did not load, so employees cannot be chosen yet.')).toBeTruthy());
  expect(screen.queryByText(/The Cook job is no longer one of/)).toBeNull();
});

it('when a pay rate moved before Send, loads the people again and keeps every row, note and file', async () => {
  mocks.employees
    .mockResolvedValueOnce([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] }, { id: 173, name: 'Jordan Worker', wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }])
    .mockResolvedValue([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '20.0' }] }, { id: 173, name: 'Jordan Worker', wage_rates: [{ id: 7, label: 'Cook', rate: '19.25' }] }]);
  const moved = 'Ken Sample’s Prep rate is now $20.00, not $18.00. Check it and send again.';
  mocks.submit.mockRejectedValueOnce(Object.assign(new Error('Your files were not sent.'), { data: { details: { 'changes.1': [moved] } } }));
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalledTimes(1));
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } });
  fireEvent.change(screen.getByLabelText('Which job (and pay rate)'), { target: { value: '9' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '6.5' } });
  fireEvent.change(screen.getByLabelText('Note (optional)'), { target: { value: 'Covered Saturday' } });
  add(/^Hours not in/);
  fireEvent.change(screen.getAllByLabelText('Employee')[1], { target: { value: '173' } });
  fireEvent.change(screen.getAllByLabelText('Which job (and pay rate)')[1], { target: { value: '7' } });
  fireEvent.change(screen.getAllByLabelText('Regular hours')[1], { target: { value: '2' } });
  fireEvent.change(screen.getByLabelText('Notes for Tasa Bookkeeping (optional)'), { target: { value: 'Thanks' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledTimes(1));
  const first = JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string);
  expect(first.map((row: { shown_rate?: string }) => row.shown_rate)).toEqual(['18.0', '17.5']);
  expect(await screen.findByText(moved)).toBeTruthy();
  await waitFor(() => expect(mocks.employees).toHaveBeenCalledTimes(2));
  await waitFor(() => expect(Array.from((screen.getAllByLabelText('Which job (and pay rate)')[0] as HTMLSelectElement).options).map(option => option.text)).toContain('Prep · $20.00/hr'));
  expect((screen.getAllByLabelText('Regular hours')[0] as HTMLInputElement).value).toBe('6.5');
  expect((screen.getAllByLabelText('Regular hours')[1] as HTMLInputElement).value).toBe('2');
  expect((screen.getAllByLabelText('Which job (and pay rate)')[1] as HTMLSelectElement).value).toBe('7');
  expect((screen.getAllByLabelText('Note (optional)')[0] as HTMLInputElement).value).toBe('Covered Saturday');
  expect((screen.getByLabelText('Notes for Tasa Bookkeeping (optional)') as HTMLTextAreaElement).value).toBe('Thanks');
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledTimes(2));
  const again = mocks.submit.mock.calls[1][1] as FormData;
  expect(JSON.parse(again.get('changes') as string).map((row: { shown_rate?: string }) => row.shown_rate)).toEqual(['20.0', '19.25']);
  expect((again.get('revel_payroll') as File).name).toBe('revel.pdf');
});

it('sends a new hire’s hours on the New hire row and tells the client where hours for them go', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  expect(screen.getByText(/waiting for Tasa Bookkeeping’s approval isn’t listed yet: put their hours on a New hire row/)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Remove change 1, Hours not in your files' }));
  add('New hire');
  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'Paul Sample' } });
  fireEvent.change(screen.getByLabelText('Starting wage ($)'), { target: { value: '15' } });
  fireEvent.change(screen.getByLabelText('Hours worked this payday (optional)'), { target: { value: '14' } });
  expect(screen.getByText('Tasa Bookkeeping adds these to payroll once they approve the new hire.')).toBeTruthy();
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([
    { kind: 'new_hire', name: 'Paul Sample', starting_wage: '15', wage_unit: 'hourly', hours: '14' },
  ]);
  expect(changeSummary({ kind: 'new_hire', name: 'Paul Sample', starting_wage: '15.00', wage_unit: 'hourly', hours: '14' })).toBe('Paul Sample, starting at $15.00 per hour · 14 hours worked this payday');
});

it('says when Stop takes effect on a deduction, and how to ask for one last payment', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add('Deduction or insurance');
  expect(screen.queryByText(/^Stop asks /)).toBeNull();
  fireEvent.change(screen.getByLabelText('Start, keep going or stop?'), { target: { value: 'stop' } });
  const note = screen.getByText(/^Stop asks .+ to take nothing out this payday or after\. If it should come out one last time this payday, write/);
  expect(screen.getByLabelText('Start, keep going or stop?').getAttribute('aria-describedby')).toBe(note.id);
});

it('never drops a change typed now when the client answers No, and keeps every word', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  fireEvent.change(screen.getByLabelText('Note (optional)'), { target: { value: 'Ken worked 4 hours on Saturday' } });
  fireEvent.change(screen.getByLabelText('Notes for Tasa Bookkeeping (optional)'), { target: { value: 'Call me about Ken' } });
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(fieldError().textContent).toBe('You answered No to “Anything else changed?”, but change 1 is filled in. Answer Yes to send it, or remove it');
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect((screen.getByLabelText('Note (optional)') as HTMLInputElement).value).toBe('Ken worked 4 hours on Saturday');
  expect((screen.getByLabelText('Notes for Tasa Bookkeeping (optional)') as HTMLTextAreaElement).value).toBe('Call me about Ken');
});

it.each([
  ['the workweek', () => fireEvent.click(screen.getByRole('button', { name: 'Week 2 (Jun 21–27)' }))],
  ['the job', () => fireEvent.change(screen.getByLabelText('Which job (and pay rate)'), { target: { value: '8' } })],
  ['the person', () => fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } })],
])('never drops a carried change when only %s was edited and the client answers No', async (_what, edit) => {
  mocks.employees.mockResolvedValue([
    { id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }, { id: 8, label: 'Bar', rate: '16.0' }] },
    { id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] },
  ]);
  const biweekly: PeriodDetail = { ...period, start_date: '2026-06-14', end_date: '2026-06-27', extra_hours_config: { mode: 'workweek', overtime_mode: 'weekly_split', workweeks: [
    { index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' },
    { index: 2, start_date: '2026-06-21', end_date: '2026-06-27', label: 'Jun 21–27' },
  ] } };
  const carried = { kind: 'extra_hours' as const, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', wage_rate: '17.5', hours: '4', workweek: 1, hours_mode: 'workweek' as const };
  const onSent = vi.fn();
  render(<SubmissionForm period={biweekly} current={{ ...keptRevision, no_changes: false, changes: [carried] }} onSent={onSent} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  edit();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(fieldError().textContent).toBe('You answered No to “Anything else changed?”, but change 1 is filled in. Answer Yes to send it, or remove it');
});

it('still lets No take back a carried change left as it was', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }]);
  const carried = { kind: 'extra_hours' as const, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, wage_rate_label: 'Cook', wage_rate: '17.5', hours: '4', regular_hours: '4', overtime_hours: '0', hours_mode: 'split' as const };
  const onSent = vi.fn();
  render(<SubmissionForm period={period} current={{ ...keptRevision, no_changes: false, changes: [carried] }} onSent={onSent} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  // Typing a value and putting it back leaves the change as it was.
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '5' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  // About files only: changes have their own line when No takes them back.
  expect(screen.getByText(/Files you don’t change are sent again as they were\./)).toBeTruthy();
  expect(screen.queryByText(/Anything you don’t change/)).toBeNull();
  expect(screen.queryByRole('list', { name: 'Changes taken back' })).toBeNull();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  // Before Send, the form says plainly which changes No takes back.
  expect(screen.getByText('You answered No, so this change you sent last time is taken back:')).toBeTruthy();
  expect(within(screen.getByRole('list', { name: 'Changes taken back' })).getAllByRole('listitem').map(item => item.textContent))
    .toEqual([`Hours not in your files: ${changeSummary(carried)} · ${carried.wage_rate_label}`]);
  expect(screen.getByText(/Files you don’t change are sent again as they were\./)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(onSent).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([]);
});

it('keeps the typed notes after a refused send and a refused file', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }]);
  mocks.submit.mockRejectedValueOnce(Object.assign(new Error('Your files were not sent.'), { data: { details: { 'changes.1': ['Hours not in your files: enter hours greater than zero'] } } }))
    .mockRejectedValueOnce(Object.assign(new Error('Your files were not sent.'), { data: { details: { attachment: ['notes.txt: must be one of: pdf'] } } }));
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '173' } });
  fireEvent.change(screen.getByLabelText('Which job (and pay rate)'), { target: { value: '7' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  fireEvent.change(screen.getByLabelText('Note (optional)'), { target: { value: 'Saturday cover' } });
  fireEvent.change(screen.getByLabelText('Notes for Tasa Bookkeeping (optional)'), { target: { value: 'Thanks' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledTimes(1));
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledTimes(2));
  expect((screen.getByLabelText('Note (optional)') as HTMLInputElement).value).toBe('Saturday cover');
  expect((screen.getByLabelText('Notes for Tasa Bookkeeping (optional)') as HTMLTextAreaElement).value).toBe('Thanks');
});

it('asks which workweek for biweekly computed-overtime periods and auto-selects for weekly single-workweek periods', async () => {
  mocks.employees.mockResolvedValue([
    { id: 173, name: 'Jordan Worker', wage_rates: [{ id: 7, label: 'Primary', rate: '20.0' }] },
    { id: 174, name: 'Casey Contractor', contractor: true, wage_rates: [{ id: 8, label: 'Contract', rate: '20.0' }] },
  ]);
  const biweeklyPeriod: PeriodDetail = {
    ...period,
    start_date: '2026-06-14',
    end_date: '2026-06-27',
    extra_hours_config: {
      mode: 'workweek',
      overtime_mode: 'weekly_split',
      workweeks: [
        { index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' },
        { index: 2, start_date: '2026-06-21', end_date: '2026-06-27', label: 'Jun 21–27' },
      ],
    },
  };
  render(<SubmissionForm period={biweeklyPeriod} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalledWith('2026-06-27'));
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '173' } });
  fireEvent.change(screen.getByLabelText('Which job (and pay rate)'), { target: { value: '7' } });
  fireEvent.change(screen.getByLabelText('Hours'), { target: { value: '6.5' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  send();
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(fieldError().textContent).toMatch(/Choose an employee, a pay rate and a workweek/);

  fireEvent.click(screen.getByRole('button', { name: 'Week 2 (Jun 21–27)' }));
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([
    expect.objectContaining({ employee_id: 173, employee_wage_rate_id: 7, hours: '6.5', workweek: 2 }),
  ]);

  cleanup();
  vi.clearAllMocks();
  mocks.employees.mockResolvedValue([
    { id: 173, name: 'Jordan Worker', wage_rates: [{ id: 7, label: 'Primary', rate: '20.0' }] },
    { id: 174, name: 'Casey Contractor', contractor: true, wage_rates: [{ id: 8, label: 'Contract', rate: '20.0' }] },
  ]);
  mocks.submit.mockResolvedValue({ data: period, outcome: 'created' });
  const weeklyPeriod: PeriodDetail = {
    ...period,
    extra_hours_config: {
      mode: 'workweek',
      overtime_mode: 'weekly_split',
      workweeks: [{ index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' }],
    },
  };
  render(<SubmissionForm period={weeklyPeriod} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '173' } });
  fireEvent.change(screen.getByLabelText('Which job (and pay rate)'), { target: { value: '7' } });
  fireEvent.change(screen.getByLabelText('Hours'), { target: { value: '5' } });
  expect(screen.queryByRole('button', { name: /Week 1/ })).toBeNull();
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([
    expect.objectContaining({ employee_id: 173, employee_wage_rate_id: 7, hours: '5', workweek: 1 }),
  ]);
});

it('keeps 1099 contractor extra hours straight time without workweek or OT split fields', async () => {
  mocks.employees.mockResolvedValue([
    { id: 174, name: 'Casey Contractor', contractor: true, wage_rates: [{ id: 8, label: 'Contract', rate: '20.0' }] },
  ]);
  const biweeklyPeriod: PeriodDetail = {
    ...period,
    start_date: '2026-06-14',
    end_date: '2026-06-27',
    extra_hours_config: {
      mode: 'workweek',
      overtime_mode: 'weekly_split',
      workweeks: [
        { index: 1, start_date: '2026-06-14', end_date: '2026-06-20', label: 'Jun 14–20' },
        { index: 2, start_date: '2026-06-21', end_date: '2026-06-27', label: 'Jun 21–27' },
      ],
    },
  };
  render(<SubmissionForm period={biweeklyPeriod} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalledWith('2026-06-27'));
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '174' } });
  fireEvent.change(screen.getByLabelText('Which job (and pay rate)'), { target: { value: '8' } });
  expect(screen.queryByRole('button', { name: /Week 1/ })).toBeNull();
  expect(screen.getByText(/1099 contractor · straight time only/)).toBeTruthy();
  fireEvent.change(screen.getByLabelText('Hours'), { target: { value: '6.5' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const rows = JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string);
  expect(rows[0]).toMatchObject({ employee_id: 174, employee_wage_rate_id: 8, hours: '6.5' });
  expect(rows[0].workweek).toBeUndefined();
});

it('hides unavailable fields from the client', () => {
  render(<SubmissionForm period={{ ...period, standing_changes: [{ kind: 'extra_hours', standing_change_id: 1, employee_id: 173, employee_name: 'Jordan Worker', availability_error: 'Saved job and rate are missing or inactive.' }] }} onSent={vi.fn()} />);
  expect(screen.queryByText(/Jordan Worker/)).toBeNull();
  expect(screen.queryByLabelText('Which job (and pay rate)')).toBeNull();
});


it('drops an answered configured field omitted from the client list and sends the update', async () => {
  const onSent = vi.fn();
  const current = { ...keptRevision, changes: [
    { kind: 'owner_pay', employee_id: 122, standing_change_id: 9, label: 'Hidden owner pay', amount: '5000' },
    { kind: 'owner_pay', employee_id: 135, standing_change_id: 8, skipped: true },
  ] } as SubmissionRevision;
  render(<SubmissionForm period={{ ...period, standing_changes: [] }} current={current} onSent={onSent} />);
  expect(screen.queryByText('Hidden owner pay')).toBeNull();
  expect(screen.queryByLabelText('Amount ($)')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(onSent).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([]);
});

it('shows configured help without employee pickers and respects allow_none', async () => {
  mocks.employees.mockResolvedValue([{ id: 122, name: 'Morgan Owner', variable_salary: true }]);
  render(<SubmissionForm period={{ ...period, standing_changes: [{ kind: 'owner_pay', standing_change_id: 1, employee_id: 122, label: 'Period owner pay', help_text: 'Pay for these dates only', required: true, allow_none: false }] }} onSent={vi.fn()} />);
  expect(screen.getByText('Pay for these dates only')).toBeTruthy();
  expect(screen.queryByLabelText('Employee')).toBeNull();
  expect(screen.queryByLabelText(/None this period/)).toBeNull();
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.change(screen.getByLabelText('Amount ($): Period owner pay'), { target: { value: '1400' } }); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([expect.objectContaining({standing_change_id: 1, employee_id: 122, amount: '1400'})]);
});

it('reopens a carried none when the field now requires a value', async () => {
  mocks.employees.mockResolvedValue([{ id: 122, name: 'Mo Owner', variable_salary: true }]);
  const field = { kind: 'owner_pay' as const, employee_id: 122, standing_change_id: 1, label: 'Mo pay', required: true, allow_none: false };
  render(<SubmissionForm period={{ ...period, standing_changes: [field] }} current={{ ...keptRevision, changes: [{ ...field, skipped: true }] }} onSent={vi.fn()} />);
  const input = screen.getByLabelText('Amount ($): Mo pay');
  expect(input).toHaveProperty('disabled', false);
  expect(input.getAttribute('aria-required')).toBe('true');
  expect(screen.queryByLabelText(/None this period/)).toBeNull();
  fireEvent.change(input, { target: { value: '1200' } });
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)[0]).not.toHaveProperty('skipped');
});

it('shows indexed server change errors only in the summary after rows are filtered', async () => {
  mocks.submit.mockRejectedValueOnce({ message: 'Check changes', data: { details: { 'changes.1': ['Server first row error'] } } });
  const fields: PeriodDetail = { ...period, standing_changes: [{ kind: 'owner_pay', standing_change_id: 1, employee_id: 122, label: 'Mo pay', required: true }] };
  render(<SubmissionForm period={fields} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.change(screen.getByLabelText('Amount ($): Mo pay'), { target: { value: '100' } });
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add('Deduction or insurance');
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(screen.getAllByText('Server first row error')).toHaveLength(1);
  expect(screen.getByText('Server first row error').closest('li')).toBeNull();
});

it('renders upload slots, labels, accept filters, and required checks from a custom intake descriptor', async () => {
  const customPeriod: PeriodDetail = {
    ...period,
    intake_descriptor: {
      // Not the Cornerstone hours workbook, which the portal takes only as this period's Excel template.
      key: 'custom_workbook',
      label: 'Cornerstone workbook',
      source_label: 'Cornerstone universal workbook',
      parser_version: 'cornerstone_workbook:v1',
      extraction: 'deterministic',
      accepts_pasted_text: false,
      tracks_reviewed_hours: true,
      employee_match: 'employee_id',
      idempotency: 'files_and_workweek',
      reports_overtime: true,
      tips_default: 'paid_in_check',
      overtime_mode: 'source_reports',
      workweek_alignment: 'aligned',
      required_sources: ['universal_workbook'],
      files: [
        {
          role: 'universal_workbook',
          label: 'Cornerstone workbook',
          hint: 'Upload the completed Excel or CSV payroll workbook.',
          accept: ['.xlsx', '.csv'],
          content_type: null,
          max: 1,
          required: true,
          required_by_default: true,
          waivable: null,
          portal_role: 'payroll_workbook',
          portal_label: 'Payroll hours & changes workbook',
          portal_hint: 'Upload the completed Excel or CSV payroll workbook.',
          supports_link: false,
          template_formats: ['xlsx', 'csv'],
          provides: ['regular_hours', 'overtime_hours', 'reported_tips'],
        },
      ],
      portal: { submittable: true, role_map: { payroll_workbook: 'universal_workbook' } },
    },
  };

  const createObjectURL = vi.fn(() => 'blob:mock-url');
  const revokeObjectURL = vi.fn();
  vi.stubGlobal('URL', { ...URL, createObjectURL, revokeObjectURL });

  render(<SubmissionForm period={customPeriod} onSent={vi.fn()} />);
  expect(screen.queryByLabelText('Revel hours report (PDF)')).toBeNull();
  expect(screen.queryByLabelText('Attach the Excel file')).toBeNull();
  const input = screen.getByLabelText('Payroll hours & changes workbook') as HTMLInputElement;
  expect(input.accept).toBe('.xlsx,.csv');

  fireEvent.click(screen.getByRole('button', { name: /^Download a blank payroll hours & changes workbook \(\.xlsx\)/ }));
  await waitFor(() => expect(mocks.downloadTemplate).toHaveBeenCalledWith('9', 'xlsx'));
  // Both buttons stay disabled until the first download finishes; a click before then does nothing.
  const csvButton = screen.getByRole('button', { name: /^Download a blank payroll hours & changes workbook \(CSV\)/ });
  await waitFor(() => expect(csvButton).toHaveProperty('disabled', false));
  fireEvent.click(csvButton);
  await waitFor(() => expect(mocks.downloadTemplate).toHaveBeenCalledWith('9', 'csv'));

  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  send();
  expect(await findFieldError()).toHaveProperty('textContent', 'Attach the Payroll hours & changes workbook');
  expect(mocks.submit).not.toHaveBeenCalled();

  const file = new File(['employee_id,hours\n1,80\n'], 'payroll.csv', { type: 'text/csv' });
  fireEvent.change(input, { target: { files: [file] } });
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect((form.get('payroll_workbook') as File).name).toBe('payroll.csv');
  expect(form.get('workbook_choice')).toBeNull();
});

it('keeps the Revel PDF labeled and enforced as required even when required_sources marks it false (M3)', async () => {
  const relaxedPeriod: PeriodDetail = {
    ...period,
    intake_descriptor: {
      key: 'mosa_revel',
      label: 'Revel hours + Cornerstone workbook',
      source_label: 'Revel Payroll + Cornerstone Workbook',
      extraction: 'deterministic',
      accepts_pasted_text: false,
      tracks_reviewed_hours: true,
      employee_match: 'name_fuzzy',
      reports_overtime: true,
      tips_default: 'paid_in_check',
      overtime_mode: 'source_reports',
      workweek_alignment: 'warn_if_offset',
      required_sources: [],
      files: [
        {
          role: 'revel_hours',
          label: 'Revel hours PDF',
          hint: 'Hours worked, including overtime, from Revel.',
          accept: ['.pdf'],
          content_type: 'application/pdf',
          max: 1,
          required: false,
          required_by_default: true,
          waivable: null,
          portal_role: 'revel_payroll',
          portal_label: 'Revel hours report (PDF)',
          portal_hint: 'Hours worked, including overtime, from Revel.',
          supports_link: false,
          provides: ['regular_hours', 'overtime_hours'],
        },
      ],
      portal: { submittable: true, role_map: { revel_payroll: 'revel_hours' } },
    },
  };

  render(<SubmissionForm period={relaxedPeriod} onSent={vi.fn()} />);
  expect(screen.getByText('(required)')).toBeTruthy();
  expect(screen.queryByText('(optional)')).toBeNull();

  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  send();
  expect(await findFieldError()).toHaveProperty('textContent', 'Attach the Revel payroll PDF');
  expect(mocks.submit).not.toHaveBeenCalled();
});

it('formats extra-hours rates with two decimals, uses intake-driven hints, and hides the above-entries note when no standing entries exist', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }]);
  const workbookPeriod: PeriodDetail = {
    ...period,
    intake_descriptor: {
      key: 'cornerstone_workbook',
      label: 'Cornerstone workbook',
      source_label: 'Cornerstone universal workbook',
      extraction: 'deterministic',
      accepts_pasted_text: false,
      tracks_reviewed_hours: false,
      employee_match: 'employee_id',
      reports_overtime: false,
      tips_default: 'paid_in_check',
      overtime_mode: 'weekly_split',
      workweek_alignment: 'aligned',
      required_sources: ['cornerstone_workbook'],
      files: [{
        role: 'cornerstone_workbook',
        label: 'Cornerstone workbook',
        hint: 'Upload workbook.',
        accept: ['.xlsx', '.csv'],
        content_type: null,
        max: 1,
        required: true,
        required_by_default: true,
        waivable: null,
        portal_role: 'payroll_workbook',
        portal_label: 'Hours workbook (Excel)',
        portal_hint: 'Upload workbook.',
        supports_link: false,
        provides: ['regular_hours'],
      }],
      portal: { submittable: true, role_map: { payroll_workbook: 'cornerstone_workbook' } },
    },
  };

  render(<SubmissionForm period={workbookPeriod} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  expect(screen.queryByText('This choice does not change your payroll entries above.')).toBeNull();

  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  expect(screen.getByText('1. Hours not in your files')).toBeTruthy();
  expect(screen.queryByText(/Revel/)).toBeNull();
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '173' } });
  expect(screen.getByRole('option', { name: 'Cook · $17.50/hr' })).toBeTruthy();
});

it('names hours and vacation plainly, and says who handles time off for people not paid by the hour', async () => {
  mocks.employees.mockResolvedValue([
    { id: 173, name: 'Jordan Worker', hourly: true, contractor: false, wage_rates: [] }, { id: 174, name: 'Sam Salary', hourly: false, contractor: false, wage_rates: [] },
    { id: 175, name: 'Casey Contract', hourly: true, contractor: true, wage_rates: [] },
  ]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  expect(screen.getByText('Only what isn’t in your files: a raise, time off, a new hire, a deduction.')).toBeTruthy();
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(within(screen.getByRole('group', { name: 'Add something else' })).getAllByRole('button').map(button => button.textContent))
    .toEqual(['Vacation or time off', 'Hours not in your files', 'New hire', 'Deduction or insurance', 'Switch to direct deposit', 'Owner pay']);
  add('Vacation or time off');
  expect(screen.getByText('1. Vacation or time off')).toBeTruthy();
  expect(screen.getByText('Hours to pay for time off')).toBeTruthy();
  const choose = (id: string) => fireEvent.change(screen.getByLabelText('Employee'), { target: { value: id } });
  choose('173');
  expect(screen.queryByText(/will handle this one/)).toBeNull();
  choose('174');
  expect(screen.getByText('Sam Salary is on a salary, so these hours don’t add pay to their check. You can still send them: Tasa Bookkeeping will handle this one.')).toBeTruthy();
  choose('175');
  expect(screen.getByText(/^Casey Contract is a 1099 contractor, so these hours don’t add pay/)).toBeTruthy();
});

it('uses neutral payroll-files wording when intake_descriptor is missing and keeps Revel wording for mosa_revel', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(screen.getByText(/^Only what isn’t in your files:/)).toBeTruthy();
  add(/^Hours not in/);
  expect(screen.getByText('1. Hours not in your files')).toBeTruthy();
  expect(screen.queryByText(/Revel report/)).toBeNull();

  cleanup();
  const revelPeriod: PeriodDetail = {
    ...period,
    intake_descriptor: {
      key: 'mosa_revel',
      label: 'Revel hours + Cornerstone workbook',
      source_label: 'Revel Payroll + Cornerstone Workbook',
      extraction: 'deterministic',
      accepts_pasted_text: false,
      tracks_reviewed_hours: true,
      employee_match: 'name_fuzzy',
      reports_overtime: true,
      tips_default: 'paid_in_check',
      overtime_mode: 'source_reports',
      workweek_alignment: 'warn_if_offset',
      required_sources: ['revel_hours'],
      files: [{
        role: 'revel_hours',
        label: 'Revel hours PDF',
        hint: 'Hours worked, including overtime, from Revel.',
        accept: ['.pdf'],
        content_type: 'application/pdf',
        max: 1,
        required: true,
        required_by_default: true,
        waivable: null,
        portal_role: 'revel_payroll',
        portal_label: 'Revel hours report (PDF)',
        portal_hint: 'Hours worked, including overtime, from Revel.',
        supports_link: false,
        provides: ['regular_hours', 'overtime_hours'],
      }],
      portal: { submittable: true, role_map: { revel_payroll: 'revel_hours' } },
    },
  };
  render(<SubmissionForm period={revelPeriod} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(screen.getByText(/^Only what isn’t in the Revel report:/)).toBeTruthy();
  add(/^Hours not in/);
  expect(screen.getByText('1. Hours not in the Revel report')).toBeTruthy();
});

it('removes a chosen file and clears its problems without a page refresh', async () => {
  mocks.submit.mockRejectedValueOnce({ message: 'Revel hours report (PDF): revel.pdf: must be a PDF', data: { details: { revel_payroll: ['revel.pdf: must be a PDF'] } } });
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  send();
  expect(await screen.findByText('revel.pdf: must be a PDF')).toBeTruthy();
  // One summary toast; the file's own problem shows once, under the file.
  expect(screen.getAllByText('revel.pdf: must be a PDF')).toHaveLength(1);
  expect(screen.getByText('Your files were not sent. Fix the items marked in the form, then send again.')).toBeTruthy();

  fireEvent.click(screen.getByRole('button', { name: 'Remove revel.pdf' }));
  expect(screen.queryByText('revel.pdf: must be a PDF')).toBeNull();
  expect(screen.queryByRole('button', { name: 'Remove revel.pdf' })).toBeNull();
  expect((screen.getByLabelText('Revel hours report (PDF)') as HTMLInputElement).value).toBe('');
  uploadPdf();
  expect(screen.getByRole('button', { name: 'Remove revel.pdf' })).toBeTruthy();
});

it('says plainly which other file cannot be sent, once, and lets it be removed before sending', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.change(screen.getByLabelText('Other files'), { target: { files: [new File(['# notes'], 'AGENTS.md'), new File(['%PDF'], 'w4.pdf', { type: 'application/pdf' })] } });
  const problem = "AGENTS.md can't be sent. Use a PDF, a photo, Word, Excel or a text file.";
  expect(screen.getAllByText(problem)).toHaveLength(1);
  send();
  expect(mocks.submit).not.toHaveBeenCalled();
  expect(await screen.findByText(`${problem} Remove it or choose another file, then send again.`)).toBeTruthy();
  expect(screen.queryByText(/; attachment:/i)).toBeNull();

  fireEvent.click(screen.getByRole('button', { name: 'Remove AGENTS.md' }));
  expect(screen.queryByText(problem)).toBeNull();
  send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect((mocks.submit.mock.calls[0][1] as FormData).getAll('attachments[]').map(file => (file as File).name)).toEqual(['w4.pdf']);
});

it('rewrites the server refusal of an attachment as one plain line under that file', async () => {
  const refused = 'notes.txt: must be one of: pdf, png, jpg, jpeg, webp, txt, csv, doc, xls, docx, xlsx. Macro-enabled files and programs are not supported.';
  mocks.submit.mockRejectedValueOnce({ message: `${refused}; Attachment: ${refused}`, data: { details: { attachment: [refused] } } });
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.change(screen.getByLabelText('Other files'), { target: { files: [new File(['text'], 'notes.txt', { type: 'text/plain' })] } });
  send();
  expect(await screen.findByText("notes.txt can't be sent. Use a PDF, a photo, Word, Excel or a text file.")).toBeTruthy();
  expect(screen.queryByText(/must be one of/)).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Remove notes.txt' }));
  expect(screen.queryByText(/notes\.txt can't be sent/)).toBeNull();
});

it('says the real reason when the server problem has no place in the form', async () => {
  mocks.submit.mockRejectedValueOnce(Object.assign(new Error('Payroll files are not enabled for this client'), { data: { details: { company: ['Payroll files are not enabled for this client'] } } }));
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  send();
  expect((await screen.findByRole('alert')).textContent).toContain('Payroll files are not enabled for this client');
  expect(screen.queryByText(/Fix the items marked in the form/)).toBeNull();
});

it('withdraws the blocking toast on Remove and clears the whole-set limit when a source file is removed', async () => {
  mocks.submit.mockRejectedValueOnce({ message: 'Too many', data: { details: { files: ['Choose no more than 10 files at a time.'] } } });
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  send();
  expect(await screen.findByText('Choose no more than 10 files at a time.')).toBeTruthy();
  expect(screen.getByText('Your files were not sent. Fix the items marked in the form, then send again.')).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Remove revel.pdf' }));
  expect(screen.queryByText('Choose no more than 10 files at a time.')).toBeNull();
  expect(screen.queryByText(/Your files were not sent/)).toBeNull();
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Revel hours report (PDF)')));
});

it('keeps focus on the removed file\'s input when Remove is clicked before the failed send has moved focus', async () => {
  mocks.submit.mockRejectedValueOnce({ message: 'Too many', data: { details: { files: ['Choose no more than 10 files at a time.'] } } });
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  const remove = screen.getByRole('button', { name: 'Remove revel.pdf' });
  const revelInput = screen.getByLabelText('Revel hours report (PDF)');
  // Observers run right after React commits the message and before its effects, so this click
  // always lands while the form's own focus move is still pending.
  const focusedAtClick = new Promise<Element | null>(resolve => {
    const observer = new MutationObserver(() => {
      if (!screen.queryByText('Choose no more than 10 files at a time.')) return;
      observer.disconnect();
      resolve(document.activeElement);
      remove.click();
    });
    observer.observe(document.body, { childList: true, subtree: true });
  });
  send();
  expect(await focusedAtClick).not.toBe(screen.getByLabelText('Other files'));
  // Removing the file remounts its input.
  await waitFor(() => expect(screen.getByLabelText('Revel hours report (PDF)')).not.toBe(revelInput));
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Revel hours report (PDF)')));
});

it('checks file count, size and duplicate names before sending', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  const others = Array.from({ length: 10 }, (_, index) => new File(['x'], `note-${index}.txt`, { type: 'text/plain' }));
  fireEvent.change(screen.getByLabelText('Other files'), { target: { files: others } });
  expect(screen.getByText('Send no more than 10 files at a time. Remove 1 and add the rest in a message.')).toBeTruthy();
  send();
  expect(mocks.submit).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: 'Remove note-0.txt' }));
  expect(screen.queryByText(/Send no more than 10 files/)).toBeNull();

  fireEvent.change(screen.getByLabelText('Other files'), { target: { files: [new File(['different bytes'], 'note-1.txt', { type: 'text/plain' })] } });
  expect(await screen.findByText(/A file named note-1.txt is already attached/)).toBeTruthy();
  expect(screen.getAllByRole('button', { name: 'Remove note-1.txt' })).toHaveLength(1);

  const big = new File(['x'], 'big.pdf', { type: 'application/pdf' });
  Object.defineProperty(big, 'size', { value: 9 * 1024 * 1024 });
  fireEvent.change(screen.getByLabelText('Revel hours report (PDF)'), { target: { files: [big] } });
  expect(screen.getByText('big.pdf is larger than 8 MB. Choose a smaller file.')).toBeTruthy();
});

it('takes only the Excel template in the hours workbook slot', () => {
  render(<SubmissionForm period={{ ...period, intake_descriptor: DEFAULT_CORNERSTONE_WORKBOOK_DESCRIPTOR }} onSent={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Hours workbook (Excel)'), { target: { files: [new File(['a,b'], 'hours.csv', { type: 'text/csv' })] } });
  expect(screen.getByText("hours.csv can't be used here. Choose an XLSX file.")).toBeTruthy();
});

it('on a blocked send, says so in a toast and moves to the first missing field', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  send();
  expect((await screen.findAllByText(/Your files were not sent\. Attach the Revel payroll PDF\./)).length).toBe(1);
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Revel hours report (PDF)')));
});

it('on a blocked send, focuses the chosen file’s Remove button, or the notes for a notes problem', async () => {
  mocks.submit.mockRejectedValueOnce({ message: 'Invalid', data: { details: { notes: ['Keep notes under 5,000 characters'] } } });
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.change(screen.getByLabelText('Other files'), { target: { files: [new File(['# notes'], 'AGENTS.md')] } });
  send();
  await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Remove AGENTS.md' })));

  fireEvent.click(screen.getByRole('button', { name: 'Remove AGENTS.md' }));
  send();
  expect(await screen.findByText('Keep notes under 5,000 characters')).toBeTruthy();
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Notes for Tasa Bookkeeping (optional)')));
});

it('lists who has a loan taken out of pay beside the other changes: installment, how often and what’s left only', async () => {
  mocks.loans.mockResolvedValue([
    { employee_id: 4, employee_name: 'Rosa Sample', amount: '50.00', schedule: 'every_payday', left: '350.00' },
    { employee_id: 5, employee_name: 'Noel Example', amount: '25.00', schedule: 'second_payday_of_month', left: '75.00' },
    { employee_id: 6, employee_name: 'Ana Test', amount: null, schedule: 'every_payday', left: '90.00' },
  ]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  const summary = await screen.findByText('Loans taken out of pay (3)');
  expect(summary.tagName).toBe('SUMMARY');
  const items = within(screen.getByRole('list', { name: 'Loans taken out of pay' })).getAllByRole('listitem').map(item => item.textContent);
  expect(items).toEqual([
    'Ana TestEvery payday · $90.00 left',
    'Noel Example$25.00 on the second payday of the month · $75.00 left',
    'Rosa Sample$50.00 every payday · $350.00 left',
  ]);
  // The list is the company's, not one payday's.
  expect(mocks.loans).toHaveBeenCalledWith();
  expect(screen.getByText(/To stop or change a loan, add “Deduction or insurance” above/)).toBeTruthy();
});

it('never asks for the loans list for a view-only login', async () => {
  viewer.only = true;
  mocks.loans.mockResolvedValue([{ employee_id: 4, employee_name: 'Rosa Sample', amount: '50.00', schedule: 'every_payday', left: '350.00' }]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(await screen.findByRole('group', { name: 'Add something else' })).toBeTruthy();
  await new Promise(resolve => setTimeout(resolve, 0));
  expect(mocks.loans).not.toHaveBeenCalled();
  expect(screen.queryByText(/Loans taken out of pay/)).toBeNull();
});

it('says so in the list’s place when nobody has a loan, and says so plainly when they can’t be loaded', async () => {
  const view = render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(await screen.findByText('No loans are on payroll yet. A new loan you send shows here once it’s added.')).toBeTruthy();
  expect(screen.queryByText(/Loans taken out of pay/)).toBeNull();
  view.unmount();

  mocks.loans.mockRejectedValue(new Error('offline'));
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(await screen.findByText('Couldn’t load who has a loan taken out of pay. Reload the page to try again.')).toBeTruthy();
});

it('says beside Notes, before sending, that a note alone isn’t a change and what to choose instead', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  const notes = screen.getByLabelText('Notes for Tasa Bookkeeping (optional)');
  expect(screen.queryByText(/A note alone doesn’t count as a change/)).toBeNull();
  fireEvent.change(notes, { target: { value: 'Pay Ken his vacation, 16 hours' } });
  const hint = screen.getByText(/A note alone doesn’t count as a change/);
  expect(hint.textContent).toContain('Choose “Yes, add what changed” above and add it there.');
  // True for pay no button can hold (a salary), as the extra-hours help says.
  expect(hint.textContent).toContain('If nothing there fits, write it here and choose “No, nothing else changed”: Tasa Bookkeeping still gets your note.');
  expect(notes.getAttribute('aria-describedby')).toBe(hint.id);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(screen.getByText(/A note alone doesn’t count as a change/)).toBeTruthy();
  add(/^Hours not in/);
  expect(screen.queryByText(/A note alone doesn’t count as a change/)).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: /^Remove change 1/ }));
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  expect(screen.queryByText(/A note alone doesn’t count as a change/)).toBeNull();
  expect(notes.getAttribute('aria-describedby')).toBeNull();
});

it('starts extra hours on someone’s only job or only pay rate, still showing the rate, and leaves a real choice open', async () => {
  mocks.employees.mockResolvedValue([
    { id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] },
    { id: 181, name: 'Noa Sample', hourly: true, regular_extra_hours_rate: '20.13', wage_rates: [] },
    { id: 182, name: 'Lee Example', hourly: true, wage_rates: [{ id: 10, label: 'Prep', rate: '18.0' }, { id: 11, label: 'Line', rate: '19.0' }] },
  ]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  await screen.findByRole('option', { name: 'Ken Sample' });
  const job = (): HTMLSelectElement => screen.getByLabelText('Which job (and pay rate)') as HTMLSelectElement;
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } });
  expect(job().value).toBe('9');
  expect(job().selectedOptions[0].text).toBe('Prep · $18.00/hr');
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '181' } });
  expect(job().value).toBe('regular');
  expect(job().selectedOptions[0].text).toBe('Regular pay rate · $20.13/hr');
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '182' } });
  expect(job().value).toBe('');
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const [sent] = JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string);
  expect(sent).toEqual({ kind: 'extra_hours', employee_id: 180, employee_wage_rate_id: 9, regular_hours: '4', overtime_hours: '0', shown_rate: '18.0' });
});

it('opens an update with a way straight to the changes, promising nothing about files', async () => {
  render(<SubmissionForm period={period} current={keptRevision} onSent={vi.fn()} />);
  const box = screen.getByText('Adding hours or another change?').closest('[data-update-choices]') as HTMLElement;
  expect(box.textContent).not.toMatch(/stays?|won’t be sent/);
  expect(within(box).queryByRole('list')).toBeNull();
  expect(box.textContent).toContain('Choose a file below only if that file changed.');
  // It comes before the first file box.
  const firstFile = screen.getByLabelText('Revel hours report (PDF)');
  expect(box.compareDocumentPosition(firstFile) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  fireEvent.click(within(box).getByRole('button', { name: 'Go to the changes' }));
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('No, nothing else changed')));
});

it('says nothing about keeping files on a first send', () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  expect(screen.queryByText('Adding hours or another change?')).toBeNull();
});

it('shows the firm’s contact on the payday form when messaging is unavailable', () => {
  viewer.messagesOff = true;
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(screen.queryByRole('link', { name: /send Tasa Bookkeeping a message/ })).toBeNull();
  expect(screen.getByText('Don’t see that button? Call or email Tasa Bookkeeping.')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Call Tasa Bookkeeping' }).getAttribute('href')).toBe('tel:6715550100');
});

it('says where to tell the firm someone left, beside the changes, in a new tab that keeps the form', () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  expect(screen.queryByText('Did someone leave?')).toBeNull();
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  const line = screen.getByText('Did someone leave?').closest('[data-someone-left]') as HTMLElement;
  expect(line.textContent).toContain('That isn’t a change on this form.');
  expect(line.textContent).toContain('choose Someone left to give Tasa Bookkeeping their last day.');
  const link = within(line).getByRole('link', { name: 'Employees (opens in a new tab)' });
  expect(link.getAttribute('href')).toBe('/employees');
  expect(link.getAttribute('target')).toBe('_blank');
  // A waiting raise request, or the manager's own record, has no such button.
  expect(line.textContent).toContain('If you don’t see that button, send Tasa Bookkeeping a message (opens in a new tab).');
  const message = within(line).getByRole('link', { name: 'send Tasa Bookkeeping a message (opens in a new tab)' });
  expect(message.getAttribute('href')).toBe('/messages');
  expect(message.getAttribute('target')).toBe('_blank');
});

it('drops a job the form picked by itself when the person has more than one by Send, and asks', async () => {
  mocks.employees.mockResolvedValueOnce([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] }]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  await screen.findByRole('option', { name: 'Ken Sample' });
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } });
  expect((screen.getByLabelText('Which job (and pay rate)') as HTMLSelectElement).value).toBe('9');
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  // By Send, Ken has a second job.
  mocks.employees.mockResolvedValue([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }, { id: 11, label: 'Line', rate: '19.0' }] }]);
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  expect((await findFieldError()).textContent).toBe('Ken Sample’s jobs or pay rates changed since you chose them. Choose which job (and pay rate) their extra hours are for, then send again.');
  expect(mocks.submit).not.toHaveBeenCalled();
  expect((screen.getByLabelText('Which job (and pay rate)') as HTMLSelectElement).value).toBe('');
  expect(screen.getByRole('option', { name: 'Line · $19.00/hr' })).toBeTruthy();
});

it('names only the sent files that won’t go again, and nothing when none are dropped', () => {
  render(<SubmissionForm period={period} current={keptRevision} onSent={vi.fn()} />);
  const list = (): HTMLElement | null => screen.queryByRole('list', { name: 'Sent files that won’t go again' });
  const sentAgain = () => screen.queryByText(/Files you don’t change are sent again as they were/);
  expect(list()).toBeNull();
  expect(sentAgain()).toBeTruthy();
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  expect(list()!.textContent).toBe('old.xlsx won’t be sent again: you chose No tips or loans this period.');
  expect(list()!.textContent).not.toContain('revel.pdf');
  // "Sent again as it was" isn't true now, so it goes.
  expect(sentAgain()).toBeNull();
  expect(screen.getByText(/What you send now replaces what you sent/)).toBeTruthy();
  fireEvent.click(screen.getByLabelText('Send a link instead'));
  expect(list()!.textContent).toBe('old.xlsx won’t be sent again: you chose Send a link instead.');
  fireEvent.change(screen.getByLabelText('Revel hours report (PDF)'), { target: { files: [pdf()] } });
  expect(list()!.textContent).toContain('revel.pdf won’t be sent again: the new file you chose replaces it.');
  fireEvent.click(screen.getByLabelText('Attach the Excel file'));
  expect(list()!.textContent).toBe('revel.pdf won’t be sent again: the new file you chose replaces it.');
});

it('keeps the files that won’t go again in view when the update starts from Replace', () => {
  render(<SubmissionForm period={period} current={keptRevision} replace={{ role: 'revel_payroll', documentId: 1, seq: 1 }} onSent={vi.fn()} />);
  expect(screen.queryByText('Adding hours or another change?')).toBeNull();
  expect(screen.getByRole('list', { name: 'Sent files that won’t go again' }).textContent).toBe('revel.pdf won’t be sent again: choose its replacement below.');
  expect(screen.queryByText(/sent again as they were/)).toBeNull();
});

it('names a sent file from an earlier version of the form, which can’t go again', () => {
  const older = { ...keptRevision, documents: [...keptRevision.documents,
    { role: 'old_hours_sheet', file_size: 1, file_name: 'sheet.csv', document: { id: 3 } as ClientDocument },
    { role: 'revel_payroll', file_size: 1, file_name: 'lost.pdf', document: null },
  ] } as SubmissionRevision;
  render(<SubmissionForm period={period} current={older} onSent={vi.fn()} />);
  const list = screen.getByRole('list', { name: 'Sent files that won’t go again' });
  expect(Array.from(list.querySelectorAll('li')).map(item => item.textContent)).toEqual(['sheet.csv won’t be sent again.', 'lost.pdf won’t be sent again.']);
});

it('doesn’t send when it can’t look again at a job it picked by itself, keeps what was typed, and tries again', async () => {
  mocks.employees.mockResolvedValueOnce([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] }]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  await screen.findByRole('option', { name: 'Ken Sample' });
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  mocks.employees.mockRejectedValueOnce(new Error('offline'));
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); send();
  const alert = await screen.findByText('We couldn’t check Ken Sample’s jobs. Try again.');
  expect(mocks.submit).not.toHaveBeenCalled();
  expect((screen.getByLabelText('Regular hours') as HTMLInputElement).value).toBe('4');
  expect((screen.getByLabelText('Which job (and pay rate)') as HTMLSelectElement).value).toBe('9');
  mocks.employees.mockResolvedValueOnce([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] }]);
  fireEvent.click(within(alert.closest('[role="alert"]') as HTMLElement).getByRole('button', { name: 'Try again' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  expect(screen.queryByText(/We couldn’t check/)).toBeNull();
});

it('locks the whole form from Send until the answer, so what goes is what was on screen', async () => {
  const user = userEvent.setup();
  mocks.employees.mockResolvedValueOnce([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] }]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  await screen.findByRole('option', { name: 'Ken Sample' });
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '180' } });
  fireEvent.change(screen.getByLabelText('Regular hours'), { target: { value: '4' } });
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  // The second look at the employee list takes a while.
  let answer: (list: unknown) => void = () => {};
  mocks.employees.mockReturnValueOnce(new Promise(resolve => { answer = resolve; }));
  const sendButton = screen.getByRole('button', { name: 'Send to Tasa Bookkeeping' });
  sendButton.focus();
  fireEvent.click(sendButton);
  const hours = screen.getByLabelText('Regular hours') as HTMLInputElement;
  await waitFor(() => expect(hours.matches(':disabled')).toBe(true));
  for (const control of screen.getByRole('button', { name: 'Sending…' }).closest('form')!.querySelectorAll('fieldset input, fieldset button, fieldset select, fieldset textarea')) {
    expect(control.matches(':disabled')).toBe(true);
  }
  expect(document.activeElement).not.toBe(document.body);
  expect(document.activeElement?.textContent).toContain('Sending…');
  await user.type(hours, '9');
  expect(hours.value).toBe('4');
  answer([{ id: 180, name: 'Ken Sample', hourly: true, wage_rates: [{ id: 9, label: 'Prep', rate: '18.0' }] }]);
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const [sent] = JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string);
  expect(sent.regular_hours).toBe(hours.value);
});

it('unlocks with everything still there when a send fails, with focus back where it was', async () => {
  mocks.submit.mockRejectedValueOnce(new Error('Network down'));
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period')); fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  const sendButton = screen.getByRole('button', { name: 'Send to Tasa Bookkeeping' });
  sendButton.focus();
  fireEvent.click(sendButton);
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  await waitFor(() => expect(screen.getByRole('button', { name: 'Send to Tasa Bookkeeping' }).matches(':disabled')).toBe(false));
  expect(screen.getByRole('button', { name: /^Remove / })).toBeTruthy();
  expect((screen.getByLabelText('No tips or loans this period') as HTMLInputElement).checked).toBe(true);
  await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Send to Tasa Bookkeeping' })));
});

it('sends a wrong file’s problem to its Remove button and keeps the hidden picker out of the Tab order', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  const input = screen.getByLabelText('Revel hours report (PDF)');
  fireEvent.change(input, { target: { files: [new File(['x'], 'payroll.exe', { type: 'application/octet-stream' })] } });
  expect(input.tabIndex).toBe(-1);
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  screen.getByLabelText('No, nothing else changed').focus();
  send();
  await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Remove payroll.exe' })));
  fireEvent.click(screen.getByRole('button', { name: 'Remove payroll.exe' }));
  await waitFor(() => expect(screen.getByLabelText('Revel hours report (PDF)').tabIndex).toBe(0));
});

it('puts a chosen file on the picker’s line and moves focus to its Remove button', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  uploadPdf();
  const remove = await screen.findByRole('button', { name: /^Remove / });
  await waitFor(() => expect(document.activeElement).toBe(remove));
  const input = screen.getByLabelText('Revel hours report (PDF)');
  expect(input.closest('.sr-only')).toBeTruthy();
  expect(input.closest('.min-h-\\[3\\.25rem\\]')).toBe(remove.closest('.min-h-\\[3\\.25rem\\]'));
});


describe('I’ll send this later', () => {
  const hours = { kind: 'extra_hours' as const, standing_change_id: 5, employee_id: 173, employee_name: 'Jordan Worker', employee_wage_rate_id: 7, label: 'Jordan Worker · Cook', required: true, allow_none: false };
  const pay = { kind: 'owner_pay' as const, standing_change_id: 1, employee_id: 122, employee_name: 'Morgan Owner', label: 'Morgan pay', required: false };

  it('sends the rest now, without anything typed in the entry, and needs no pay rates for it', async () => {
    mocks.employees.mockReturnValue(new Promise(() => {}));
    render(<SubmissionForm period={{ ...period, standing_changes: [hours, pay] }} onSent={vi.fn()} />);
    uploadPdf();
    fireEvent.click(screen.getByLabelText('No tips or loans this period'));
    fireEvent.click(screen.getByLabelText('No, nothing else changed'));
    fireEvent.change(screen.getByLabelText('Regular hours: Jordan Worker · Cook'), { target: { value: '5' } });
    fireEvent.click(screen.getByLabelText('I’ll send this later: Jordan Worker · Cook'));
    expect(screen.getByLabelText('Regular hours: Jordan Worker · Cook')).toHaveProperty('disabled', true);
    fireEvent.click(screen.getByLabelText('None this period: Morgan pay'));
    fireEvent.click(screen.getByLabelText('I’ll send this later: Morgan pay'));
    expect(screen.getByLabelText('None this period: Morgan pay')).toHaveProperty('checked', false);
    send();
    await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
    expect(JSON.parse((mocks.submit.mock.calls[0][1] as FormData).get('changes') as string)).toEqual([
      { kind: 'extra_hours', employee_id: 173, standing_change_id: 5, employee_wage_rate_id: 7, later: true },
      { kind: 'owner_pay', employee_id: 122, standing_change_id: 1, later: true },
    ]);
  });

  it('is not a change by itself under Yes, and stays ticked on an update', async () => {
    const current = { ...keptRevision, no_changes: false, changes: [{ ...pay, later: true }] } as SubmissionRevision;
    render(<SubmissionForm period={{ ...period, standing_changes: [pay] }} current={current} onSent={vi.fn()} />);
    expect(screen.getByLabelText('I’ll send this later: Morgan pay')).toHaveProperty('checked', true);
    fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
    expect(await findFieldError()).toHaveProperty('textContent', 'Add what changed, or answer No to “Anything else changed?”');
    expect(mocks.submit).not.toHaveBeenCalled();
    expect(changeSummary(current.changes[0])).toBe('Morgan Owner · Still to come');
  });
});

it('opens each kind of change with one press, on its first box, in the words the sent list uses', async () => {
  mocks.employees.mockResolvedValue([{ id: 2, name: 'Zoe Alvarez', hourly: true, variable_salary: false, wage_rates: [] }]);
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  // Nobody's pay is set each payday, so there's no Owner pay to add.
  await waitFor(() => expect(screen.queryByRole('button', { name: 'Owner pay' })).toBeNull());
  add('New hire');
  await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Name')));
  add('Deduction or insurance');
  const deduction = within(screen.getByText('2. Deduction or insurance').closest('li')!);
  await waitFor(() => expect(document.activeElement).toBe(deduction.getByLabelText('Employee')));
  expect(within(deduction.getByLabelText('Start, keep going or stop?')).getAllByRole('option').map(option => option.textContent)).toEqual(['Choose', 'Start', 'Keep going', 'Stop']);
});

it('says how to split hours wherever regular and overtime are both asked for, and nowhere else', async () => {
  const hint = 'Count each week on its own. Only hours past 40 in one week are overtime.';
  const split = { mode: 'split' as const, overtime_mode: 'source_reports', workweeks: [] };
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }, { id: 174, name: 'Casey Contract', hourly: true, contractor: true, wage_rates: [{ id: 8, label: 'Yard', rate: '20' }] }]);
  const standing: PeriodDetail = { ...period, extra_hours_config: { ...split, overtime_past_40_only: true }, standing_changes: [{ kind: 'extra_hours', standing_change_id: 1, employee_id: 173, employee_wage_rate_id: 7, label: 'Jordan maintenance hours', wage_rate: '17.50' }] };
  render(<SubmissionForm period={standing} onSent={vi.fn()} />);
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  const box = screen.getByLabelText('Overtime hours: Jordan maintenance hours');
  expect(document.getElementById(box.getAttribute('aria-describedby')!)?.textContent).toBe(hint);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  await waitFor(() => expect(screen.getByRole('option', { name: 'Jordan Worker' })).toBeTruthy());
  expect(document.getElementById(screen.getByLabelText('Regular hours').getAttribute('aria-describedby')!)?.textContent).toBe(hint);
  fireEvent.change(screen.getByLabelText('Employee'), { target: { value: '174' } });
  expect(screen.queryByLabelText('Overtime hours')).toBeNull();
  expect(screen.getAllByText(hint)).toHaveLength(1);

  // A lower weekly limit, or a daily one: no number, in either place.
  cleanup();
  render(<SubmissionForm period={{ ...standing, extra_hours_config: { ...split, overtime_past_40_only: false } }} onSent={vi.fn()} />);
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  add(/^Hours not in/);
  expect(screen.getAllByText('Count each week on its own, using your usual overtime rule.')).toHaveLength(2);
  expect(screen.queryByText(/40/)).toBeNull();
});

it('keeps the pay rate line while an entry is left for later or none', async () => {
  mocks.employees.mockResolvedValue([{ id: 173, name: 'Jordan Worker', hourly: true, wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }]);
  const standing: PeriodDetail = { ...period, standing_changes: [{ kind: 'extra_hours', standing_change_id: 1, employee_id: 173, employee_wage_rate_id: 7, wage_rate_label: 'Cook', label: 'Jordan cook hours', wage_rate: '17.50' }] };
  render(<SubmissionForm period={standing} onSent={vi.fn()} />);
  // The same words before the list loads and after.
  expect(screen.getByText('Cook · $17.50/hr')).toBeTruthy();
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
  fireEvent.click(screen.getByLabelText('I’ll send this later: Jordan cook hours'));
  expect(screen.getByText('Cook · $17.50/hr')).toBeTruthy();
  fireEvent.click(screen.getByLabelText('None this period: Jordan cook hours'));
  expect(screen.getByText('Cook · $17.50/hr')).toBeTruthy();
});

it('keeps Send at the bottom of the screen for an update, unless something beside it must be read first', async () => {
  mocks.employees.mockResolvedValue([]);
  const bar = () => screen.getByRole('button', { name: /^Send (update|to )/ }).closest('[data-send-bar]');
  const sentOne = { id: 1, revision: 1, current: true, superseded: false, submitted_at: '2026-11-17T02:00:00Z', no_changes: false, workbook_choice: 'none', documents: [], changes: [{ kind: 'paid_leave', employee_id: 1, employee_name: 'Avery Sample', hours: '8' }] } as unknown as SubmissionRevision;
  const first = render(<SubmissionForm period={period} onSent={vi.fn()} />);
  expect(bar()).toBeNull();
  first.unmount();
  render(<SubmissionForm period={period} current={sentOne} onCancel={vi.fn()} onSent={vi.fn()} />);
  expect(within(bar() as HTMLElement).getByRole('button', { name: 'Cancel' })).toBeTruthy();
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  expect(screen.getByText(/You answered No, so this change you sent last time is/)).toBeTruthy();
  expect(bar()).toBeNull();
  await waitFor(() => expect(mocks.employees).toHaveBeenCalled());
});

it('keeps Send at the bottom of the screen when the hours report has other dates, with a way to the warning', async () => {
  mocks.checkHoursReport.mockResolvedValue({ data: { start_date: '2026-11-16', end_date: '2026-11-29', matches: false } });
  const payday = { ...period, start_date: '2026-11-30', end_date: '2026-12-13', pay_date: '2026-12-18' } as PeriodDetail;
  render(<SubmissionForm period={payday} current={keptRevision} onSent={vi.fn()} />);
  uploadPdf();
  const warning = await screen.findByText(/^The hours report you chose/);
  const bar = screen.getByRole('button', { name: 'Send update' }).closest('[data-send-bar]') as HTMLElement;
  expect(bar).toBeTruthy();
  // Read before Send, and said once.
  expect(warning.compareDocumentPosition(bar) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  expect(screen.getAllByText(/^The hours report you chose/)).toHaveLength(1);
  fireEvent.click(within(bar).getByRole('button', { name: 'Check the dates on your hours report' }));
  expect(document.activeElement).toBe(warning);
});

it('puts the Excel file button in its own named box, apart from the choices', () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  const box = () => screen.queryByRole('group', { name: 'Tips & loans Excel file to attach' });
  expect(within(box()!).getByLabelText('Tips & loans Excel file')).toBeTruthy();
  expect(within(box()!).queryByRole('radio')).toBeNull();
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  expect(box()).toBeNull();
});

describe('a problem with a change', () => {
  const people = [{ id: 1, name: 'Avery Sample', hourly: true, wage_rates: [] }];
  const refusal = (details: Record<string, string[]>) => Object.assign(new Error('Your files were not sent.'), { data: { details } });
  const change = (at: number) => within(document.querySelectorAll<HTMLElement>('[data-change-row]')[at]);
  const problems = () => [...document.querySelectorAll('[data-field-error]')].map(node => node.textContent).join(' ');
  const start = async (kinds: (string | RegExp)[]) => {
    mocks.employees.mockResolvedValue(people);
    render(<SubmissionForm period={period} onSent={vi.fn()} />);
    uploadPdf(); fireEvent.click(screen.getByLabelText('No tips or loans this period'));
    fireEvent.click(screen.getByLabelText('Yes, add what changed'));
    kinds.forEach(add);
    await screen.findAllByRole('option', { name: 'Avery Sample' });
    document.querySelectorAll('[data-change-row]').forEach((_, at) => {
      const employee = change(at).queryByLabelText('Employee');
      if (employee) fireEvent.change(employee, { target: { value: '1' } });
    });
  };

  it('goes when that change is edited, leaving the others until they are, and Send checks again', async () => {
    mocks.submit.mockRejectedValueOnce(refusal({ 'changes.1': ['Vacation or time off: enter hours greater than zero'], 'changes.2': ['Deduction or insurance: enter the deduction'] }));
    await start(['Vacation or time off', 'Deduction or insurance']);
    send();
    await waitFor(() => expect(problems()).toContain('Vacation or time off: enter hours'));
    // Editing something else leaves both.
    fireEvent.change(screen.getByLabelText('Notes for Tasa Bookkeeping (optional)'), { target: { value: 'Thanks' } });
    expect(problems()).toContain('Vacation or time off');
    fireEvent.change(change(0).getByLabelText('Hours'), { target: { value: '8' } });
    expect(problems()).toBe('Deduction or insurance: enter the deduction');
    expect(screen.getByText(/^Your files were not sent/)).toBeTruthy();
    // Taking a change off settles its problem too, and the message that nothing was sent.
    fireEvent.click(screen.getByRole('button', { name: 'Remove change 2, Deduction or insurance' }));
    expect(problems()).toBe('');
    await waitFor(() => expect(screen.queryByText(/^Your files were not sent/)).toBeNull());
    mocks.submit.mockRejectedValueOnce(refusal({ 'changes.1': ['Vacation or time off: too many hours'] }));
    send();
    await waitFor(() => expect(problems()).toBe('Vacation or time off: too many hours'));
  });

  it('goes the same way when the form itself found it', async () => {
    await start([/^Hours not in/]);
    send();
    const said = await findFieldError();
    expect(said.textContent).toMatch(/enter regular hours/);
    fireEvent.change(change(0).getByLabelText('Regular hours'), { target: { value: '4' } });
    expect(problems()).toBe('');
    expect(mocks.submit).not.toHaveBeenCalled();
  });

  it('goes with the change when No hides it, leaving the problem with a file', async () => {
    mocks.submit.mockRejectedValueOnce(refusal({ revel_payroll: ['This file could not be read'], 'changes.1': ['Vacation or time off: enter hours greater than zero'] }));
    await start(['Vacation or time off']);
    send();
    await waitFor(() => expect(problems()).toContain('Vacation'));
    fireEvent.click(screen.getByLabelText('No, nothing else changed'));
    expect(problems()).toBe('This file could not be read');
    expect(screen.getByText(/^Your files were not sent/)).toBeTruthy();
  });

  it('leaves the problem with a file where it is', async () => {
    mocks.submit.mockRejectedValueOnce(refusal({ revel_payroll: ['This file could not be read'], 'changes.1': ['Vacation or time off: enter hours greater than zero'] }));
    await start(['Vacation or time off']);
    send();
    await waitFor(() => expect(problems()).toContain('Vacation'));
    fireEvent.change(change(0).getByLabelText('Hours'), { target: { value: '8' } });
    expect(problems()).toBe('This file could not be read');
  });
});

describe('Edit on a sent change', () => {
  const people = [{ id: 1, name: 'Avery Sample', hourly: true, pay_now: { amount: '15.00', unit: 'hourly' as const, per: 'hour' as const }, wage_rates: [{ id: 7, label: 'Cook', rate: '17.5' }] }];
  const standing: PeriodDetail = { ...period, start_date: '2026-12-14', standing_changes: [{ kind: 'extra_hours', standing_change_id: 1, employee_id: 1, employee_wage_rate_id: 7, label: 'Avery cook hours', wage_rate: '17.50' }] };
  const before = { ...keptRevision, no_changes: false, changes: [
    { kind: 'paid_leave', employee_id: 1, employee_name: 'Avery Sample', hours: '8' },
    { kind: 'extra_hours', standing_change_id: 1, employee_id: 1, employee_wage_rate_id: 7, regular_hours: '4' },
    { kind: 'wage_change', employee_id: 1, employee_name: 'Avery Sample', new_wage: '17.00', wage_unit: 'hourly', wage_per: 'hour', effective_date: '2026-12-14' },
    { kind: 'new_hire', name: 'Newt Hire', starting_wage: '12', wage_unit: 'hourly' },
  ] } as SubmissionRevision;
  const show = (index: number) => { mocks.employees.mockResolvedValue(people); return render(<SubmissionForm period={standing} current={before} edit={{ index, seq: 1 }} onSent={vi.fn()} />); };

  it.each([
    [0, () => screen.getByLabelText('Employee')],
    [1, () => screen.getByLabelText('Regular hours: Avery cook hours')],
    [2, () => screen.getByLabelText('New hourly pay for Avery Sample ($)')],
    [3, () => screen.getByLabelText('Name')],
  ])('opens the update on line %i', async (index, box) => {
    show(index);
    await waitFor(() => expect(document.activeElement).toBe(box()));
  });

  it.each([['person', { employee_id: 2 }], ['job', { employee_wage_rate_id: 8 }]])('never opens an every-payday entry that is now for another %s', async (_, now) => {
    mocks.employees.mockResolvedValue(people);
    render(<SubmissionForm period={{ ...standing, standing_changes: [{ ...standing.standing_changes![0], ...now }] }} current={before} edit={{ index: 1, seq: 1 }} onSent={vi.fn()} />);
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'Send an update' })));
  });

  it('goes to the heading when that change was taken off, or for a whole update', async () => {
    const view = show(0);
    await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Employee')));
    fireEvent.click(screen.getByRole('button', { name: 'Remove change 1, Vacation or time off' }));
    view.rerender(<SubmissionForm period={standing} current={before} edit={{ index: 0, seq: 2 }} onSent={vi.fn()} />);
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'Send an update' })));
    view.unmount();
    render(<SubmissionForm period={standing} current={before} onSent={vi.fn()} />);
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'Send an update' })));
  });
});

// Round 3 testers: "The owner takes the same $2,000 every payday."
it('says who sets up pay that repeats, with a ready message, and lists what is already set up', async () => {
  render(<SubmissionForm period={period} onSent={vi.fn()} />);
  const block = () => document.querySelector<HTMLElement>('[data-same-every-payday]')!;
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(block().textContent).toContain('Same every payday? Ask Tasa Bookkeeping to set it up once.');
  expect(block().textContent).not.toContain('Already set up');
  cleanup();

  mocks.employees.mockResolvedValue([{ id: 122, name: 'Morgan Owner' }]);
  render(<SubmissionForm period={{ ...period, standing_changes: [{ kind: 'owner_pay', standing_change_id: 1, employee_id: 122, employee_name: 'Morgan Owner' }] }} onSent={vi.fn()} />);
  await screen.findByText('Morgan Owner (optional)');
  fireEvent.click(screen.getByLabelText('Yes, add what changed'));
  expect(block().textContent).toContain('Already set up: Morgan Owner.');
});
