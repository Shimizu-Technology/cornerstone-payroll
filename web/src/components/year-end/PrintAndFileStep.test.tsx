// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { PrintAndFileStep } from './PrintAndFileStep';
import { ApiError } from '@/services/api';
import type { ActiveYearEndStep, YearEndChecklist, YearEndDocument } from '@/lib/year-end';

const mocks = vi.hoisted(() => ({ downloadDocument: vi.fn() }));
vi.mock('@/services/api', () => ({
  yearEndApi: { downloadDocument: mocks.downloadDocument },
  ApiError: class ApiError extends Error {
    status: number;
    data: unknown;
    constructor(message: string, status = 500, _details?: unknown, data?: unknown) { super(message); this.status = status; this.data = data; }
  },
}));

const checklist = {
  company: { id: 7, name: 'Tumon Bakery', active: true, test_workspace: false },
  tax_year: 2026, status: 'needs_action', issue_count: 1, next_step: 'mark_ready', files_w2: true, files_1099: false,
  permissions: { can_record_decision: true, can_acknowledge: true, can_mark_ready: true }, steps: [],
} satisfies YearEndChecklist;

function document(key: string, overrides: Partial<YearEndDocument> = {}): YearEndDocument {
  const drt = key === 'w2_drt_copy_1';
  return {
    key,
    title: drt ? 'Copy 1 for Guam DRT' : 'Employee copies (B and C)',
    description: drt ? 'Your record; not mailed when you e-file.' : 'Print and give to each employee by Feb 1, 2027.',
    detail: drt ? '4 employees, two to a page.' : '4 employees, one sheet each, by last name.',
    format: 'pdf', contains_full_ssn: drt, draft: true, available: true, unavailable_reason: null,
    download: { path: drt ? '/admin/reports/w2_gu_copy_1_drt' : '/admin/reports/w2_gu_employee_copies', params: { year: 2026 } },
    ...overrides,
  };
}

function step(final: boolean, documents = [document('w2_employee_copies', { draft: !final }), document('w2_drt_copy_1', { draft: !final })]): ActiveYearEndStep<'print_and_file'> {
  return { key: 'print_and_file', number: 8, title: 'Print and file', status: 'available', summary: '', issues: [], data: { final, documents } };
}

function openRecords() {
  fireEvent.click(screen.getByText('Keep for your records'));
}

function row(title: string): HTMLElement {
  return screen.getByRole('listitem', { name: title });
}

