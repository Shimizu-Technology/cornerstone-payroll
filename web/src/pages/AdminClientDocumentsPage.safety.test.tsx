// @vitest-environment jsdom
import { MemoryRouter, useNavigate } from 'react-router';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { AdminClientDocumentsPage } from './AdminClientDocumentsPage';
import type { ClientDocument } from '@/services/api';

const mocks = vi.hoisted(() => ({ prepare: vi.fn(), get: vi.fn(), preview: vi.fn(), review: vi.fn(), list: vi.fn(), employees: vi.fn(), upload: vi.fn(), delete: vi.fn(), unarchive: vi.fn(), capabilities: [] as string[], recipientCount: 0 }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { role: 'admin' }, isLoading: false }) }));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompany: { id: 1, name: 'Starfruit Lane Kitchen', client_capabilities: mocks.capabilities }, activeCompanyId: 1, loading: false }),
}));
vi.mock('@/components/client-portal/PortalAlertRecipientsPanel', async () => {
  const { useEffect } = await import('react');
  return {
    PortalAlertRecipientsPanel: ({ onRecipientCountChange }: { onRecipientCountChange?: (count: number) => void }) => {
      useEffect(() => { onRecipientCountChange?.(mocks.recipientCount); }, [onRecipientCountChange]);
      return <section aria-label="Portal alert recipients" />;
    },
  };
});
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/components/client-portal/PortalMessagesPanel', () => ({ PortalMessagesPanel: ({ initialThreadId }: { initialThreadId: number }) => <section aria-label={`Conversation ${initialThreadId}`} /> }));
vi.mock('@/components/documents/FilesStillNeeded', () => ({ FilesStillNeeded: () => <section aria-label="What we still need" /> }));
vi.mock('@/components/documents/DocumentPreviewModal', () => ({ DocumentPreviewModal: ({ open, onOpenChange, document, payload }: { open: boolean; onOpenChange: (open: boolean) => void; document: ClientDocument | null; payload: { message?: string } | null }) => open ? <section aria-label="Preview"><output>{document?.title}: {payload?.message}</output><button onClick={() => onOpenChange(false)}>Close preview</button></section> : null }));
vi.mock('@/lib/documentPreview', () => ({ prepareDocumentPreview: mocks.prepare }));
vi.mock('@/services/api', () => ({
  getActiveCompanyId: () => 1,
  adminClientDocumentsApi: { get: mocks.get, preview: mocks.preview, review: mocks.review, list: mocks.list, upload: mocks.upload, delete: mocks.delete, unarchive: mocks.unarchive },
  employeesApi: { list: mocks.employees }, adminPortalThreadsApi: {},
}));
const document = { id: 1, title: 'Payroll hours', file_name: 'hours.csv', category: 'payroll_source', created_at: '2026-11-11T00:00:00Z', file_size: 100, uploaded_by_id: 1, visible_to_client: true } as ClientDocument;
beforeEach(() => {
  vi.clearAllMocks();
  mocks.prepare.mockResolvedValue({ kind: 'unsupported' });
  mocks.preview.mockResolvedValue({ blob: new Blob(['synthetic']) });
  mocks.capabilities = [];
  mocks.recipientCount = 0;
  mocks.list.mockResolvedValue({ data: [document] });
  mocks.employees.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
});
afterEach(() => { cleanup(); vi.restoreAllMocks(); });

/** Opens the upload form and says who can see the file. */
function startUpload(who: 'client' | 'team' = 'client'): HTMLFormElement {
  fireEvent.click(screen.getByRole('button', { name: 'Add a file' }));
  const form = screen.getByRole('form', { name: 'Add a file' }) as HTMLFormElement;
  fireEvent.click(within(form).getByRole('radio', { name: who === 'client' ? 'Starfruit Lane Kitchen and our team' : 'Only our team' }));
  return form;
}
const SHARE = 'Share with Starfruit Lane Kitchen';

