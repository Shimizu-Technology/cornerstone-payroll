// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState, type ComponentProps, type ReactElement } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { TaxDocument, TaxDocumentRequest } from '@/services/tax-practice';
import { TaxDocumentVault } from './TaxDocumentVault';

const mocks = vi.hoisted(() => ({
  api: { listDocuments: vi.fn(), uploadDocument: vi.fn(), updateDocument: vi.fn(), documentDownloadUrl: vi.fn(), rescanDocument: vi.fn(), deleteDocument: vi.fn() },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));

const document = (overrides: Partial<TaxDocument> = {}): TaxDocument => ({
  id: 91, tax_return_id: 71, tax_client_id: 5, category: 'w2', filename: 'sample-w2.pdf', content_type: 'application/pdf',
  byte_size: 2048, checksum_sha256: 'a'.repeat(64), description: null, client_visible: false, scan_status: 'clean', scanned_at: '2026-12-02T00:00:00Z',
  downloadable: true, upload_source: 'staff', uploaded_by: { id: 3, name: 'Example Preparer' }, created_at: '2026-12-02T00:00:00Z',
  updated_at: '2026-12-02T00:00:00Z', ...overrides,
});

beforeEach(() => {
  vi.resetAllMocks();
  mocks.api.listDocuments.mockResolvedValue({ documents: [document()], nextAfterId: null });
});
afterEach(cleanup);

/** The vault with the button its card has. */
function Vault(props: Partial<ComponentProps<typeof TaxDocumentVault>>): ReactElement {
  const [adding, setAdding] = useState(false);
  return <>
    <button type="button" onClick={() => setAdding(true)}>Add a paper</button>
    <TaxDocumentVault returnId={71} {...props} adding={adding} onAddingChange={setAdding} />
  </>;
}
const openAdd = () => userEvent.click(screen.getByRole('button', { name: 'Add a paper' }));

describe('Tax Documents Vault', () => {
  it('refuses a file over 50 MB before sending anything', async () => {
    render(<Vault returnId={71} />);
    await screen.findByText('sample-w2.pdf');
    const big = new File(['x'], 'big-scan.pdf', { type: 'application/pdf' });
    Object.defineProperty(big, 'size', { value: 51 * 1024 * 1024 });
    await openAdd();
    await userEvent.upload(screen.getByLabelText('Choose files'), big);
    expect(screen.getByText(/big-scan.pdf is 51.0 MB. Files can be up to 50 MB/)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    expect(mocks.api.uploadDocument).not.toHaveBeenCalled();
  });

  it('keeps every paper somebody had already loaded when the list is read again', async () => {
    const all = Array.from({ length: 160 }, (_, index) => document({ id: index + 1, filename: `paper-${index + 1}.pdf` }));
    mocks.api.listDocuments.mockImplementation(async (_: number, { after_id = 0, per_page = 50 }: { after_id?: number; per_page?: number } = {}) => {
      const rest = all.filter((item) => item.id > after_id);
      return { documents: rest.slice(0, per_page), nextAfterId: rest.length > per_page ? rest[per_page - 1].id : null };
    });
    const rows = () => screen.getAllByText(/^paper-\d+\.pdf$/).length;
    const { rerender } = render(<Vault papersVersion="1" />);
    await screen.findByText('paper-50.pdf');
    await userEvent.click(screen.getByRole('button', { name: /Show more/ }));
    await screen.findByText('paper-100.pdf');
    await userEvent.click(screen.getByRole('button', { name: /Show more/ }));
    await screen.findByText('paper-150.pdf');
    rerender(<Vault papersVersion="2" />);
    await waitFor(() => expect(mocks.api.listDocuments.mock.calls.length).toBeGreaterThan(3));
    await waitFor(() => expect(rows()).toBeGreaterThanOrEqual(150));
    await waitFor(() => expect(mocks.api.listDocuments).toHaveBeenLastCalledWith(71, { per_page: 100, after_id: 100 }, expect.any(AbortSignal)));
    expect(screen.getByText('paper-150.pdf')).toBeTruthy();
  });

  it('keeps what was just deleted or added when an older reading of the list arrives after it', async () => {
    const old = document({ id: 90, filename: 'old-scan.pdf' });
    mocks.api.listDocuments.mockResolvedValueOnce({ documents: [old, document()], nextAfterId: null });
    const { rerender } = render(<Vault papersVersion="1" />);
    await screen.findByText('old-scan.pdf');
    let answer: (page: { documents: TaxDocument[]; nextAfterId: null }) => void = () => undefined;
    mocks.api.listDocuments.mockImplementationOnce(() => new Promise((resolve) => { answer = resolve; }));
    rerender(<Vault papersVersion="2" />);
    mocks.api.deleteDocument.mockResolvedValue(undefined);
    await userEvent.click(screen.getByRole('button', { name: 'Delete old-scan.pdf' }));
    await userEvent.click(within(screen.getByRole('dialog', { name: 'Delete old-scan.pdf?' })).getByRole('button', { name: 'Delete file' }));
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Delete old-scan.pdf' })).toBeNull());
    let again: (page: { documents: TaxDocument[]; nextAfterId: null }) => void = () => undefined;
    mocks.api.listDocuments.mockImplementationOnce(() => new Promise((resolve) => { again = resolve; }));
    await act(async () => { answer({ documents: [old, document()], nextAfterId: null }); });
    expect(screen.queryByRole('button', { name: 'Delete old-scan.pdf' })).toBeNull();
    // It asks once more, so what somebody else added still shows.
    expect(mocks.api.listDocuments).toHaveBeenCalledTimes(3);
    await act(async () => { again({ documents: [document(), document({ id: 95, filename: 'by-somebody-else.pdf' })], nextAfterId: null }); });
    expect(screen.getByText('by-somebody-else.pdf')).toBeTruthy();
    expect(mocks.api.listDocuments).toHaveBeenCalledTimes(3);
  });

  it('uploads staff files hidden from the client unless someone shows them', async () => {
    mocks.api.uploadDocument.mockResolvedValue(document({ id: 92, filename: 'sample-1099.pdf', category: '1099', scan_status: 'pending', downloadable: false }));
    render(<Vault returnId={71} />);
    await screen.findByText('sample-w2.pdf');
    const file = new File(['%PDF'], 'sample-1099.pdf', { type: 'application/pdf' });
    await openAdd();
    await userEvent.upload(screen.getByLabelText('Choose files'), file);
    const checkbox = screen.getByRole('checkbox', { name: /Show to the client in their portal/ }) as HTMLInputElement;
    expect(checkbox.checked).toBe(false);
    await userEvent.selectOptions(screen.getByLabelText('What is sample-1099.pdf?'), '1099');
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(mocks.api.uploadDocument).toHaveBeenCalledWith(71, file, { category: '1099', description: undefined, client_visible: false }));
    expect(await screen.findByText(/sample-1099.pdf was uploaded/)).toBeTruthy();
    expect(screen.getByText('Checking for viruses')).toBeTruthy();
  });

  it('tells the return page how many documents an upload added and a delete removed', async () => {
    mocks.api.uploadDocument.mockResolvedValue(document({ id: 92, filename: 'sample-1099.pdf', category: '1099', scan_status: 'pending', downloadable: false }));
    mocks.api.deleteDocument.mockResolvedValue(undefined);
    const changed = vi.fn();
    render(<Vault returnId={71} onDocumentsChanged={changed} />);
    await screen.findByText('sample-w2.pdf');

    await openAdd();
    await userEvent.upload(screen.getByLabelText('Choose files'), new File(['%PDF'], 'sample-1099.pdf', { type: 'application/pdf' }));
    await userEvent.selectOptions(screen.getByLabelText('What is sample-1099.pdf?'), '1099');
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    await waitFor(() => expect(changed).toHaveBeenCalledWith(1));

    await userEvent.click(screen.getByRole('button', { name: 'Delete sample-w2.pdf' }));
    await userEvent.click(within(screen.getByRole('dialog', { name: 'Delete sample-w2.pdf?' })).getByRole('button', { name: 'Delete file' }));
    await waitFor(() => expect(changed).toHaveBeenLastCalledWith(-1));
    expect(changed).toHaveBeenCalledTimes(2);
  });

  describe('when the file came in for something the client was asked for', () => {
    const asked = (id: number, label: string, overrides: Partial<TaxDocumentRequest> = {}): TaxDocumentRequest => ({
      id, label, category: 'w2', note: null, needed_by: null, status: 'received', ask_round: 1, asked_at: '2026-12-01T00:00:00Z', asked_by: null,
      ask_again_reason: null, received_at: '2026-12-02T00:00:00Z', received_via: 'portal', received_by: null,
      document: { id: 91, filename: 'sample-w2.pdf', scan_status: 'clean' }, file_problem: null, cancelled_at: null, cancelled_by: null, ...overrides,
    });
    const openDelete = async (requests?: TaxDocumentRequest[], onHaveAnotherFile = vi.fn()) => {
      render(<Vault returnId={71} requests={requests} clientSeesRequests={requests && true} onHaveAnotherFile={onHaveAnotherFile} />);
      await userEvent.click(await screen.findByRole('button', { name: 'Delete sample-w2.pdf' }));
      return screen.getByRole('dialog', { name: 'Delete sample-w2.pdf?' });
    };

    it('says so before the delete, and afterwards offers the copy they have in another file', async () => {
      mocks.api.deleteDocument.mockResolvedValue({ document: document({}), storage_purged: true, asked_for_again: [{ id: 301, label: 'W-2' }] });
      const onHaveAnotherFile = vi.fn();
      const dialog = await openDelete([asked(301, 'W-2'), asked(302, 'Photo ID', { document: { id: 99, filename: 'id.jpg', scan_status: 'clean' } })], onHaveAnotherFile);
      expect(within(dialog).getByText('This is the file for “W-2”. Deleting it asks the client for it again.')).toBeTruthy();
      expect(dialog.textContent).not.toContain('Photo ID');
      await userEvent.click(within(dialog).getByRole('button', { name: 'Delete file' }));
      expect(await screen.findByText('sample-w2.pdf was deleted. “W-2” is back on the client’s list as needed. They aren’t emailed about it; choose Ask again above to email them.')).toBeTruthy();
      await userEvent.click(screen.getByRole('button', { name: 'We have it in another file' }));
      expect(onHaveAnotherFile).toHaveBeenCalledWith(301);
      // The list above has it from here.
      expect(screen.getByText('sample-w2.pdf was deleted.')).toBeTruthy();
      expect(screen.queryByRole('button', { name: /in another file/ })).toBeNull();
    });

    it('doesn’t say the client is asked when they can’t see the list yet', async () => {
      mocks.api.deleteDocument.mockResolvedValue({ document: document({}), storage_purged: true, asked_for_again: [{ id: 301, label: 'W-2' }] });
      render(<Vault returnId={71} requests={[asked(301, 'W-2')]} clientSeesRequests={false} onHaveAnotherFile={vi.fn()} />);
      await userEvent.click(await screen.findByRole('button', { name: 'Delete sample-w2.pdf' }));
      const dialog = screen.getByRole('dialog', { name: 'Delete sample-w2.pdf?' });
      expect(within(dialog).getByText('This is the file for “W-2”. Deleting it puts it back on this return’s list as needed. The client can’t see that list in their portal yet.')).toBeTruthy();
      await userEvent.click(within(dialog).getByRole('button', { name: 'Delete file' }));
      expect(await screen.findByText('sample-w2.pdf was deleted. “W-2” is back on this return’s list as needed. The client can’t see that list in their portal yet.')).toBeTruthy();
      expect(screen.getByRole('button', { name: 'We have it in another file' })).toBeTruthy();
    });

    it('doesn’t say what the client sees before the list has loaded', async () => {
      mocks.api.deleteDocument.mockResolvedValue({ document: document({}), storage_purged: true, asked_for_again: [{ id: 301, label: 'W-2' }] });
      await userEvent.click(within(await openDelete()).getByRole('button', { name: 'Delete file' }));
      expect(await screen.findByText('sample-w2.pdf was deleted. “W-2” is back on this return’s list as needed.')).toBeTruthy();
    });

    it('names each one when the file came in for several', async () => {
      mocks.api.deleteDocument.mockResolvedValue({ document: document({}), storage_purged: true, asked_for_again: [{ id: 301, label: 'W-2' }, { id: 303, label: '1099-INT' }] });
      const onHaveAnotherFile = vi.fn();
      const dialog = await openDelete([asked(301, 'W-2'), asked(303, '1099-INT')], onHaveAnotherFile);
      expect(within(dialog).getByText('This is the file for “W-2” and “1099-INT”. Deleting it asks the client for them again.')).toBeTruthy();
      await userEvent.click(within(dialog).getByRole('button', { name: 'Delete file' }));
      await userEvent.click(await screen.findByRole('button', { name: 'We have “1099-INT” in another file' }));
      expect(onHaveAnotherFile).toHaveBeenCalledWith(303);
      expect(screen.getByRole('button', { name: 'We have it in another file' })).toBeTruthy();
      expect(screen.getByText(/“W-2” is back on the client’s list/)).toBeTruthy();
    });

    it('doesn’t say it asks again for something already being asked for again, or before the list has loaded', async () => {
      const dialog = await openDelete([asked(301, 'W-2'), asked(304, 'w-2', { status: 'needed', document: null, received_at: null, received_via: null })]);
      expect(dialog.textContent).not.toContain('This is the file for');
      cleanup();
      expect((await openDelete()).textContent).toContain('If it came in for something you asked for, that is needed again.');
    });
  });

  it('explains a refused upload in plain English', async () => {
    mocks.api.uploadDocument.mockRejectedValue(new ApiError('Unavailable', 503, undefined, { code: 'tax_document_uploads_unavailable' }));
    render(<Vault returnId={71} />);
    await screen.findByText('sample-w2.pdf');
    await openAdd();
    await userEvent.upload(screen.getByLabelText('Choose files'), new File(['%PDF'], 'scan.pdf', { type: 'application/pdf' }));
    await userEvent.click(screen.getByRole('button', { name: /^Upload$/ }));
    expect(await screen.findByText(/Uploads are paused because the virus scanner or document storage isn’t ready/)).toBeTruthy();
  });

  it('blocks download until the scan finds the file clean', async () => {
    mocks.api.listDocuments.mockResolvedValue({ documents: [
      document({ id: 93, filename: 'pending.pdf', scan_status: 'pending', downloadable: false }),
      document({ id: 94, filename: 'infected.pdf', scan_status: 'infected', downloadable: false }),
      document({ id: 95, filename: 'failed.pdf', scan_status: 'error', downloadable: false }),
    ], nextAfterId: null });
    render(<Vault returnId={71} />);
    const list = await screen.findByRole('list', { name: 'Papers on this return' });
    const buttons = within(list).getAllByRole('button', { name: /Download/ }) as HTMLButtonElement[];
    expect(buttons.every((button) => button.disabled)).toBe(true);
    expect(within(list).getByText('Blocked: virus found')).toBeTruthy();
    expect(within(list).getByText('Scan failed')).toBeTruthy();
    expect(within(list).getByText(/opens once the virus check finds it clean/)).toBeTruthy();
    expect(screen.getAllByRole('button', { name: /Check again/ }).length).toBeGreaterThanOrEqual(2);
    // Check again appears only once inside the document list for failed (error) scans, never for pending, infected, or clean files.
    const rescanButtons = within(list).getAllByRole('button', { name: /^Check again$/ });
    expect(rescanButtons).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /mark clean/i })).toBeNull();
  });

  it('queues a rescan for an errored file and explains when rescanning is unavailable', async () => {
    mocks.api.listDocuments.mockResolvedValue({ documents: [
      document({ id: 95, filename: 'failed.pdf', scan_status: 'error', downloadable: false }),
    ], nextAfterId: null });
    mocks.api.rescanDocument.mockRejectedValueOnce(new ApiError('Unavailable', 503, undefined, { code: 'tax_document_uploads_unavailable' }));
    mocks.api.rescanDocument.mockResolvedValueOnce(document({ id: 95, filename: 'failed.pdf', scan_status: 'pending', downloadable: false }));

    render(<Vault returnId={71} />);
    const list = await screen.findByRole('list', { name: 'Papers on this return' });
    await userEvent.click(within(list).getByRole('button', { name: /^Check again$/ }));
    expect(await screen.findByText(/Rescanning is paused because the virus scanner or document storage isn’t ready/)).toBeTruthy();

    await userEvent.click(within(list).getByRole('button', { name: /^Check again$/ }));
    await waitFor(() => expect(mocks.api.rescanDocument).toHaveBeenCalledWith(71, 95));
    expect(await screen.findByText('Checking for viruses')).toBeTruthy();
    expect(within(list).queryByRole('button', { name: /^Check again$/ })).toBeNull();
  });

  it('downloads a clean file through a short-lived link', async () => {
    mocks.api.documentDownloadUrl.mockResolvedValue({ url: 'https://storage.example.test/signed', disposition: 'attachment', expires_in: 60, expires_at: '' });
    const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => undefined);
    render(<Vault returnId={71} />);
    await userEvent.click(await screen.findByRole('button', { name: /Download/ }));
    await waitFor(() => expect(click).toHaveBeenCalled());
    expect(mocks.api.documentDownloadUrl).toHaveBeenCalledWith(71, 91);
    click.mockRestore();
  });

  it('closes the dialog after a delete finds the file already gone, and counts that file as removed only once', async () => {
    const stale = [document(), document({ id: 93, filename: 'sample-id.pdf', category: 'id', scan_status: 'pending', downloadable: false })];
    mocks.api.listDocuments.mockResolvedValue({ documents: stale, nextAfterId: null });
    mocks.api.deleteDocument.mockRejectedValue(new ApiError('Not found', 404));
    const changed = vi.fn();
    render(<Vault returnId={71} onDocumentsChanged={changed} />);

    await userEvent.click(await screen.findByRole('button', { name: 'Delete sample-w2.pdf' }));
    await userEvent.click(within(screen.getByRole('dialog', { name: 'Delete sample-w2.pdf?' })).getByRole('button', { name: 'Delete file' }));
    expect(await screen.findByText('sample-w2.pdf was already deleted.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Delete sample-w2.pdf?' })).toBeNull());
    expect(changed).toHaveBeenCalledTimes(1);
    expect(changed).toHaveBeenCalledWith(-1);

    // A reload that still lists it (a stale read), then a second delete: the count isn't taken down again.
    await userEvent.click(screen.getByRole('button', { name: /Check again/ }));
    await userEvent.click(await screen.findByRole('button', { name: 'Delete sample-w2.pdf' }));
    await userEvent.click(within(screen.getByRole('dialog', { name: 'Delete sample-w2.pdf?' })).getByRole('button', { name: 'Delete file' }));
    await waitFor(() => expect(mocks.api.deleteDocument).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Delete sample-w2.pdf?' })).toBeNull());
    expect(changed).toHaveBeenCalledTimes(1);
  });

  it('keeps a §7216 consent’s signed copy and says why', async () => {
    mocks.api.deleteDocument.mockRejectedValue(new ApiError('This file is the signed copy of a §7216 consent and is kept.', 409, undefined, { code: 'tax_document_is_consent_evidence' }));
    render(<Vault returnId={71} />);
    await userEvent.click(await screen.findByRole('button', { name: 'Delete sample-w2.pdf' }));
    const dialog = screen.getByRole('dialog', { name: 'Delete sample-w2.pdf?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Delete file' }));
    expect(await within(dialog).findByText(/signed copy of a §7216 consent, so it’s kept for the record/)).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    expect(screen.getByText('sample-w2.pdf')).toBeTruthy();
  });

  it('shows a file to the client and recategorizes it', async () => {
    mocks.api.updateDocument.mockResolvedValueOnce(document({ client_visible: true }));
    render(<Vault returnId={71} />);
    await userEvent.click(await screen.findByRole('button', { name: 'Show sample-w2.pdf to the client' }));
    expect(mocks.api.updateDocument).toHaveBeenCalledWith(71, 91, { client_visible: true });
    expect(await screen.findByText('Client can see it')).toBeTruthy();
    mocks.api.updateDocument.mockResolvedValueOnce(document({ client_visible: true, category: 'id' }));
    await userEvent.selectOptions(screen.getByLabelText('Kind of paper: sample-w2.pdf'), 'id');
    expect(mocks.api.updateDocument).toHaveBeenLastCalledWith(71, 91, { category: 'id' });
  });

  it('queues several files (picked or dropped), each with its own type, and uploads them one by one with a status each', async () => {
    const scrollIntoView = vi.fn();
    Element.prototype.scrollIntoView = scrollIntoView;
    mocks.api.uploadDocument
      .mockResolvedValueOnce(document({ id: 101, filename: 'client-w-2.pdf', scan_status: 'pending', downloadable: false }))
      .mockRejectedValueOnce(new ApiError('Unavailable', 503, undefined, { code: 'tax_document_storage_unavailable' }))
      .mockResolvedValueOnce(document({ id: 103, filename: 'photo-id.png', content_type: 'image/png', category: 'id', scan_status: 'pending', downloadable: false }));
    render(<Vault returnId={71} />);
    await screen.findByText('sample-w2.pdf');
    await openAdd();
    expect(screen.getByLabelText('Choose files').hasAttribute('multiple')).toBe(true);
    expect(screen.getByText('Choose files').tagName).toBe('LABEL');

    const w2 = new File(['%PDF'], 'client-w-2.pdf', { type: 'application/pdf' });
    const k1 = new File(['%PDF'], 'k1-statement.pdf', { type: 'application/pdf' });
    await userEvent.upload(screen.getByLabelText('Choose files'), [w2, k1]);
    const photo = new File(['png'], 'photo-id.png', { type: 'image/png' });
    fireEvent.drop(screen.getByTestId('tax-document-dropzone'), { dataTransfer: { files: [photo] } });

    const queue = screen.getByRole('list', { name: 'Files to upload' });
    expect(within(queue).getAllByRole('listitem')).toHaveLength(3);
    expect((screen.getByLabelText('What is client-w-2.pdf?') as HTMLSelectElement).value).toBe('w2');
    await userEvent.selectOptions(screen.getByLabelText('What is photo-id.png?'), 'id');
    await userEvent.click(screen.getByRole('button', { name: 'Upload 3 files' }));

    await waitFor(() => expect(mocks.api.uploadDocument).toHaveBeenCalledTimes(3));
    expect(mocks.api.uploadDocument).toHaveBeenNthCalledWith(1, 71, w2, { category: 'w2', description: undefined, client_visible: false });
    expect(mocks.api.uploadDocument).toHaveBeenNthCalledWith(3, 71, photo, { category: 'id', description: undefined, client_visible: false });
    expect(await screen.findByText('2 files were uploaded. Each can be opened once the virus check finds it clean.')).toBeTruthy();
    // The failed file stays queued with its reason; the uploaded ones join the list and the newest scrolls into view.
    const remaining = screen.getByRole('list', { name: 'Files to upload' });
    expect(within(remaining).getByText('k1-statement.pdf')).toBeTruthy();
    expect(within(remaining).getByText('Not uploaded')).toBeTruthy();
    expect(within(remaining).getByText(/Document storage is briefly unavailable/)).toBeTruthy();
    const list = screen.getByRole('list', { name: 'Papers on this return' });
    expect(within(list).getByText('photo-id.png')).toBeTruthy();
    await waitFor(() => expect(scrollIntoView).toHaveBeenCalled());
    expect(scrollIntoView.mock.contexts[0]).toBe(globalThis.document.getElementById('tax-document-row-103'));
  });

  it('previews only clean PDFs and images, from a blob URL revoked on close', async () => {
    mocks.api.listDocuments.mockResolvedValue({ documents: [
      document(),
      document({ id: 93, filename: 'pending.pdf', scan_status: 'pending', downloadable: false }),
      document({ id: 94, filename: 'infected.pdf', scan_status: 'infected', downloadable: false }),
      document({ id: 95, filename: 'not-scanned.png', content_type: 'image/png', scan_status: 'not_scanned', downloadable: false }),
      document({ id: 96, filename: 'workbook.xlsx', content_type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' }),
    ], nextAfterId: null });
    mocks.api.documentDownloadUrl.mockResolvedValue({ url: 'https://storage.example.test/signed-inline', disposition: 'inline', expires_in: 60, expires_at: '' });
    const fetchMock = vi.fn().mockResolvedValue({ ok: true, status: 200, blob: () => Promise.resolve(new Blob(['%PDF'])) });
    vi.stubGlobal('fetch', fetchMock);
    const createObjectURL = vi.fn(() => 'blob:preview-1');
    const revokeObjectURL = vi.fn();
    Object.assign(URL, { createObjectURL, revokeObjectURL });
    try {
      render(<Vault returnId={71} />);
      await screen.findByText('pending.pdf');
      expect(screen.getAllByRole('button', { name: /^Preview / })).toHaveLength(1);
      for (const name of ['pending.pdf', 'infected.pdf', 'not-scanned.png', 'workbook.xlsx']) {
        expect(screen.queryByRole('button', { name: `Preview ${name}` })).toBeNull();
      }

      await userEvent.click(screen.getByRole('button', { name: 'Preview sample-w2.pdf' }));
      const dialog = screen.getByRole('dialog', { name: 'Preview sample-w2.pdf' });
      const frame = await within(dialog).findByTitle('Preview of sample-w2.pdf');
      expect(frame.getAttribute('src')).toBe('blob:preview-1');
      expect(mocks.api.documentDownloadUrl).toHaveBeenCalledWith(71, 91, 'inline');
      expect(fetchMock).toHaveBeenCalledWith('https://storage.example.test/signed-inline', expect.objectContaining({ credentials: 'omit' }));
      await userEvent.click(within(dialog).getByRole('button', { name: 'Close' }));
      await waitFor(() => expect(revokeObjectURL).toHaveBeenCalledWith('blob:preview-1'));
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it('rejects non-HTTP preview links and surfaces non-OK HTTP storage errors instead of falling back to an iframe', async () => {
    mocks.api.documentDownloadUrl.mockResolvedValueOnce({ url: 'javascript:alert(1)', disposition: 'inline', expires_in: 60, expires_at: '' });
    mocks.api.documentDownloadUrl.mockResolvedValueOnce({ url: 'local-tax-vault://bucket/doc.pdf', disposition: 'inline', expires_in: 60, expires_at: '' });
    mocks.api.documentDownloadUrl.mockResolvedValueOnce({ url: 'https://storage.example.test/expired', disposition: 'inline', expires_in: 60, expires_at: '' });
    const fetchMock = vi.fn().mockResolvedValue({ ok: false, status: 403 });
    vi.stubGlobal('fetch', fetchMock);
    try {
      render(<Vault returnId={71} />);
      await screen.findByText('sample-w2.pdf');

      // javascript: URL is rejected before fetch or iframe render
      await userEvent.click(screen.getByRole('button', { name: 'Preview sample-w2.pdf' }));
      let dialog = screen.getByRole('dialog', { name: 'Preview sample-w2.pdf' });
      expect(await within(dialog).findByText(/preview couldn’t load/i)).toBeTruthy();
      expect(within(dialog).queryByTitle('Preview of sample-w2.pdf')).toBeNull();
      expect(fetchMock).not.toHaveBeenCalled();
      await userEvent.click(within(dialog).getByRole('button', { name: 'Close' }));

      // local-tax-vault:// URL is rejected cleanly
      await userEvent.click(screen.getByRole('button', { name: 'Preview sample-w2.pdf' }));
      dialog = screen.getByRole('dialog', { name: 'Preview sample-w2.pdf' });
      expect(await within(dialog).findByText(/preview couldn’t load/i)).toBeTruthy();
      expect(within(dialog).queryByTitle('Preview of sample-w2.pdf')).toBeNull();
      await userEvent.click(within(dialog).getByRole('button', { name: 'Close' }));

      // 403 HTTP error surfaces error alert instead of falling back to iframe src
      await userEvent.click(screen.getByRole('button', { name: 'Preview sample-w2.pdf' }));
      dialog = screen.getByRole('dialog', { name: 'Preview sample-w2.pdf' });
      expect(await within(dialog).findByText(/preview couldn’t load/i)).toBeTruthy();
      expect(within(dialog).queryByTitle('Preview of sample-w2.pdf')).toBeNull();
      expect(fetchMock).toHaveBeenCalledTimes(1);
      await userEvent.click(within(dialog).getByRole('button', { name: 'Close' }));
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it('shows the batch limit message when more than 20 files are queued at once', async () => {
    render(<Vault returnId={71} />);
    await screen.findByText('sample-w2.pdf');
    const twentyTwo = Array.from({ length: 22 }, (_, idx) => new File(['%PDF'], `file-${idx + 1}.pdf`, { type: 'application/pdf' }));
    await openAdd();
    await userEvent.upload(screen.getByLabelText('Choose files'), twentyTwo);
    expect(screen.getByText(/Up to 20 files go up at a time/)).toBeTruthy();
    const queue = screen.getByRole('list', { name: 'Files to upload' });
    expect(within(queue).getAllByRole('listitem')).toHaveLength(20);
  });

  it('reports a failed “show more” in an error alert, not a success one', async () => {
    mocks.api.listDocuments.mockResolvedValueOnce({ documents: [document()], nextAfterId: 91 });
    mocks.api.listDocuments.mockRejectedValueOnce(new ApiError('Unavailable', 503));
    render(<Vault returnId={71} />);
    await userEvent.click(await screen.findByRole('button', { name: 'Show more papers' }));
    const alert = await screen.findByText('More papers couldn’t be loaded. Try again.');
    expect(alert.closest('[role="alert"]')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Show more papers' })).toBeTruthy();
  });
});