describe('PrintAndFileStep', () => {
  const createObjectURL = vi.fn(() => 'blob:w2');
  const revokeObjectURL = vi.fn();

  beforeEach(() => {
    vi.clearAllMocks();
    Object.assign(URL, { createObjectURL, revokeObjectURL });
    vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it('explains the missing DRT transmitter code beside the unavailable final file and offers the draft', async () => {
    const title = '1099 e-file for GuamTax';
    const final = document('form_1099_pub1220', { title, format: 'txt', draft: false, available: false, missing_transmitter_code: true });
    const draft = document('form_1099_pub1220', { title: `Draft ${title}`, draft_confirmation: 'Test file only.' });
    render(<MemoryRouter><PrintAndFileStep checklist={checklist} step={step(true, [final, draft])} /></MemoryRouter>);
    expect(screen.getByText('1099 files and Form 1096 need: Guam e-file code (TCC).')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Add e-file details' }).getAttribute('href'))
      .toBe('/year-end?year=2026&efile_details=1#filing-submitter');
    // The blocked file has no dead button, only what it waits for.
    expect(within(row(title)).queryByRole('button')).toBeNull();
    expect(within(row(title)).getByText('Needs your firm’s e-file details')).toBeTruthy();
    fireEvent.click(within(row(draft.title)).getByRole('checkbox', { name: 'Test file only.' }));
    expect(within(row(draft.title)).getByRole('button', { name: 'Download draft 1099 e-file for GuamTax' })).toHaveProperty('disabled', false);
  });

  it('shows which firm fields are missing from a draft and updates when the checklist reloads', () => {
    const draft = document('form_1099_pub1220', {
      title: 'Draft 1099 e-file for GuamTax', format: 'txt', missing_firm_fields: ['contact_name', 'address_line1'],
    });
    const page = (entry: YearEndDocument) => <MemoryRouter><PrintAndFileStep checklist={checklist} step={step(false, [entry])} /></MemoryRouter>;
    const { rerender } = render(page(draft));
    const filing = row(draft.title);
    expect(screen.getByText('1099 files and Form 1096 need: contact name, street address.')).toBeTruthy();
    expect(within(filing).queryByRole('button')).toBeNull();
    rerender(page({ ...draft, missing_firm_fields: [] }));
    expect(screen.queryByText('Add your firm’s e-file details first')).toBeNull();
    expect(within(filing).getByRole('button', { name: 'Download draft 1099 e-file for GuamTax' })).toHaveProperty('disabled', false);
  });

  it('shows the firm details needed for 1096 totals by the download', () => {
    const totals = document('form_1096_totals', {
      title: '1096 totals (for your records)', draft: false, available: false,
      missing_firm_fields: ['contact_phone'], missing_transmitter_code: true,
    });
    render(<MemoryRouter><PrintAndFileStep checklist={checklist} step={step(true, [totals])} /></MemoryRouter>);
    // Said before the records are opened, not only beside the download at the end.
    expect(screen.getByText('1099 files and Form 1096 need: contact phone, Guam e-file code (TCC).')).toBeTruthy();
    openRecords();
    expect(within(row(totals.title)).queryByRole('button')).toBeNull();
  });

  it('says once what every file needs, and apart what only one kind needs', () => {
    render(<MemoryRouter><PrintAndFileStep checklist={checklist} step={step(true, [
      document('w2_efile', { title: 'W-2 e-file', format: 'txt', draft: false, missing_firm_fields: ['ein', 'bso_user_id'] }),
      document('form_1099_pub1220', { title: '1099 e-file', format: 'txt', draft: false, available: false, missing_firm_fields: ['ein'], missing_transmitter_code: true }),
    ])} /></MemoryRouter>);
    expect(screen.getByText('W-2 and 1099 files need: firm EIN.')).toBeTruthy();
    expect(screen.getByText('W-2 files need: Social Security login ID (BSO).')).toBeTruthy();
    expect(screen.getByText('1099 files and Form 1096 need: Guam e-file code (TCC).')).toBeTruthy();
    expect(screen.getAllByRole('link', { name: 'Add e-file details' })).toHaveLength(1);
  });

  it('lists the upload steps in order, and none in a practice copy', () => {
    const files = [document('w2_efile', { title: 'W-2 e-file', format: 'txt', draft: false }), document('form_1099_pub1220', { title: '1099 e-file', format: 'txt', draft: false })];
    const { rerender } = render(<PrintAndFileStep checklist={checklist} step={step(true, files)} />);
    const steps = within(screen.getByText('How to file').parentElement!).getAllByRole('listitem').map((item) => item.textContent);
    expect(steps).toEqual([
      expect.stringContaining('check it in AccuWage'),
      expect.stringContaining('Business Services Online (BSO) and GuamTax.com'),
      expect.stringContaining('It goes to Guam DRT, not the IRS'),
      expect.stringContaining('Save each receipt in step 1'),
    ]);
    rerender(<PrintAndFileStep checklist={{ ...checklist, company: { ...checklist.company, test_workspace: true } }} step={step(false, files)} />);
    expect(screen.queryByText(/How to file/)).toBeNull();
  });

  it('leaves out of the steps a file this client doesn’t file, and keeps one that only waits for firm details', () => {
    const w2 = document('w2_efile', { title: 'W-2 e-file', format: 'txt', draft: false });
    const notNeeded = document('form_1099_pub1220', { title: '1099 e-file', format: 'txt', draft: false, available: false, unavailable_reason: 'No 1099s are due for 2026.' });
    const page = (files: YearEndDocument[]) => <MemoryRouter><PrintAndFileStep checklist={checklist} step={step(true, files)} /></MemoryRouter>;
    const { rerender } = render(page([w2, notNeeded]));
    const steps = () => screen.getByText('How to file').parentElement!.textContent;
    expect(steps()).toContain('Download the W-2 e-file');
    expect(steps()).not.toContain('1099');

    rerender(page([{ ...w2, available: false, unavailable_reason: 'Not available in a practice copy.' }, { ...notNeeded, unavailable_reason: null, missing_transmitter_code: true }]));
    expect(steps()).not.toContain('W-2');
    expect(steps()).toContain('Download the 1099 e-file');

    rerender(page([{ ...w2, available: false, unavailable_reason: 'No W-2s are due for 2026.' }, notNeeded]));
    expect(screen.queryByText('How to file')).toBeNull();
  });

  it('doesn’t say firm details come first when a file can already go', () => {
    const w2 = document('w2_efile', { title: 'W-2 e-file', format: 'txt', draft: false });
    const waiting = document('form_1099_pub1220', { title: '1099 e-file', format: 'txt', draft: false, available: false, missing_transmitter_code: true });
    render(<MemoryRouter><PrintAndFileStep checklist={checklist} step={step(true, [w2, waiting])} /></MemoryRouter>);
    expect(screen.getByText('Some files still need your firm’s e-file details')).toBeTruthy();
    expect(screen.queryByText('Add your firm’s e-file details first')).toBeNull();
  });

  it('says on the closed records section that firm details are missing, and nothing once they are in', () => {
    const totals = document('form_1096_totals', { title: '1096 totals', missing_firm_fields: ['contact_phone'] });
    const page = (entry: YearEndDocument) => <MemoryRouter><PrintAndFileStep checklist={checklist} step={step(true, [entry])} /></MemoryRouter>;
    const { rerender } = render(page(totals));
    expect(screen.getByText('Keep for your records').closest('summary')?.textContent).toContain('1 needs firm details');
    rerender(page({ ...totals, missing_firm_fields: [] }));
    expect(screen.getByText('Keep for your records').closest('summary')?.textContent).not.toContain('firm details');
  });

  it('marks the 1099 payer record as holding full TINs and downloads the recipient copies from their endpoint', async () => {
    const recipient = document('form_1099_recipient_copies', {
      title: '1099-NEC for each contractor (Copy B)', description: 'Print and give or mail to each contractor by Feb 1, 2027.',
      detail: '3 contractors, one sheet each, by name.', contains_full_ssn: false, contains_full_tin: false, draft: false,
      download: { path: '/admin/reports/form_1099_nec_recipient_copies', params: { year: 2026 } },
    });
    const payer = document('form_1099_payer_record', {
      title: '1099-NEC payer record', description: 'Keep with your filing records. Not mailed when you e-file with Guam DRT.',
      detail: '3 contractors, one form a page.', contains_full_ssn: false, contains_full_tin: true, draft: false, available: false,
      unavailable_reason: 'Needs client-management access (contains full TINs).',
      download: { path: '/admin/reports/form_1099_nec_payer_record', params: { year: 2026 } },
    });
    mocks.downloadDocument.mockResolvedValue({ blob: new Blob(['%PDF']), filename: '1099-NEC_2026_Tumon_Bakery_Recipient_Copies_B.pdf' });
    render(<PrintAndFileStep checklist={checklist} step={step(true, [recipient, payer])} />);

    openRecords();
    const payerRow = row('1099-NEC payer record');
    expect(within(payerRow).getByText(/It has full tax ID numbers \(SSNs and EINs\)\. Keep the file and the printout somewhere secure\./)).toBeTruthy();
    expect(within(payerRow).getByText('Needs client-management access (contains full TINs).')).toBeTruthy();
    expect(within(payerRow).getByRole('button', { name: 'Download 1099 payer copies (PDF)' })).toHaveProperty('disabled', true);

    const recipientRow = row('1099-NEC for each contractor (Copy B)');
    expect(within(recipientRow).queryByText(/Do not email this file/)).toBeNull();
    fireEvent.click(within(recipientRow).getByRole('button', { name: 'Download 1099s for contractors (PDF)' }));
    await waitFor(() => expect(mocks.downloadDocument).toHaveBeenCalledWith({ path: '/admin/reports/form_1099_nec_recipient_copies', params: { year: 2026 } }, 7));
  });

  it('lists each document with its one-line explanation, as drafts before the W-2s are marked ready', () => {
    render(<PrintAndFileStep checklist={checklist} step={step(false)} />);

    const employee = row('Employee copies (B and C)');
    expect(within(employee).getByText('Print and give to each employee by Feb 1, 2027.')).toBeTruthy();
    expect(within(employee).getByText('Draft')).toBeTruthy();
    expect(within(employee).queryByText(/Do not email this file/)).toBeNull();
    expect(within(employee).getByRole('button', { name: 'Download draft W-2s for employees (PDF)' })).toBeTruthy();

    openRecords();
    const drt = row('Copy 1 for Guam DRT');
    expect(within(drt).getByText('Your record; not mailed when you e-file.')).toBeTruthy();
    expect(within(drt).getByText(/It has full Social Security numbers\. Keep the file and the printout somewhere secure\./)).toBeTruthy();
  });

  it('requires opt-in confirmation only for the draft e-file and sends its scoped path and mode', async () => {
    const confirmation = "Test file only — do not upload as your filing.";
    const efile = document('w2_efile', { title: 'W-2 e-file (SSA and GuamTax)', format: 'txt', contains_full_ssn: true,
      draft_confirmation: confirmation, download: { path: '/admin/reports/w2_gu_efw2', params: { year: 2026, mode: 'draft' } } });
    const totals = document('w3ss_totals', { title: 'W-3SS totals (for your records)',
      download: { path: '/admin/reports/w3ss_pdf', params: { year: 2026, mode: 'draft' } } });
    mocks.downloadDocument.mockResolvedValue({ blob: new Blob(['file']), filename: 'draft.txt' });
    render(<PrintAndFileStep checklist={checklist} step={step(false, [document('w2_employee_copies'), document('w2_drt_copy_1'), efile, totals])} />);
    expect(screen.getByText('Keep for your records').closest('details')?.open).toBe(false);
    openRecords();
    expect(screen.getAllByRole('listitem').filter((item) => item.hasAttribute('aria-labelledby'))).toHaveLength(4);
    const filing = row(efile.title);
    const button = within(filing).getByRole('button', { name: 'Download draft W-2 e-file' });
    expect(button.hasAttribute('disabled')).toBe(true);
    fireEvent.click(button);
    expect(mocks.downloadDocument).not.toHaveBeenCalled();
    fireEvent.click(within(filing).getByRole('checkbox'));
    fireEvent.click(button);
    await waitFor(() => expect(mocks.downloadDocument).toHaveBeenCalledWith(efile.download, 7));
    expect(within(row(totals.title)).queryByRole('checkbox')).toBeNull();
    expect(within(row(totals.title)).getByRole('button', { name: 'Download draft W-3SS totals (PDF)' }).hasAttribute('disabled')).toBe(false);
    fireEvent.click(within(row(totals.title)).getByRole('button', { name: 'Download draft W-3SS totals (PDF)' }));
    await waitFor(() => expect(mocks.downloadDocument).toHaveBeenCalledWith(totals.download, 7));
  });

  it('downloads final e-files without a draft confirmation and reports server rejections', async () => {
    const efile = document('w2_efile', { title: 'W-2 e-file (SSA and GuamTax)', format: 'txt', contains_full_ssn: true,
      draft: false, download: { path: '/admin/reports/w2_gu_efw2', params: { year: 2026, mode: 'final' } } });
    mocks.downloadDocument.mockRejectedValueOnce(new Error('Inputs changed; mark ready again'));
    render(<PrintAndFileStep checklist={checklist} step={step(true, [efile])} />);
    expect(screen.queryByRole('checkbox')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Download W-2 e-file' }));
    await waitFor(() => expect(screen.getByRole('alert').textContent).toContain('Inputs changed'));
    expect(mocks.downloadDocument).toHaveBeenCalledWith(efile.download, 7);
  });

  it('tells the filing section only when a final e-file was saved', async () => {
    const final = document('w2_efile', { title: 'W-2 e-file (SSA and GuamTax)', format: 'txt', contains_full_ssn: true,
      draft: false, download: { path: '/admin/reports/w2_gu_efw2', params: { year: 2026, mode: 'final' } } });
    const totals = document('w3ss_totals', { title: 'W-3SS totals (for your records)', draft: false,
      download: { path: '/admin/reports/w3ss_pdf', params: { year: 2026, mode: 'final' } } });
    const downloaded = vi.fn();
    mocks.downloadDocument.mockResolvedValue({ blob: new Blob(['file']), filename: 'final.txt' });
    render(<PrintAndFileStep checklist={checklist} step={step(true, [final, totals])} onFinalFileDownloaded={downloaded} />);
    openRecords();
    fireEvent.click(within(row(totals.title)).getByRole('button', { name: 'Download W-3SS totals (PDF)' }));
    await waitFor(() => expect(mocks.downloadDocument).toHaveBeenCalledTimes(1));
    expect(downloaded).not.toHaveBeenCalled();
    fireEvent.click(within(row(final.title)).getByRole('button', { name: 'Download W-2 e-file' }));
    await waitFor(() => expect(downloaded).toHaveBeenCalledTimes(1));
  });

  it('never reports a draft e-file as a final file', async () => {
    const draft = document('w2_efile', { title: 'W-2 e-file (SSA and GuamTax)', format: 'txt', contains_full_ssn: true,
      download: { path: '/admin/reports/w2_gu_efw2', params: { year: 2026, mode: 'draft' } } });
    const downloaded = vi.fn();
    mocks.downloadDocument.mockResolvedValue({ blob: new Blob(['file']), filename: 'draft.txt' });
    render(<PrintAndFileStep checklist={checklist} step={step(false, [draft])} onFinalFileDownloaded={downloaded} />);
    fireEvent.click(screen.getByRole('button', { name: 'Download draft W-2 e-file' }));
    await waitFor(() => expect(mocks.downloadDocument).toHaveBeenCalledTimes(1));
    expect(downloaded).not.toHaveBeenCalled();
  });

  it('explains capability-disabled e-files while allowing records totals', () => {
    const reason = 'Needs client-management access (contains full SSNs).';
    render(<PrintAndFileStep checklist={checklist} step={step(true, [
      document('w2_efile', { title: 'W-2 e-file (SSA and GuamTax)', format: 'txt', draft: false, available: false, unavailable_reason: reason }),
      document('w3ss_totals', { title: 'W-3SS totals (for your records)', draft: false }),
    ])} />);
    expect(screen.getByText(reason)).toBeTruthy();
    expect(within(row('W-2 e-file (SSA and GuamTax)')).getByRole('button').hasAttribute('disabled')).toBe(true);
    openRecords();
    expect(within(row('W-3SS totals (for your records)')).getByRole('button').hasAttribute('disabled')).toBe(false);
  });

  it('offers final PDFs once the W-2s are marked ready', () => {
    render(<PrintAndFileStep checklist={checklist} step={step(true)} />);

    expect(screen.queryByText('Draft')).toBeNull();
    expect(screen.getByRole('button', { name: 'Download W-2s for employees (PDF)' })).toBeTruthy();
    expect(screen.getByText('Keep for your records').closest('details')?.open).toBe(false);
    openRecords();
    expect(screen.getByRole('button', { name: 'Download W-2 Copy 1 (PDF)' })).toBeTruthy();
  });

  it('downloads through the endpoint the checklist names, for this client, showing progress', async () => {
    let finish: (value: { blob: Blob; filename: string }) => void = () => {};
    mocks.downloadDocument.mockReturnValue(new Promise((resolve) => { finish = resolve; }));
    render(<PrintAndFileStep checklist={checklist} step={step(true)} />);

    openRecords();
    fireEvent.click(within(row('Copy 1 for Guam DRT')).getByRole('button', { name: 'Download W-2 Copy 1 (PDF)' }));

    expect(mocks.downloadDocument).toHaveBeenCalledWith({ path: '/admin/reports/w2_gu_copy_1_drt', params: { year: 2026 } }, 7);
    const button = within(row('Copy 1 for Guam DRT')).getByRole('button', { name: /Preparing PDF/ });
    expect(button.getAttribute('aria-busy')).toBe('true');

    finish({ blob: new Blob(['%PDF'], { type: 'application/pdf' }), filename: 'W-2GU_2026_Tumon_Bakery_Copy1_DRT.pdf' });
    await waitFor(() => expect(createObjectURL).toHaveBeenCalledTimes(1));
    expect(HTMLAnchorElement.prototype.click).toHaveBeenCalledTimes(1);
    // Revoked later, not right after the click, so mobile Safari can read it.
    expect(revokeObjectURL).not.toHaveBeenCalled();
    expect(within(row('Copy 1 for Guam DRT')).getByRole('button', { name: 'Download W-2 Copy 1 (PDF)' }).hasAttribute('disabled')).toBe(false);
  });

  it('shows a clear error and retries', async () => {
    mocks.downloadDocument
      .mockRejectedValueOnce(new Error('Cornerstone does not file 2026 W-2s for this client.'))
      .mockResolvedValueOnce({ blob: new Blob(['%PDF']), filename: 'copies.pdf' });
    render(<PrintAndFileStep checklist={checklist} step={step(false)} />);

    fireEvent.click(within(row('Employee copies (B and C)')).getByRole('button', { name: 'Download draft W-2s for employees (PDF)' }));

    const alert = await within(row('Employee copies (B and C)')).findByRole('alert');
    expect(alert.textContent).toContain('Cornerstone does not file 2026 W-2s for this client.');
    fireEvent.click(within(alert).getByRole('button', { name: 'Try again' }));

    await waitFor(() => expect(createObjectURL).toHaveBeenCalledTimes(1));
    expect(mocks.downloadDocument).toHaveBeenCalledTimes(2);
    expect(within(row('Employee copies (B and C)')).queryByRole('alert')).toBeNull();
  });

  it('asks for a fresh download when the W-2 data changed while the file was made', async () => {
    const changed = "This client's W-2 data changed while the file was being made. Download again.";
    mocks.downloadDocument
      .mockRejectedValueOnce(new ApiError(`${changed} Reload the record and review the latest values before trying again.`, 409, undefined, { error: changed }))
      .mockResolvedValueOnce({ blob: new Blob(['%PDF']), filename: 'copies.pdf' });
    render(<PrintAndFileStep checklist={checklist} step={step(true)} />);

    openRecords();
    fireEvent.click(within(row('Copy 1 for Guam DRT')).getByRole('button', { name: 'Download W-2 Copy 1 (PDF)' }));

    const alert = await within(row('Copy 1 for Guam DRT')).findByRole('alert');
    // Only the server's instruction, not the generic reload advice.
    expect(within(alert).getByText(changed).textContent).toBe(changed);
    expect(createObjectURL).not.toHaveBeenCalled();
    fireEvent.click(within(alert).getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(createObjectURL).toHaveBeenCalledTimes(1));
  });

  it('keeps each line of a list of fields to shorten', async () => {
    const message = "These W-2GU copies can't be made until these are fixed:\n• Maria Cruz: the address is too long to fit Box f — shorten it on the employee's profile.\n• Jose Aguon: the last name is too long to fit Box e — shorten it on the employee's profile.";
    mocks.downloadDocument.mockRejectedValueOnce(new Error(message));
    render(<PrintAndFileStep checklist={checklist} step={step(false)} />);

    fireEvent.click(within(row('Employee copies (B and C)')).getByRole('button', { name: 'Download draft W-2s for employees (PDF)' }));

    const text = within(await within(row('Employee copies (B and C)')).findByRole('alert')).getByText(/Maria Cruz/);
    expect(text.textContent).toBe(message);
    expect(text.className).toContain('whitespace-pre-line');
  });

  it('withholds Copy 1 in a practice copy, saying why, while employee copies stay available as drafts', () => {
    const practice = { ...checklist, company: { ...checklist.company, test_workspace: true } };
    const reason = 'Not available in a practice copy — it contains full SSNs.';
    render(<PrintAndFileStep checklist={practice} step={step(false, [
      document('w2_employee_copies'),
      document('w2_drt_copy_1', { available: false, unavailable_reason: reason }),
    ])} />);

    openRecords();
    const drt = row('Copy 1 for Guam DRT');
    expect(within(drt).getByText(reason)).toBeTruthy();
    expect(within(drt).getByRole('button', { name: 'Download draft W-2 Copy 1 (PDF)' }).hasAttribute('disabled')).toBe(true);
    expect(within(row('Employee copies (B and C)')).getByRole('button', { name: 'Download draft W-2s for employees (PDF)' }).hasAttribute('disabled')).toBe(false);
  });

  it('explains a document that cannot be downloaded yet', () => {
    const reason = 'No employees have 2026 W-2 wages.';
    render(<PrintAndFileStep checklist={checklist} step={step(false, [document('w2_employee_copies', { available: false, unavailable_reason: reason })])} />);

    expect(screen.getByText(reason)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Download draft W-2s for employees (PDF)' }).hasAttribute('disabled')).toBe(true);
    expect(screen.queryByText('Draft')).toBeNull();
  });
});


it('does not require confirmation for a future draft document without opt-in', () => {
  render(<PrintAndFileStep checklist={checklist} step={step(false, [document('form_1099', { title: '1099 records' })])} />);
  openRecords();
  expect(screen.queryByRole('checkbox')).toBeNull();
  expect(screen.getByRole('button', { name: 'Download draft 1099 records' }).hasAttribute('disabled')).toBe(false);
});