it('keeps the chosen upload and shows its plain server error', async () => {
  const user = userEvent.setup();
  mocks.upload.mockRejectedValue(new Error('File notice.pdf does not match its file extension. Please export it again.'));
  const { container } = render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  startUpload();
  await user.upload(container.querySelector('input[type="file"]') as HTMLInputElement, new File(['synthetic'], 'notice.pdf', { type: 'application/pdf' }));
  await user.click(screen.getByRole('button', { name: SHARE }));
  expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('does not match'));
  expect(screen.getByText('notice.pdf')).toBeTruthy();
});

it('keeps archived evidence readable and offers staff unarchive', async () => {
  const user = userEvent.setup();
  vi.spyOn(window, 'confirm').mockReturnValue(true);
  mocks.delete.mockResolvedValue({ message: 'File archived. It is kept with its messages.' });
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  mocks.list.mockResolvedValue({ data: [{ ...document, archived_at: '2026-11-11T00:00:00Z' }] });
  await user.click(screen.getAllByRole('button', { name: 'Delete' })[0]);
  expect(await screen.findByText('File archived. It is kept with its messages.')).toBeTruthy();
  expect(screen.getAllByText('File archived · kept as evidence')).toHaveLength(2);
  for (const button of screen.getAllByRole('button', { name: /^(Preview|Download)$/ })) expect((button as HTMLButtonElement).disabled).toBe(false);
  expect(screen.getAllByRole('button', { name: 'Unarchive' })).toHaveLength(2);
  mocks.unarchive.mockResolvedValue({ message: 'File unarchived.' });
  mocks.list.mockResolvedValue({ data: [document] });
  await user.click(screen.getAllByRole('button', { name: 'Unarchive' })[0]);
  expect(await screen.findByText('File unarchived.')).toBeTruthy();
  expect(mocks.unarchive).toHaveBeenCalledWith(1);
  expect(screen.queryByText('File archived · kept as evidence')).toBeNull();
});

it('offers no Delete on a file a payroll was built from, and says why', async () => {
  mocks.list.mockResolvedValue({ data: [{ ...document, title: 'Payroll hours · Dec 14–27 · revision 1', used_in_payroll: true }, { ...document, id: 2, title: 'Lease' }] });
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours · Dec 14–27');
  // One copy for phones and one for the table.
  expect(screen.getAllByText('A payroll was built from this file, so it can’t be deleted.')).toHaveLength(2);
  expect(screen.getAllByRole('button', { name: 'Delete' })).toHaveLength(2);
  expect(screen.getAllByRole('button', { name: 'Download' })).toHaveLength(4);
});

it('uploads 30 images in three sequential requests and shows progress', async () => {
  const user = userEvent.setup();
  let finishFirst!: (value: unknown) => void;
  mocks.upload.mockImplementationOnce(() => new Promise((resolve) => { finishFirst = resolve; }))
    .mockResolvedValue({ data: [], message: 'Shared' });
  const { container } = render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  const files = Array.from({ length: 30 }, (_, i) => new File(['image'], `timesheet-${i}.jpg`, { type: 'image/jpeg' }));
  startUpload();
  await user.upload(container.querySelector('input[type="file"]') as HTMLInputElement, files);
  await user.click(screen.getByRole('button', { name: SHARE }));
  expect(mocks.upload).toHaveBeenCalledTimes(1);
  expect((mocks.upload.mock.calls[0][0] as FormData).getAll('files[]')).toHaveLength(10);
  expect(screen.getByRole('status').textContent).toContain('0 of 30');
  finishFirst({ data: [] });
  expect(await screen.findByText('30 documents shared successfully')).toBeTruthy();
  expect(mocks.upload).toHaveBeenCalledTimes(3);
  for (const [payload] of mocks.upload.mock.calls) expect(payload.getAll('files[]')).toHaveLength(10);
});


