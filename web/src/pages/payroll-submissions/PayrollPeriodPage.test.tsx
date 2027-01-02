// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createMemoryRouter, MemoryRouter, Route, RouterProvider, Routes, useNavigate } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { PayrollPeriodPage } from './PayrollPeriodPage';
import type { PeriodDetail, SubmissionRevision } from '@/services/payrollSubmissions';
import type { ClientDocument } from '@/services/api';

const mocks = vi.hoisted(() => ({
  get: vi.fn(), submit: vi.fn(), decide: vi.fn(), acknowledge: vi.fn(), createDraft: vi.fn(), seen: vi.fn(), employees: vi.fn(), answerLater: vi.fn(), markChange: vi.fn(),
  threadGet: vi.fn(), message: vi.fn(), checkHoursReport: vi.fn(), mosa: true, viewOnly: false,
  messageBlocked: null as null | 'no_messages',
}));
vi.mock('@/hooks/useMessageFirmBlock', async importOriginal => {
  const actual = await importOriginal<typeof import('@/hooks/useMessageFirmBlock')>();
  return { useMessageFirmBlock: () => { const real = actual.useMessageFirmBlock(); return mocks.messageBlocked ?? real; } };
});
vi.mock('@/hooks/useFirmContact', () => ({ useFirmContact: () => ({ ready: true, contact: { firm_name: 'Tasa Bookkeeping', support_phone: '(671) 555-0100', support_email: null } }) }));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => mocks.viewOnly }));
vi.mock('@/services/payrollSubmissions', async original => {
  const actual = await original<typeof import('@/services/payrollSubmissions')>();
  const threads = { get: mocks.threadGet, markRead: vi.fn() };
  const documents = { download: vi.fn(), preview: vi.fn() };
  return {
    ...actual,
    clientPayrollSubmissionsApi: { get: mocks.get, submit: mocks.submit, answerLater: mocks.answerLater, checkHoursReport: mocks.checkHoursReport, decide: mocks.decide, employees: mocks.employees, message: mocks.message, loans: async () => [], threads, documents },
    adminPayrollSubmissionsApi: { get: mocks.get, markChange: mocks.markChange, acknowledge: mocks.acknowledge, createDraft: mocks.createDraft, seen: mocks.seen, employees: mocks.employees, message: mocks.message, threads, documents },
  };
});
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 2, activeOrganizationName: 'Tasa Bookkeeping', activeCompany: { payroll_intake_source_types: mocks.mosa ? ['mosa_revel'] : [] } }) }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title, description }: { title: string; description?: string }) => <header><h1>{title}</h1><p>{description}</p></header> }));

const doc = (id: number, name: string): ClientDocument => ({ id, title: name, file_name: name, content_type: 'application/pdf', file_size: 10, category: 'payroll_source', created_at: '2026-11-17T00:00:00Z', visible_to_client: true, shared_by_staff: false, uploaded_by_id: 1, preview_status: 'not_required', preview_available: true, scan_status: 'clean' } as ClientDocument);
const revision = (n: number, current: boolean): SubmissionRevision => ({
  // Each update has its own time: revision 1 on Nov 16, revision 2 on Nov 17 (noon in Guam).
  id: n, revision: n, current, superseded: !current, submitted_at: `2026-11-${15 + n}T02:00:00Z`, submitted_by_name: 'Emma Client',
  acknowledged_at: null, acknowledged_by_name: null, no_changes: n === 1, notes: null, changes_link_url: null,
  changes: n === 2 ? [{ kind: 'paid_leave' as const, label: 'Vacation or time off', employee_id: 5, employee_name: 'Sam Worker', hours: '35' }] : [],
  documents: [{ role: 'revel_payroll' as const, file_name: `revel-${n}.pdf`, file_size: 10, document: doc(100 + n, `revel-${n}.pdf`) }],
});
const period = (overrides: Partial<PeriodDetail> = {}): PeriodDetail => ({
  ref: '9', id: 9, start_date: '2026-11-02', end_date: '2026-11-15', label: 'Nov 2–15, 2026', pay_date: '2026-11-20', status: 'submitted', status_label: 'Sent to Cornerstone',
  client_state: 'files_sent', client_payroll_status: 'preparing',
  open_for_files: true, opens_on: '2026-11-15', current_revision: 2, last_submitted_at: '2026-11-17T02:00:00Z', status_changed_at: null,
  schedule_note: '', thread_id: null, allowed_actions: ['submit', 'message'], submissions: [revision(2, true), revision(1, false)], drafts: [], history: [], ...overrides,
});
const renderAt = (audience: 'client' | 'staff', path = audience === 'client' ? '/payroll-files/9' : '/companies/2/payroll-submissions/9') => render(
  <MemoryRouter initialEntries={[path]}><Routes>
    <Route path="/payroll-files/:ref" element={<PayrollPeriodPage audience="client" />} />
    <Route path="/companies/:companyId/payroll-submissions/:ref" element={<PayrollPeriodPage audience="staff" />} />
  </Routes></MemoryRouter>, { wrapper: FeedbackProvider });

beforeEach(() => {
  vi.clearAllMocks();
  mocks.mosa = true;
  mocks.viewOnly = false;
  mocks.messageBlocked = null;
  mocks.employees.mockResolvedValue([{ id: 5, name: 'Sam Worker' }]);
  mocks.seen.mockResolvedValue(undefined);
  mocks.checkHoursReport.mockResolvedValue({ data: { start_date: null, end_date: null, matches: null } });
  mocks.get.mockResolvedValue({ data: period() });
});
afterEach(cleanup);

it('shows the current revision and keeps the superseded one visible', async () => {
  renderAt('client');
  expect(await screen.findByRole('heading', { name: 'Payroll Nov 2 – 15, 2026' })).toBeTruthy();
  expect(screen.getByRole('heading', { name: 'What you sent' })).toBeTruthy();
  expect(screen.queryByRole('heading', { name: 'What the client sent' })).toBeNull();
  expect(screen.getByText(/Pay date Nov 20, 2026/)).toBeTruthy();
  const current = screen.getByRole('region', { name: 'What you sent on Nov 17, 12:00 PM Guam time' });
  expect(within(current).getByText('In use')).toBeTruthy();
  expect(within(current).getByText(/Sam Worker · 35 hours/)).toBeTruthy();
  expect(within(current).queryByText(/Waiting for/)).toBeNull();
  expect(screen.getByText('Replaced by your Nov 17, 12:00 PM Guam time update')).toBeTruthy();
  expect(document.body.textContent).not.toMatch(/[Rr]evision|[Ss]uperseded|opened/);
  // The Status box says the status in the client's words, with the firm's name.
  expect(screen.getByText('Sent')).toBeTruthy();
});