it('reports the failed filename and retains only that file after a mixed batch', async () => {
  const user = userEvent.setup();
  mocks.upload.mockImplementation(async (payload: FormData) => {
    const files = payload.getAll('files[]') as File[];
    if (files.some((file) => file.name === 'bad.jpg')) throw Object.assign(new Error('File does not match its extension.'), { status: 422 });
    return { data: [] };
  });
  const { container } = render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  startUpload();
  await user.upload(container.querySelector('input[type="file"]') as HTMLInputElement,
    [new File(['good'], 'good.jpg', { type: 'image/jpeg' }), new File(['bad'], 'bad.jpg', { type: 'image/jpeg' })]);
  await user.click(screen.getByRole('button', { name: SHARE }));
  expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('bad.jpg: File does not match'));
  expect(screen.getByText('Document shared successfully')).toBeTruthy();
  expect(screen.getByText('bad.jpg')).toBeTruthy();
  expect(screen.queryByText('good.jpg')).toBeNull();
});

it.each([false, true])('resets metadata only after complete success (failure: %s)', async (fails) => {
  const user = userEvent.setup();
  mocks.employees.mockResolvedValue({ data: [{ id: 7, first_name: 'Synthetic', last_name: 'Worker' }], meta: { total_pages: 1 } });
  mocks.upload.mockImplementation(async () => {
    if (fails) throw new Error('Please retry');
    return { data: [] };
  });
  const { container } = render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  const form = startUpload('team');
  const title = within(form).getByLabelText('Title (optional)') as HTMLInputElement;
  const notes = within(form).getByLabelText('Note (optional)') as HTMLTextAreaElement;
  const selects = form.querySelectorAll('select');
  fireEvent.change(title, { target: { value: 'Previous title' } });
  fireEvent.change(notes, { target: { value: 'Previous notes' } });
  fireEvent.change(selects[0], { target: { value: 'payroll_source' } });
  fireEvent.change(selects[1], { target: { value: '7' } });
  await user.upload(container.querySelector('input[type="file"]') as HTMLInputElement, new File(['synthetic'], 'test.pdf', { type: 'application/pdf' }));
  await user.click(screen.getByRole('button', { name: 'Save for our team only' }));
  if (fails) await screen.findByRole('alert');
  else await screen.findByText('Document saved. Client users can’t see it.');
  expect(title.value).toBe(fails ? 'Previous title' : '');
  expect(notes.value).toBe(fails ? 'Previous notes' : '');
  expect(selects[0].value).toBe(fails ? 'payroll_source' : 'misc');
  expect(selects[1].value).toBe(fails ? '7' : '');
  // Nobody is chosen for the next file.
  expect([...form.querySelectorAll<HTMLInputElement>('input[type="radio"]')].map(radio => radio.checked)).toEqual([false, fails]);
  expect(form.hidden).toBe(!fails);
  expect(screen.queryByText('test.pdf') !== null).toBe(fails);
});

it('shows alert recipients and the no-recipient warning only to client administrators', async () => {
  const { unmount } = render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  expect(screen.queryByLabelText('Portal alert recipients')).toBeNull();
  expect(screen.queryByText('No one receives portal alerts for this client.')).toBeNull();
  unmount();

  mocks.capabilities = ['manage_client_administration'];
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  expect(await screen.findByLabelText('Portal alert recipients')).toBeTruthy();
  expect(await screen.findByText('No one receives portal alerts for this client.')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Choose alert recipients' }).getAttribute('href')).toBe('#portal-alert-recipients');
});

it('hides the warning once the client has recipients', async () => {
  mocks.capabilities = ['manage_client_administration'];
  mocks.recipientCount = 2;
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  expect(await screen.findByLabelText('Portal alert recipients')).toBeTruthy();
  expect(screen.queryByText('No one receives portal alerts for this client.')).toBeNull();
});


it('keeps the exact inbox document review action available after closing its preview', async () => {
  const user = userEvent.setup();
  mocks.get.mockResolvedValue({ data: document });
  mocks.preview.mockResolvedValue({ blob: new Blob(['synthetic']) });
  mocks.review.mockResolvedValue({ data: { ...document, reviewed_at: '2026-11-12T00:00:00Z' } });
  render(<MemoryRouter initialEntries={['/companies/1/client-documents?document_id=1&inbox=%2Fapp%2Fclient-inbox']}><AdminClientDocumentsPage /></MemoryRouter>);
  await user.click(await screen.findByRole('button', { name: 'Close preview' }));
  await user.click(screen.getByRole('button', { name: 'Mark reviewed' }));
  expect(await screen.findByText('Reviewed by staff')).toBeTruthy();
  expect(mocks.review).toHaveBeenCalledWith(1);
  expect((screen.getByRole('button', { name: 'Mark reviewed' }) as HTMLButtonElement).disabled).toBe(true);
});

it('keeps the newest manual preview when an inbox preview finishes later', async () => {
  let finishOld!: (value: { kind: string; message: string; objectUrl: string }) => void;
  const second = { ...document, id: 2, title: 'Second file' };
  mocks.get.mockResolvedValue({ data: document });
  mocks.list.mockResolvedValue({ data: [document, second] });
  mocks.prepare.mockImplementationOnce(() => new Promise(resolve => { finishOld = resolve; }))
    .mockResolvedValue({ kind: 'unsupported', message: 'Second payload' });
  render(<MemoryRouter initialEntries={['/companies/1/client-documents?document_id=1']}><AdminClientDocumentsPage /></MemoryRouter>);
  await waitFor(() => expect(mocks.prepare).toHaveBeenCalledOnce());
  await screen.findAllByText('Second file');
  const row = screen.getAllByText('Second file').find(node => node.closest('tr'))!.closest('tr')!;
  fireEvent.click(row.querySelector('button')!);
  await screen.findByText('Second file: Second payload');
  const revoke = vi.spyOn(URL, 'revokeObjectURL');
  await act(async () => finishOld({ kind: 'image', message: 'Old payload', objectUrl: 'blob:old-preview' }));
  expect(screen.getByText('Second file: Second payload')).toBeTruthy();
  expect(screen.queryByText(/Old payload/)).toBeNull();
  expect(revoke).toHaveBeenCalledWith('blob:old-preview');
});

function NextDocument(): React.ReactElement {
  const navigate = useNavigate();
  return <button onClick={() => navigate('/companies/1/client-documents?document_id=2')}>Open second inbox file</button>;
}

it('does not let a late review of the previous inbox file replace the new one', async () => {
  const second = { ...document, id: 2, title: 'Second inbox file' };
  let finish!: (value: { data: ClientDocument }) => void;
  mocks.get.mockImplementation((id: number) => Promise.resolve({ data: id === 1 ? document : second }));
  mocks.review.mockImplementation(() => new Promise(resolve => { finish = resolve; }));
  render(<MemoryRouter initialEntries={['/companies/1/client-documents?document_id=1']}><NextDocument /><AdminClientDocumentsPage /></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: 'Mark reviewed' }));
  await waitFor(() => expect(mocks.review).toHaveBeenCalledWith(1));
  fireEvent.click(screen.getByRole('button', { name: 'Open second inbox file' }));
  await screen.findByRole('heading', { name: 'Second inbox file' });
  await act(async () => finish({ data: { ...document, reviewed_at: '2026-11-12T00:00:00Z' } }));
  expect(screen.getByRole('heading', { name: 'Second inbox file' })).toBeTruthy();
  expect(screen.getByText('Waiting on staff review')).toBeTruthy();
  expect((screen.getByRole('button', { name: 'Mark reviewed' }) as HTMLButtonElement).disabled).toBe(false);
});