it('links clients to Messages for the period conversation without rendering an inline composer', async () => {
  mocks.get.mockResolvedValue({ data: period({ thread_id: 55 }) });
  renderAt('client');
  const link = await screen.findByRole('link', { name: /Open this period’s conversation in Messages/ });
  expect(link.getAttribute('href')).toBe('/messages?thread_id=55');
  expect(screen.queryByRole('button', { name: 'Send message' })).toBeNull();
});

it('carries the period reference to Messages when no period conversation exists yet', async () => {
  mocks.get.mockResolvedValue({ data: period({ id: null, ref: '2026-11-02_2026-11-15', thread_id: null }) });
  renderAt('client', '/payroll-files/2026-11-02_2026-11-15');
  const link = await screen.findByRole('link', { name: /Start this period’s conversation in Messages/ });
  expect(link.getAttribute('href')).toBe('/messages?period_ref=2026-11-02_2026-11-15');
});

it.each([false, true])('shows who to call instead of starting a conversation on a plan without messages, and still opens an old one (view-only: %s)', async viewOnly => {
  mocks.messageBlocked = 'no_messages';
  mocks.viewOnly = viewOnly;
  const first = renderAt('client');
  const messages = within(await screen.findByRole('region', { name: 'Messages' }));
  expect(messages.getByTestId('who-to-call').textContent).toContain('Questions about this pay period? Call Tasa Bookkeeping.');
  expect(screen.queryByRole('link', { name: /in Messages/ })).toBeNull();
  first.unmount();

  mocks.get.mockResolvedValue({ data: period({ thread_id: 55 }) });
  renderAt('client');
  expect((await screen.findByRole('link', { name: /Open this period’s conversation in Messages/ })).getAttribute('href')).toBe('/messages?thread_id=55');
  expect(within(screen.getByRole('region', { name: 'Messages' })).getByTestId('who-to-call')).toBeTruthy();
});

it('sends an update as a new revision carrying the Revel PDF forward with a stable retry key', async () => {
  mocks.submit.mockRejectedValueOnce(Object.assign(new Error('Network down'), { data: {} }))
    .mockResolvedValueOnce({ data: period({ current_revision: 3 }), outcome: 'created' });
  renderAt('client');
  fireEvent.click(await screen.findByRole('button', { name: 'Send an update' }));
  expect(screen.getByText('What you send now replaces what you sent Nov 17, 12:00 PM Guam time. Files you don’t change are sent again as they were.')).toBeTruthy();
  expect(screen.getByText(/Keeping revel-2.pdf from what you sent Nov 17, 12:00 PM Guam time/)).toBeTruthy();
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await screen.findByText('Network down');
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await screen.findByText(/Tasa Bookkeeping will confirm here when they have your files\./);
  const [first, second] = mocks.submit.mock.calls.map(call => call[1] as FormData);
  expect(first.get('idempotency_key')).toBe(second.get('idempotency_key'));
  expect(second.getAll('keep_document_ids[]')).toEqual(['102']);
  expect(second.get('based_on_revision')).toBe('2');
  expect(JSON.parse(String(second.get('changes')))).toEqual([{ kind: 'paid_leave', employee_id: 5, hours: '35' }]);
  expect(second.get('revel_payroll')).toBeNull();
});

it('keeps earlier drafts readable and directs decisions to the pay run preview', async () => {
  const draft = { id: 4, revision: 1, current: true, superseded: false, posted: true, paycheck_document: doc(201, 'MHI paychecks.pdf') };
  mocks.get.mockResolvedValue({ data: period({ review_pay_period_id: 12, drafts: [draft] }) });
  renderAt('client');
  expect(await screen.findByRole('link', { name: 'Open payroll preview' })).toHaveProperty('href', 'http://localhost:3000/companies/2/pay-runs/12/overview');
  expect(screen.getByText('MHI paychecks.pdf')).toBeTruthy();
  expect(screen.queryByRole('button', { name: /Approve draft/ })).toBeNull();
});

it('lets staff confirm the exact current revision and records the page as seen', async () => {
  vi.spyOn(document, 'hasFocus').mockReturnValue(true);
  mocks.get.mockResolvedValue({ data: period({ latest_client_event_id: 41, allowed_actions: ['acknowledge', 'save_draft', 'message'] }) });
  mocks.acknowledge.mockResolvedValue({ data: period({ status: 'received', status_label: 'Received', allowed_actions: ['start_review', 'post_draft', 'save_draft', 'message'] }) });
  renderAt('staff');
  // Beside the button: telling the client doesn't use the files.
  expect(await screen.findByText('This only tells the client. Using the files in the payroll is a separate step.')).toBeTruthy();
  // Staff read the sent date, not a revision number (words.md).
  expect(screen.getByRole('heading', { name: 'What the client sent on Nov 17, 12:00 PM Guam time' })).toBeTruthy();
  expect(document.body.textContent).not.toMatch(/revision|superseded/i);
  fireEvent.click(await screen.findByRole('button', { name: 'Tell the client we have their files (sent Nov 17, 12:00 PM Guam time)' }));
  await waitFor(() => expect(mocks.acknowledge).toHaveBeenCalledWith('9', 2));
  expect(mocks.seen).toHaveBeenCalledWith('9', 41);
  expect(await screen.findByRole('button', { name: 'Start review' })).toBeTruthy();
  expect(screen.getByText('The client can see that you have their files.').closest('[role="status"]')).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Post draft for review' })).toBeNull();
});

it('holds the draft actions while a receipt confirmation is still saving', async () => {
  mocks.get.mockResolvedValue({ data: period({ allowed_actions: ['acknowledge', 'save_draft', 'message'] }) });
  let finish: (value: { data: ReturnType<typeof period> }) => void = () => {};
  mocks.acknowledge.mockReturnValue(new Promise(resolve => { finish = resolve; }));
  renderAt('staff');
  fireEvent.click(await screen.findByRole('button', { name: 'Tell the client we have their files (sent Nov 17, 12:00 PM Guam time)' }));
  expect((screen.getByRole('button', { name: 'Tell the client we have their files (sent Nov 17, 12:00 PM Guam time)' }) as HTMLButtonElement).disabled).toBe(true);
  finish({ data: period({ status: 'received', status_label: 'Received', allowed_actions: ['save_draft', 'message'] }) });
  await waitFor(() => expect(screen.queryByRole('button', { name: 'Tell the client we have their files (sent Nov 17, 12:00 PM Guam time)' })).toBeNull());
  expect(screen.queryByRole('button', { name: 'Save staff-only' })).toBeNull();
});

it('marks a period seen only once it is shown in the foreground, through the displayed update', async () => {
  const focus = vi.spyOn(document, 'hasFocus').mockReturnValue(false);
  mocks.get.mockResolvedValue({ data: period({ latest_client_event_id: 77 }) });
  renderAt('staff');
  await screen.findByRole('heading', { name: 'Payroll Nov 2 – 15, 2026' });
  expect(mocks.seen).not.toHaveBeenCalled();
  focus.mockReturnValue(true);
  window.dispatchEvent(new Event('focus'));
  await waitFor(() => expect(mocks.seen).toHaveBeenCalledWith('9', 77));
  window.dispatchEvent(new Event('focus'));
  expect(mocks.seen).toHaveBeenCalledTimes(1);
});

it('sends none independently of no structured changes and removes hidden workbook evidence', async () => {
  const withWorkbook = revision(2, true);
  withWorkbook.changes_link_url = 'https://example.test/sheet';
  withWorkbook.documents = [...withWorkbook.documents, { role: 'changes_workbook', file_name: 'changes.xlsx', file_size: 10, document: doc(150, 'changes.xlsx') }];
  mocks.get.mockResolvedValue({ data: period({ submissions: [withWorkbook] }) });
  mocks.submit.mockResolvedValue({ data: period({ current_revision: 3 }), outcome: 'created' });
  renderAt('client');
  fireEvent.click(await screen.findByRole('button', { name: 'Send an update' }));
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalled());
  const form = mocks.submit.mock.calls[0][1] as FormData;
  expect(form.get('no_changes')).toBe('true');
  expect(form.get('changes')).toBe('[]');
  expect(form.get('changes_link_url')).toBeNull();
  expect(form.getAll('keep_document_ids[]')).toEqual(['102']);
});

it('shows an employee-list failure with a retry instead of an empty picker', async () => {
  mocks.employees.mockRejectedValueOnce(new Error('offline')).mockResolvedValueOnce([{ id: 5, name: 'Sam Worker' }]);
  mocks.get.mockResolvedValue({ data: period({ submissions: [], current_revision: null, status: 'waiting_for_files', status_label: 'Waiting for files' }) });
  renderAt('client');
  fireEvent.click(await screen.findByLabelText('Yes, add what changed'));
  expect((await screen.findByRole('alert')).textContent).toContain('employee list did not load');
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
  await waitFor(() => expect(screen.queryByText(/employee list did not load/)).toBeNull());
  expect(mocks.employees).toHaveBeenCalledTimes(2);
});