it('blocks stale pagination while a new first-page document search is pending', async () => {
  const meta = { current_page: 1, per_page: 50, total_pages: 2, total_count: 51 };
  mocks.list.mockResolvedValueOnce({ data: [document], meta });
  let finish!: (value: { data: ClientDocument[]; meta: typeof meta }) => void;
  mocks.list.mockImplementationOnce(() => new Promise(resolve => { finish = resolve; }));
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findByRole('button', { name: 'Load more files' });
  fireEvent.change(screen.getByLabelText('Search files'), { target: { value: 'Second' } });
  expect(screen.queryByRole('button', { name: 'Load more files' })).toBeNull();
  await waitFor(() => expect(mocks.list).toHaveBeenCalledTimes(2));
  expect(mocks.list.mock.calls.map(([params]) => params.page)).toEqual([1, 1]);
  await act(async () => finish({ data: [{ ...document, id: 2, title: 'Second file' }], meta: { ...meta, total_count: 1, total_pages: 1 } }));
  await screen.findAllByText('Second file');
  expect(screen.queryByText('Payroll hours')).toBeNull();
  expect(screen.queryByRole('button', { name: 'Load more files' })).toBeNull();
});

it('clears previous file results when the new search fails', async () => {
  mocks.list.mockResolvedValueOnce({ data: [document] }).mockRejectedValueOnce(new Error('Search unavailable'));
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  fireEvent.change(screen.getByLabelText('Search files'), { target: { value: 'Different files' } });
  await screen.findByText('Search unavailable');
  expect(screen.queryByText('Payroll hours')).toBeNull();
  // A failed load never reads as "no files".
  expect(screen.queryByText('No files match.')).toBeNull();
  mocks.list.mockResolvedValue({ data: [document] });
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
  expect((await screen.findAllByText('Payroll hours')).length).toBeGreaterThan(0);
});

it('names every upload field by its label', async () => {
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  const form = within(startUpload());

  expect(form.getByRole('textbox', { name: 'Title (optional)' })).toBeTruthy();
  expect(form.getByRole('combobox', { name: 'Kind of file' })).toBeTruthy();
  expect(form.getByRole('combobox', { name: 'Employee' })).toBeTruthy();
  expect(form.getByRole('textbox', { name: 'Note (optional)' })).toBeTruthy();
  expect(form.getByRole('radiogroup', { name: 'Who can see it?' })).toBeTruthy();
  const files = form.getByLabelText('Files');
  expect(files.getAttribute('type')).toBe('file');
  expect(files.getAttribute('aria-describedby')).toBeTruthy();
});

it('chooses nobody for staff, and adds nothing until they say who can see the file', async () => {
  const user = userEvent.setup();
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  await user.click(screen.getByRole('button', { name: 'Add a file' }));
  const form = screen.getByRole('form', { name: 'Add a file' });
  for (const radio of within(form).getAllByRole('radio')) expect((radio as HTMLInputElement).checked).toBe(false);
  await user.upload(within(form).getByLabelText('Files'), new File(['synthetic'], 'memo.pdf', { type: 'application/pdf' }));
  await user.click(within(form).getByRole('button', { name: 'Add file' }));
  expect((await screen.findByRole('alert')).textContent).toContain('Choose who can see this file.');
  expect(mocks.upload).not.toHaveBeenCalled();
});

it('never offers to share an ID, and says why', async () => {
  const user = userEvent.setup();
  mocks.list.mockResolvedValue({ data: [document], meta: { total_count: 1, total_pages: 1, current_page: 1, per_page: 50, sensitive_documents_visible: true } });
  mocks.upload.mockResolvedValue({ data: [] });
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  const form = within(startUpload('client'));
  fireEvent.change(form.getByRole('combobox', { name: 'Kind of file' }), { target: { value: 'identity' } });
  const shared = form.getByRole('radio', { name: 'Starfruit Lane Kitchen and our team' }) as HTMLInputElement;
  expect(shared.disabled).toBe(true);
  expect(shared.checked).toBe(false);
  expect((form.getByRole('radio', { name: 'Only our team' }) as HTMLInputElement).checked).toBe(true);
  expect(form.getByText('Identity and I-9 files can’t be shared with client users.')).toBeTruthy();
  await user.upload(form.getByLabelText('Files'), new File(['synthetic'], 'passport.pdf', { type: 'application/pdf' }));
  await user.click(form.getByRole('button', { name: 'Save for our team only' }));
  expect(await screen.findByText('Document saved. Client users can’t see it.')).toBeTruthy();
  expect((mocks.upload.mock.calls[0][0] as FormData).get('visible_to_client')).toBe('false');
});

it.each([false, true])('asks again for onboarding files and follows the sensitive documents setting (on: %s)', async (on) => {
  mocks.list.mockResolvedValue({ data: [document], meta: { total_count: 1, total_pages: 1, current_page: 1, per_page: 50, sensitive_documents_visible: on } });
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  const form = within(startUpload('client'));
  const shared = form.getByRole('radio', { name: 'Starfruit Lane Kitchen and our team' }) as HTMLInputElement;
  for (const value of ['employee_onboarding', 'direct_deposit']) {
    fireEvent.change(form.getByRole('combobox', { name: 'Kind of file' }), { target: { value } });
    expect(shared.checked).toBe(false);
    expect(shared.disabled).toBe(!on);
  }
});

it('opens on what the client sent, and keeps what our team added apart', async () => {
  const ours = { ...document, id: 2, title: 'Payroll schedule', shared_by_staff: true };
  const meta = { current_page: 1, per_page: 50, total_pages: 1, total_count: 1, from_client_count: 1, from_firm_count: 1 };
  mocks.list.mockImplementation(async ({ sent_by }: { sent_by: string }) => ({ data: sent_by === 'firm' ? [ours] : [document], meta }));
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  expect(screen.getByRole('button', { name: 'From the client (1)' }).getAttribute('aria-pressed')).toBe('true');
  expect(screen.queryByText('Payroll schedule')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'From our team (1)' }));
  await screen.findAllByText('Payroll schedule');
  expect(screen.queryByText('Payroll hours')).toBeNull();
  expect(mocks.list).toHaveBeenLastCalledWith(expect.objectContaining({ sent_by: 'firm', page: 1 }));
});

it('shows each payroll file in the list with the pay period it was sent for, once', async () => {
  mocks.list.mockResolvedValue({ data: [{ ...document, submission_groups: [
    { id: 8, label: 'Pay period files · Nov 2 – Nov 15, 2026 · revision 2' }, { id: 7, label: 'Pay period files · Nov 2 – Nov 15, 2026 · revision 1' },
  ] }] });
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  const table = await screen.findByRole('table');
  expect(within(table).getAllByText('Payroll hours')).toHaveLength(1);
  expect(within(table).getByText('Sent for pay period Nov 2 – Nov 15, 2026')).toBeTruthy();
  expect(screen.queryByText(/revision/)).toBeNull();
});

it('links to Messages, and opens a conversation here only from a link to it', async () => {
  const view = render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  await screen.findAllByText('Payroll hours');
  expect(screen.getByRole('link', { name: 'Messages with Starfruit Lane Kitchen' }).getAttribute('href')).toBe('/companies/1/client-messages');
  expect(screen.queryByRole('region', { name: /Conversation/ })).toBeNull();
  view.unmount();
  render(<MemoryRouter initialEntries={['/companies/1/client-documents?thread_id=12']}><AdminClientDocumentsPage /></MemoryRouter>);
  expect(await screen.findByRole('region', { name: 'Conversation 12' })).toBeTruthy();
});

it('puts Preview and Download beside the file name, so a wide row never hides them', async () => {
  render(<MemoryRouter><AdminClientDocumentsPage /></MemoryRouter>);
  const table = await screen.findByRole('table');
  const titleCell = within(table).getAllByText('Payroll hours')[0].closest('td')!;
  expect(within(titleCell).getByRole('button', { name: 'Preview' })).toBeTruthy();
  expect(within(titleCell).getByRole('button', { name: 'Download' })).toBeTruthy();
  expect(within(table).getAllByRole('button', { name: 'Preview' })).toHaveLength(1);
});