it('keeps a posted draft and approval available without a Send form for clients without intake', async () => {
  mocks.mosa = false;
  const draft = { id: 4, revision: 1, current: true, superseded: false, posted: true, paycheck_document: doc(201, 'Fixed pay draft.pdf') };
  mocks.get.mockResolvedValue({ data: period({ status: 'draft_ready', status_label: 'Draft ready', submissions: [], current_revision: null, drafts: [draft], allowed_actions: ['approve', 'request_changes', 'message'] }) });
  mocks.decide.mockResolvedValue({ data: period({ status: 'approved', status_label: 'Approved', submissions: [], drafts: [draft], allowed_actions: ['message'] }) });
  renderAt('client');
  expect(await screen.findByText('Fixed pay draft.pdf')).toBeTruthy();
  expect(screen.getByText('Fixed pay draft.pdf')).toBeTruthy();
  expect(screen.queryByRole('form', { name: /Send/ })).toBeNull();
  expect(screen.queryByText(/This period opens for files/)).toBeNull();
  expect(screen.queryByRole('button', { name: 'Send an update' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Approve draft 1' })).toBeNull();
});
it('Replace opens the form under the sent files, on that file, and says the new file replaces the old one', async () => {
  renderAt('client');
  const current = await screen.findByRole('region', { name: 'What you sent on Nov 17, 12:00 PM Guam time' });
  fireEvent.click(within(current).getByRole('button', { name: 'Replace revel-2.pdf' }));
  const form = await screen.findByRole('form', { name: 'Replace revel-2.pdf' });
  // Right there: in the same "What you sent" section, not at the bottom of the page.
  expect(screen.getByRole('heading', { name: 'What you sent' }).closest('section')?.contains(form)).toBe(true);
  expect(within(form).getByText('This replaces revel-2.pdf once you send it. Choose the new file.')).toBeTruthy();
  await waitFor(() => expect(document.activeElement).toBe(within(form).getByLabelText('Revel hours report (PDF)')));
  fireEvent.click(within(form).getByRole('button', { name: 'Cancel' }));
  expect(screen.queryByRole('form', { name: 'Replace revel-2.pdf' })).toBeNull();
});

it('a second Replace keeps the file already chosen for the first, and both go in the send', async () => {
  const twoFiles = (n: number, current: boolean): SubmissionRevision => ({ ...revision(n, current), documents: [
    ...revision(n, current).documents,
    { role: 'changes_workbook' as const, file_name: `tips-${n}.xlsx`, file_size: 10, document: doc(200 + n, `tips-${n}.xlsx`) },
  ], workbook_choice: 'attach' } as SubmissionRevision);
  mocks.get.mockResolvedValue({ data: period({ submissions: [twoFiles(2, true), revision(1, false)] }) });
  mocks.submit.mockResolvedValue({ data: period({ current_revision: 3 }), outcome: 'created' });
  renderAt('client');
  const current = await screen.findByRole('region', { name: 'What you sent on Nov 17, 12:00 PM Guam time' });
  fireEvent.click(within(current).getByRole('button', { name: 'Replace revel-2.pdf' }));
  const form = await screen.findByRole('form', { name: 'Replace revel-2.pdf' });
  fireEvent.change(within(form).getByLabelText('Revel hours report (PDF)'), { target: { files: [new File(['%PDF'], 'revel-new.pdf', { type: 'application/pdf' })] } });
  fireEvent.click(within(current).getByRole('button', { name: 'Replace tips-2.xlsx' }));
  const both = await screen.findByRole('form', { name: 'Replace files' });
  expect(within(both).getByText('revel-new.pdf')).toBeTruthy();
  await waitFor(() => expect(document.activeElement).toBe(within(both).getByLabelText('Tips & loans Excel file')));
  fireEvent.change(within(both).getByLabelText('Tips & loans Excel file'), { target: { files: [new File(['workbook'], 'tips-new.xlsx')] } });
  fireEvent.click(within(both).getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  const sent = mocks.submit.mock.calls[0][1] as FormData;
  expect((sent.get('revel_payroll') as File).name).toBe('revel-new.pdf');
  expect((sent.get('changes_workbook') as File).name).toBe('tips-new.xlsx');
  expect(sent.getAll('keep_document_ids[]')).toEqual([]);
});

it('says it is waiting for the firm only while it really is', async () => {
  mocks.get.mockResolvedValue({ data: period({ client_state: 'files_received', status: 'received' }) });
  renderAt('client');
  const current = await screen.findByRole('region', { name: 'What you sent on Nov 17, 12:00 PM Guam time' });
  expect(within(current).queryByText(/Waiting for/)).toBeNull();
  expect(screen.getAllByText('Received by Tasa Bookkeeping.')).toHaveLength(1);
});

it('says it is waiting once, in the Status box, and not again on the files', async () => {
  renderAt('client');
  const status = await screen.findByRole('region', { name: 'Status' });
  expect(within(status).getByText('Sent Nov 17, 12:00 PM Guam time. Waiting for Tasa Bookkeeping to confirm they have your files.')).toBeTruthy();
  expect(screen.getAllByText(/Waiting for Tasa Bookkeeping to confirm they have your files/)).toHaveLength(1);
});

it('reads out that the new file replaces the old one on the field Replace moves to', async () => {
  renderAt('client');
  fireEvent.click(await screen.findByRole('button', { name: 'Replace revel-2.pdf' }));
  const input = within(screen.getByRole('form', { name: 'Replace revel-2.pdf' })).getByLabelText('Revel hours report (PDF)');
  await waitFor(() => expect(document.activeElement).toBe(input));
  expect(document.getElementById(input.getAttribute('aria-describedby') || '')?.textContent)
    .toBe('This replaces revel-2.pdf once you send it. Choose the new file.');
});

it('ticking Keep again takes a file back out of the replaced ones', async () => {
  const withNote = { ...revision(2, true), documents: [...revision(2, true).documents,
    { role: 'attachment' as const, file_name: 'support.txt', file_size: 10, document: doc(202, 'support.txt') }] } as SubmissionRevision;
  mocks.get.mockResolvedValue({ data: period({ submissions: [withNote, revision(1, false)] }) });
  renderAt('client');
  fireEvent.click(await screen.findByRole('button', { name: 'Replace support.txt' }));
  const form = screen.getByRole('form', { name: 'Replace support.txt' });
  fireEvent.click(within(form).getByRole('checkbox', { name: 'Keep support.txt' }));
  expect(within(form).getByRole('heading', { name: 'Send an update' })).toBeTruthy();
  expect(within(form).queryByText(/This replaces support.txt/)).toBeNull();
});

it('opens the form for someone who presses Replace the moment the page appears', async () => {
  // Runs right after the page is drawn, before React runs its effects.
  let pressed = false;
  const watcher = new MutationObserver(() => {
    const replace = screen.queryByRole('button', { name: 'Replace revel-2.pdf' });
    if (!replace || pressed) return;
    pressed = true;
    replace.click();
  });
  watcher.observe(document.body, { childList: true, subtree: true });
  renderAt('client');
  expect(await screen.findByRole('form', { name: 'Replace revel-2.pdf' })).toBeTruthy();
  watcher.disconnect();
});

it('closes an open form when the page moves to another payday', async () => {
  const NextPayday = () => { const navigate = useNavigate(); return <button type="button" onClick={() => navigate('/payroll-files/10')}>Next payday</button>; };
  mocks.get.mockImplementation((ref: string) => Promise.resolve({ data: ref === '10'
    ? period({ ref: '10', id: 10, start_date: '2026-11-16', end_date: '2026-11-29', label: 'Nov 16–29, 2026', pay_date: '2026-12-04' })
    : period() }));
  render(<MemoryRouter initialEntries={['/payroll-files/9']}><NextPayday /><Routes>
    <Route path="/payroll-files/:ref" element={<PayrollPeriodPage audience="client" />} />
  </Routes></MemoryRouter>, { wrapper: FeedbackProvider });
  fireEvent.click(await screen.findByRole('button', { name: 'Send an update' }));
  expect(screen.getByRole('form', { name: 'Send an update' })).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Next payday' }));
  expect(await screen.findByRole('heading', { name: 'Payroll Nov 16 – 29, 2026' })).toBeTruthy();
  await waitFor(() => expect(screen.queryByRole('form', { name: 'Send an update' })).toBeNull());
});

it('counts explicit skips separately from changes in the sent receipt', async () => {
  const standing = { kind: 'owner_pay' as const, standing_change_id: 1, employee_id: 5, employee_name: 'Sam Worker' };
  mocks.get.mockResolvedValue({ data: period({ standing_changes: [standing] }) });
  mocks.submit.mockResolvedValue({ data: period({ current_revision: 3, submissions: [{ ...revision(3, true), workbook_choice: 'none', no_changes: true, changes: [{ ...standing, skipped: true }] }] }), outcome: 'created' });
  renderAt('client');
  fireEvent.click(await screen.findByRole('button', { name: 'Send an update' }));
  fireEvent.click(screen.getByLabelText('No, nothing else changed'));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await screen.findByText(/Nothing else changed · 1 skipped this payday/);
});

it('orders the six staff sections and hides the single-revision picker', async () => {
  mocks.get.mockResolvedValue({ data: period({ pay_period_id: 12, submissions: [revision(2, true)], history: [{ id: 1, event: 'submit', from_status: 'waiting_for_files', to_status: 'submitted', to_status_label: 'Sent to Cornerstone', actor_name: 'Emma', actor_audience: 'client', note: null, submission_id: 2, draft_id: null, created_at: '2026-11-15T00:00:00Z' }] }) });
  renderAt('staff');
  await screen.findByRole('heading', { name: 'Status' });
  expect(screen.getAllByRole('heading', { level: 2 }).map(node => node.textContent)).toEqual([
    'Status', 'What the client sent', 'Next step', 'Payroll preview', 'Messages', 'History',
  ]);
  expect(screen.queryByLabelText('Client’s revision')).toBeNull();
});

it('names the firm the client works with and counts raises once, where they are decided', async () => {
  const withRaises = { ...revision(2, true), changes: [
    { kind: 'wage_change', label: 'Pay change', employee_name: 'Avery Sample', new_wage: '18.00' },
    { kind: 'wage_change', label: 'Pay change', employee_name: 'Blake Sample', new_wage: '19.00' },
    { kind: 'other', label: 'Something else', note: 'New address for Cam' },
  ] as SubmissionRevision['changes'] };
  mocks.get.mockResolvedValue({ data: period({ pay_period_id: 12, raises_waiting: 2, submissions: [withRaises] }) });
  renderAt('staff');
  const sent = within(await screen.findByRole('region', { name: 'What the client sent' }));
  expect(sent.getByText('2 raises:')).toBeTruthy();
  expect(sent.getByRole('link', { name: 'Next step' }).getAttribute('href')).toBe('#next-step');
  expect(sent.queryByText(/Avery Sample/)).toBeNull();
  expect(sent.getByText(/New address for Cam/)).toBeTruthy();
  expect(document.body.textContent).not.toMatch(/Cornerstone/);
});

it('warns staff, and only staff, when the linked pay run is voided or ambiguous', async () => {
  const warning = 'The linked pay run was voided. Link the replacement run before review.';
  mocks.get.mockResolvedValue({ data: period({ pay_period_link_error: warning }) });
  renderAt('staff');
  // Once, in Next step where Start would be, and Start isn't offered beside the right run.
  expect((await screen.findByRole('alert')).textContent).toBe(warning);
  expect(screen.getAllByText(warning)).toHaveLength(1);
  expect(within(screen.getByRole('region', { name: 'Next step' })).getByRole('alert').textContent).toBe(warning);
  expect(screen.queryByRole('button', { name: /^Start the/ })).toBeNull();
  cleanup();
  // With a run linked, the warning stays in the preview section.
  mocks.get.mockResolvedValue({ data: period({ pay_period_id: 12, pay_period_link_error: warning }) });
  renderAt('staff');
  expect((await screen.findByRole('alert')).textContent).toBe(warning);
  expect(within(screen.getByRole('region', { name: 'Payroll preview' })).getByRole('alert').textContent).toBe(warning);
  cleanup();
  renderAt('client');
  await screen.findByRole('heading', { name: 'Payroll Nov 2 – 15, 2026' });
  expect(screen.queryByText(warning)).toBeNull();
});

it('tells a client viewer that only managers can send files on an open period instead of showing a past opens-on date', async () => {
  mocks.viewOnly = true;
  mocks.get.mockResolvedValue({
    data: period({
      status: 'waiting_for_files',
      status_label: 'Waiting for files',
      open_for_files: true,
      opens_on: '2026-11-15',
      current_revision: null,
      submissions: [],
      allowed_actions: ['message'],
    }),
  });
  renderAt('client');
  expect(await screen.findByText('Only client managers can send payroll files.')).toBeTruthy();
  expect(screen.queryByText(/This period opens for files/)).toBeNull();
  expect(screen.queryByRole('button', { name: /Send/ })).toBeNull();
});

it('hides the submission form for a client viewer even when allowed_actions includes submit', async () => {
  mocks.viewOnly = true;
  mocks.get.mockResolvedValue({
    data: period({
      status: 'waiting_for_files',
      status_label: 'Waiting for files',
      open_for_files: true,
      opens_on: '2026-11-15',
      current_revision: null,
      submissions: [],
      allowed_actions: ['submit', 'message'],
    }),
  });
  const { container } = renderAt('client');
  expect(await screen.findByText('Only client managers can send payroll files.')).toBeTruthy();
  expect(container.querySelector('form')).toBeNull();
  expect(screen.queryByRole('button', { name: 'Send to Cornerstone' })).toBeNull();
  expect(screen.queryByRole('button', { name: /Send/ })).toBeNull();
});

it('hides the update button for a client viewer on a period with an existing revision', async () => {
  mocks.viewOnly = true;
  mocks.get.mockResolvedValue({
    data: period({
      allowed_actions: ['submit', 'message'],
    }),
  });
  const { container } = renderAt('client');
  expect(await screen.findByRole('region', { name: 'What you sent on Nov 17, 12:00 PM Guam time' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Send an update' })).toBeNull();
  expect(screen.queryByRole('button', { name: /^Replace/ })).toBeNull();
  expect(container.querySelector('form')).toBeNull();
  expect(screen.queryByRole('button', { name: /Send/ })).toBeNull();
});

it('shows the true future opens-on date plus the manager note for a viewer on an unopened period', async () => {
  mocks.viewOnly = true;
  mocks.get.mockResolvedValue({
    data: period({
      status: 'waiting_for_files',
      status_label: 'Waiting for files',
      open_for_files: false,
      opens_on: '2026-12-05',
      current_revision: null,
      submissions: [],
      allowed_actions: ['message'],
    }),
  });
  renderAt('client');
  expect(await screen.findByText('Opens for files on Dec 5, 2026. Only client managers can send payroll files.')).toBeTruthy();
});

it('shows neutral copy to a client manager when an open period is not taking files', async () => {
  mocks.viewOnly = false;
  mocks.get.mockResolvedValue({
    data: period({
      status: 'in_review',
      status_label: 'In review',
      open_for_files: true,
      opens_on: '2026-11-15',
      current_revision: null,
      submissions: [],
      allowed_actions: ['message'],
    }),
  });
  renderAt('client');
  expect(await screen.findByText("This period isn't taking files right now.")).toBeTruthy();
  expect(screen.queryByText('Only client managers can send payroll files.')).toBeNull();
});

it.each([390, 1280])('shows clients the firm schedule dates in Guam time apart from tax deposit dates at %ipx, with no upload before the period opens', async width => {
  window.innerWidth = width;
  mocks.get.mockResolvedValue({ data: period({
    status: 'waiting_for_files', status_label: 'Waiting for files', open_for_files: false, opens_on: '2026-11-15',
    current_revision: null, last_submitted_at: null, submissions: [], allowed_actions: ['message'],
    firm_schedule: { files_due_on: '2026-11-16', approval_due_on: '2026-11-18', pay_date: '2026-11-20', files_due_overridden: false, approval_due_overridden: false, warnings: [] },
  }) });
  renderAt('client');
  const section = (await screen.findByRole('heading', { name: 'Dates for this payday' })).closest('section') as HTMLElement;
  expect(within(section).getByText('Files due')).toBeTruthy();
  expect(within(section).getByText('Mon, Nov 16, 2026')).toBeTruthy();
  expect(within(section).getByText('Approve by')).toBeTruthy();
  expect(within(section).getByText('Wed, Nov 18, 2026')).toBeTruthy();
  expect(within(section).getByText('Pay date')).toBeTruthy();
  expect(within(section).getByText(/Dates are Guam time\. .*separate from IRS and Guam statutory tax deposit due dates/)).toBeTruthy();
  // One column on a phone, three side by side from the sm breakpoint.
  expect(section.querySelector('dl')?.className).toContain('sm:grid-cols-3');
  expect(screen.getByText('This period opens for files on Nov 15, 2026.')).toBeTruthy();
  // No empty boxes: nothing sent and no earlier draft, so neither section shows.
  expect(screen.queryByRole('heading', { name: 'What you sent' })).toBeNull();
  expect(screen.queryByText(/earlier uploaded drafts|No files for this period yet/i)).toBeNull();
  expect(screen.queryByRole('button', { name: /Send/ })).toBeNull();
  expect(screen.queryByLabelText(/Revel/)).toBeNull();
});

it('asks before staff leave a pay period with a message they have not sent', async () => {
  mocks.threadGet.mockResolvedValue({ data: { id: 5, company_id: 2, subject: 'Payroll', status: 'open', unread: false, created_at: '2026-11-12T00:00:00Z', updated_at: '2026-11-12T00:00:00Z', messages: [] } });
  mocks.get.mockResolvedValue({ data: period({ thread_id: 5 }) });
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  const router = createMemoryRouter([
    { path: '/companies/:companyId/payroll-submissions/:ref', element: <FeedbackProvider><PayrollPeriodPage audience="staff" /></FeedbackProvider> },
    { path: '/companies/:companyId/payroll-submissions', element: <p>Pay period files</p> },
  ], { initialEntries: ['/companies/2/payroll-submissions/9'] });
  render(<RouterProvider router={router} />);
  fireEvent.change(await screen.findByLabelText('Message'), { target: { value: 'Is the bonus on this payroll?' } });

  await router.navigate('/companies/2/payroll-submissions');
  expect(confirm).toHaveBeenCalledWith(expect.stringMatching(/not saved or sent yet/));
  expect(router.state.location.pathname).toBe('/companies/2/payroll-submissions/9');

  fireEvent.change(screen.getByLabelText('Message'), { target: { value: '' } });
  confirm.mockClear();
  await router.navigate('/companies/2/payroll-submissions');
  expect(confirm).not.toHaveBeenCalled();
  expect(router.state.location.pathname).toBe('/companies/2/payroll-submissions');
  confirm.mockRestore();
});

it('does not ask when saving moves the same pay period to its permanent address, and still asks on leaving', async () => {
  const dates = '2026-11-02_2026-11-15';
  mocks.threadGet.mockResolvedValue({ data: { id: 5, company_id: 2, subject: 'Payroll', status: 'open', unread: false, created_at: '2026-11-12T00:00:00Z', updated_at: '2026-11-12T00:00:00Z', messages: [] } });
  mocks.get.mockImplementation((ref: string) => Promise.resolve({ data: ref === dates
    ? period({ id: null, ref: dates, thread_id: 5, allowed_actions: ['acknowledge', 'message'] }) : period({ thread_id: 5 }) }));
  mocks.acknowledge.mockResolvedValue({ data: period({ thread_id: 5 }) });
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  const router = createMemoryRouter([
    { path: '/companies/:companyId/payroll-submissions/:ref', element: <FeedbackProvider><PayrollPeriodPage audience="staff" /></FeedbackProvider> },
    { path: '/companies/:companyId/payroll-submissions', element: <p>Pay period files</p> },
  ], { initialEntries: [`/companies/2/payroll-submissions/${dates}`] });
  render(<RouterProvider router={router} />);
  fireEvent.change(await screen.findByLabelText('Message'), { target: { value: 'Is the bonus on this payroll?' } });

  fireEvent.click(screen.getByRole('button', { name: /Tell the client we have their files/ }));
  await waitFor(() => expect(router.state.location.pathname).toBe('/companies/2/payroll-submissions/9'));
  expect(confirm).not.toHaveBeenCalled();
  expect(((await screen.findByLabelText('Message')) as HTMLTextAreaElement).value).toBe('Is the bonus on this payroll?');

  await router.navigate('/companies/2/payroll-submissions');
  expect(confirm).toHaveBeenCalledTimes(1);
  expect(router.state.location.pathname).toBe('/companies/2/payroll-submissions/9');
  confirm.mockRestore();
});

describe('says plainly when nothing is owed for a payday', () => {
  const NOTHING_OWED = 'You don’t owe us anything for this payday.';
  const shows = async (detail: PeriodDetail) => {
    mocks.get.mockResolvedValue({ data: detail });
    renderAt('client');
    await screen.findByRole('heading', { name: 'Status' });
    // The conversation is read after the page appears; let it answer.
    await waitFor(() => expect(mocks.get).toHaveBeenCalled());
    await new Promise(resolve => setTimeout(resolve, 0));
    return screen.queryByText(NOTHING_OWED) !== null;
  };

  it('says it once the files are sent and nothing is waiting, for a manager and a viewer', async () => {
    expect(await shows(period())).toBe(true);
    cleanup();
    mocks.viewOnly = true;
    expect(await shows(period())).toBe(true);
  });

  it('drops the send-by question once the files are in, and keeps the approve-by one until payroll is approved', async () => {
    await shows(period({ status: 'waiting_for_files', status_label: 'Waiting for files', client_state: 'waiting_for_files', current_revision: null, submissions: [] }));
    expect(screen.getByRole('heading', { name: /^Send-by/ })).toBeTruthy();
    cleanup();
    expect(await shows(period())).toBe(true);
    expect(screen.queryByRole('heading', { name: /^Send-by/ })).toBeNull();
    expect(screen.getByRole('heading', { name: 'Approve-by days' })).toBeTruthy();
    cleanup();
    // The preview is out for approval: still nothing to ask about files.
    await shows(period({ status: 'in_review', client_state: 'pending', client_payroll_status: 'pending' }));
    expect(screen.getByRole('heading', { name: 'Approve-by days' })).toBeTruthy();
    cleanup();
    await shows(period({ status: 'in_review', client_state: 'approved', client_payroll_status: 'approved' }));
    expect(screen.queryByRole('heading', { name: /by days$/ })).toBeNull();
  });

  it('says it for a paid payday', async () => {
    expect(await shows(period({ status: 'paid', status_label: 'Paid', client_state: 'committed', client_payroll_status: 'committed', current_revision: null, submissions: [], allowed_actions: ['message'] }))).toBe(true);
  });

  it('does not say it before anything is sent', async () => {
    expect(await shows(period({ status: 'waiting_for_files', status_label: 'Waiting for files', client_state: 'waiting_for_files', current_revision: null, submissions: [] }))).toBe(false);
  });

  it('does not say it while a file the firm asked for is missing', async () => {
    const request = { id: 1, thread_id: 55, title: 'Timecards', category: 'payroll_source', status: 'requested' as const, status_label: 'Requested' };
    mocks.threadGet.mockResolvedValue({ data: { id: 55, status: 'open', latest_message: { author_audience: 'client' } } });
    expect(await shows(period({ thread_id: 55, client_state: 'files_requested', file_requests: [request] as PeriodDetail['file_requests'] }))).toBe(false);
  });

  it('does not say it on a paid payday that still reads "Requested files outstanding"', async () => {
    const request = { id: 1, thread_id: 55, title: 'Timecards', category: 'payroll_source', status: 'responded' as const, status_label: 'Sent' };
    mocks.threadGet.mockResolvedValue({ data: { id: 55, status: 'open', latest_message: { author_audience: 'client' } } });
    expect(await shows(period({ thread_id: 55, status: 'in_review', status_label: 'Requested files outstanding', client_state: 'committed', client_payroll_status: 'committed',
      file_requests: [request] as PeriodDetail['file_requests'] }))).toBe(false);
  });

  it('does not say it while a payroll waits for their approval', async () => {
    expect(await shows(period({ status: 'draft_ready', client_state: 'pending', client_payroll_status: 'pending', review_pay_period_id: 40 }))).toBe(false);
  });

  it('does not say it while a question from the firm waits for an answer, and says it once they answered', async () => {
    mocks.threadGet.mockResolvedValue({ data: { id: 55, status: 'open', latest_message: { author_audience: 'staff' } } });
    expect(await shows(period({ thread_id: 55 }))).toBe(false);
    expect(mocks.threadGet).toHaveBeenCalledWith(55);
    cleanup();
    mocks.threadGet.mockResolvedValue({ data: { id: 55, status: 'open', latest_message: { author_audience: 'client' } } });
    expect(await shows(period({ thread_id: 55 }))).toBe(true);
  });

  it('does not say it when the conversation could not be read', async () => {
    mocks.threadGet.mockRejectedValue(new Error('offline'));
    expect(await shows(period({ thread_id: 55 }))).toBe(false);
  });

  it('is never shown to staff', async () => {
    renderAt('staff');
    await screen.findByRole('heading', { name: 'What the client sent' });
    expect(screen.queryByText(NOTHING_OWED)).toBeNull();
  });
});

it('holds the Replace buttons while an update sends, then moves focus to the receipt', async () => {
  let answer: (value: unknown) => void = () => {};
  mocks.submit.mockReturnValueOnce(new Promise(resolve => { answer = resolve; }));
  renderAt('client');
  fireEvent.click(await screen.findByRole('button', { name: 'Send an update' }));
  const current = screen.getByRole('region', { name: 'What you sent on Nov 17, 12:00 PM Guam time' });
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  const replace = within(current).getByRole('button', { name: 'Replace revel-2.pdf' }) as HTMLButtonElement;
  await waitFor(() => expect(replace.disabled).toBe(true));
  fireEvent.click(replace);
  // The form is as it was: no Replace started while it sends.
  expect(screen.getByRole('form', { name: 'Send an update' })).toBeTruthy();
  expect(screen.queryByText(/This replaces revel-2.pdf/)).toBeNull();
  answer({ data: period({ current_revision: 3 }), outcome: 'created' });
  const receipt = await screen.findByText(/Tasa Bookkeeping will confirm here when they have your files\./);
  await waitFor(() => expect(document.activeElement).toBe(receipt.closest('[role="status"]')));
  expect(document.activeElement).not.toBe(document.body);
});

it('moves focus to what was sent when an update changed nothing', async () => {
  mocks.submit.mockResolvedValueOnce({ data: period(), outcome: 'duplicate' });
  renderAt('client');
  fireEvent.click(await screen.findByRole('button', { name: 'Send an update' }));
  fireEvent.click(screen.getByLabelText('No tips or loans this period'));
  fireEvent.click(screen.getByRole('button', { name: 'Send update' }));
  await waitFor(() => expect(mocks.submit).toHaveBeenCalledOnce());
  await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'What you sent' })));
});

it('pressing Replace again on a file that already has a new one goes to its Remove button', async () => {
  renderAt('client');
  const current = await screen.findByRole('region', { name: 'What you sent on Nov 17, 12:00 PM Guam time' });
  fireEvent.click(within(current).getByRole('button', { name: 'Replace revel-2.pdf' }));
  const form = await screen.findByRole('form', { name: 'Replace revel-2.pdf' });
  fireEvent.change(within(form).getByLabelText('Revel hours report (PDF)'), { target: { files: [new File(['%PDF'], 'revel-new.pdf', { type: 'application/pdf' })] } });
  within(current).getByRole('button', { name: 'Replace revel-2.pdf' }).focus();
  fireEvent.click(within(current).getByRole('button', { name: 'Replace revel-2.pdf' }));
  await waitFor(() => expect(document.activeElement).toBe(within(form).getByRole('button', { name: 'Remove revel-new.pdf' })));
});

it('offers Edit on an every-payday entry only while it’s for the same person and job', async () => {
  const entry = { kind: 'extra_hours' as const, standing_change_id: 5, employee_id: 8, employee_name: 'Avery Sample', employee_wage_rate_id: 3, label: 'Avery Sample · Office' };
  const page = (now: object) => ({ data: period({ standing_changes: [{ ...entry, ...now }], submissions: [{ ...revision(2, true), changes: [...revision(2, true).changes, { ...entry, hours: '8' }] }] }) });
  const edits = async () => { await screen.findByRole('button', { name: 'Edit Vacation or time off for Sam Worker' }); return screen.getAllByRole('button', { name: /^Edit / }).length; };
  for (const [now, count] of [[{}, 2], [{ employee_id: 9, employee_name: 'Blake Sample' }, 1], [{ employee_wage_rate_id: 4 }, 1]] as const) {
    mocks.get.mockResolvedValue(page(now));
    renderAt('client');
    expect(await edits()).toBe(count);
    cleanup();
  }
});

describe('something the client said they’d send later', () => {
  const standing = { kind: 'extra_hours' as const, standing_change_id: 5, employee_id: 8, employee_name: 'Avery Sample', employee_wage_rate_id: 3, wage_rate_label: 'Office', wage_rate: '15.0', label: 'Avery Sample · Office', required: true };
  const waiting = () => period({ still_needed: [{ standing_change_id: 5, kind: 'extra_hours', employee_name: 'Avery Sample', text: 'hours for Avery Sample' }], standing_changes: [standing] });

  it('adds it on the page, sends only that answer, and reuses the key after a lost connection', async () => {
    mocks.get.mockResolvedValue({ data: waiting() });
    mocks.answerLater.mockRejectedValueOnce(new Error('Network down')).mockResolvedValueOnce({ data: period({ current_revision: 3, still_needed: [] }), outcome: 'created' });
    renderAt('client');
    expect(await screen.findByText('Still needed: hours for Avery Sample')).toBeTruthy();
    expect(screen.queryByText('You don’t owe us anything for this payday.')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Add hours for Avery Sample' }));
    const form = within(screen.getByRole('form', { name: 'Add hours for Avery Sample' }));
    expect(form.getByText('Office · $15.00/hr')).toBeTruthy();
    fireEvent.click(form.getByRole('button', { name: 'Send to Tasa Bookkeeping' }));
    expect(form.getByRole('alert').textContent).toBe('Enter hours greater than zero.');
    fireEvent.change(form.getByLabelText('Regular hours: Avery Sample · Office'), { target: { value: '8' } });
    fireEvent.click(form.getByRole('button', { name: 'Send to Tasa Bookkeeping' }));
    await waitFor(() => expect(form.getByRole('alert').textContent).toBe('Network down'));
    fireEvent.click(form.getByRole('button', { name: 'Send to Tasa Bookkeeping' }));
    await waitFor(() => expect(screen.queryByText(/Still needed/)).toBeNull());
    const [first, second] = mocks.answerLater.mock.calls.map(call => call[1]);
    expect(second).toEqual({ based_on_revision: 2, idempotency_key: first.idempotency_key,
      answer: { kind: 'extra_hours', employee_id: 8, standing_change_id: 5, employee_wage_rate_id: 3, regular_hours: '8', overtime_hours: '0', shown_rate: '15.0' } });
    expect(mocks.submit).not.toHaveBeenCalled();
    expect(document.activeElement?.textContent).toContain('Sent the hours for Avery Sample');
  });

  it('shows the new pay when a raise was approved meanwhile, and sends again with it', async () => {
    mocks.get.mockResolvedValue({ data: waiting() });
    const message = 'Avery Sample’s Office rate is now $17.00, not $15.00. Check it and send again.';
    mocks.answerLater.mockRejectedValueOnce(Object.assign(new Error('Not sent'), { data: { details: { changes: [message] } } }))
      .mockResolvedValueOnce({ data: period({ current_revision: 3, still_needed: [] }), outcome: 'created' });
    renderAt('client');
    fireEvent.click(await screen.findByRole('button', { name: 'Add hours for Avery Sample' }));
    const form = within(screen.getByRole('form', { name: 'Add hours for Avery Sample' }));
    fireEvent.change(form.getByLabelText('Regular hours: Avery Sample · Office'), { target: { value: '8' } });
    mocks.get.mockResolvedValue({ data: { ...waiting(), standing_changes: [{ ...standing, wage_rate: '17.0' }] } });
    fireEvent.click(form.getByRole('button', { name: 'Send to Tasa Bookkeeping' }));
    await waitFor(() => expect(form.getByRole('alert').textContent).toBe(message));
    expect(form.getByText('Office · $17.00/hr')).toBeTruthy();
    expect(form.getByLabelText('Regular hours: Avery Sample · Office')).toHaveProperty('value', '8');
    fireEvent.click(form.getByRole('button', { name: 'Send to Tasa Bookkeeping' }));
    await waitFor(() => expect(screen.queryByText(/Still needed/)).toBeNull());
    const calls = mocks.answerLater.mock.calls.slice(-2).map(call => call[1]);
    expect(calls.map(call => call.answer.shown_rate)).toEqual(['15.0', '17.0']);
    expect(calls[1].idempotency_key).not.toBe(calls[0].idempotency_key);
  });

  it('shows a view-only login what is needed with no button', async () => {
    mocks.viewOnly = true;
    mocks.get.mockResolvedValue({ data: waiting() });
    renderAt('client');
    expect(await screen.findByText('Still needed: hours for Avery Sample')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Add hours/ })).toBeNull();
  });

  it('points to the update when that form is open', async () => {
    mocks.get.mockResolvedValue({ data: waiting() });
    renderAt('client');
    fireEvent.click(await screen.findByRole('button', { name: 'Send an update' }));
    expect(screen.getByRole('button', { name: 'Add hours for Avery Sample' })).toHaveProperty('disabled', true);
    expect(screen.getByText('You can fill this in on the update below.')).toBeTruthy();
  });
});

describe('deductions and direct deposit staff set up by hand', () => {
  const changes = [
    { key: 'a', kind: 'direct_deposit_addition' as const, label: 'Switch to direct deposit', employee_id: 8, employee_name: 'Avery Sample', done: false },
    { key: 'b', kind: 'deduction' as const, label: 'Deduction', employee_id: 9, employee_name: 'Jordan Sample', deduction_action: 'stop' as const, description: 'Insurance', done: true, done_by: 'Sam Staff', done_at: '2026-11-17T03:00:00Z' },
  ];

  it('links each one to its part of the person’s page and ticks it done', async () => {
    mocks.get.mockResolvedValue({ data: period({ hand_changes: changes }) });
    mocks.markChange.mockResolvedValue({ data: period({ hand_changes: changes.map(change => ({ ...change, done: true, done_by: 'Sam Staff', done_at: '2026-11-17T03:00:00Z' })) }) });
    renderAt('staff');
    const list = within(await screen.findByRole('region', { name: 'Deductions and direct deposit to set up' }));
    expect(list.getByText('1 left')).toBeTruthy();
    expect(list.getByRole('link', { name: 'Open payment method for Avery Sample' }).getAttribute('href')).toBe('/companies/2/employees/8/pay-setup?return_to=%2Fcompanies%2F2%2Fpayroll-submissions%2F9#payment-method');
    expect(list.getByRole('link', { name: 'Open deductions for Jordan Sample' }).getAttribute('href')).toBe('/companies/2/employees/9/edit?return_to=%2Fcompanies%2F2%2Fpayroll-submissions%2F9#employee-pay-items');
    expect(list.getByText(/Done by Sam Staff/)).toBeTruthy();
    fireEvent.click(list.getByRole('checkbox', { name: 'Done: Avery Sample, Switch to direct deposit' }));
    await waitFor(() => expect(list.getByText('All done')).toBeTruthy());
    expect(mocks.markChange).toHaveBeenCalledWith('9', 'a', true);
  });
});
