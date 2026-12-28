// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ClientPayrollReview } from './ClientPayrollReview';
import { clientPayPeriodsApi } from '@/services/api';
import type { PayPeriod } from '@/types';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { MemoryRouter } from 'react-router';
import type { ReactNode } from 'react';
const Wrapper = ({ children }: { children: ReactNode }) => <MemoryRouter><FeedbackProvider>{children}</FeedbackProvider></MemoryRouter>;
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: Wrapper, ...options });
vi.mock('@/services/api', () => ({ clientPayPeriodsApi: { approveReview: vi.fn(), requestChanges: vi.fn(), previewPdf: vi.fn() } }));
vi.mock('@/components/documents/PdfPreview', () => ({ PdfPreview: () => null }));
const auth = vi.hoisted(() => ({ isClientViewer: false }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => auth }));
const period = { id: 5, status: 'approved', can_decide_payroll_review: true, total_gross: 1200, total_net: 1100,
  payroll_review: { id: 11, revision: 2, status: 'pending', published_at: '2026-11-17T00:00:00Z', checksum_short: 'abc123', acknowledgement: 'I approve this exact payroll review revision for processing.' },
} as PayPeriod;
const onDone = vi.fn();
beforeEach(() => { vi.resetAllMocks(); });
afterEach(() => { cleanup(); auth.isClientViewer = false; setClerkImpersonating(false); });
it('never offers the client’s decision during Sign in as, says why, and still shows the draft', () => {
  setClerkImpersonating(true);
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  expect(screen.getByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeTruthy();
  expect(screen.getByRole('button', { name: 'View draft' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Approve this payroll' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Request changes' })).toBeNull();
});
it('hides the decision from a client viewer even when the period says decisions are open', () => {
  auth.isClientViewer = true;
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  expect(period.can_decide_payroll_review).toBe(true);
  expect(screen.queryByRole('button', { name: 'Approve this payroll' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Request changes' })).toBeNull();
  expect(screen.queryByLabelText('Note for your payroll firm (needed to request changes)')).toBeNull();
  expect(screen.queryByText(/Your access is view-only/)).toBeNull();
});
it('lets a client viewer open the preview but not approve or request changes', () => {
  auth.isClientViewer = true;
  render(<ClientPayrollReview payPeriod={{ ...period, can_decide_payroll_review: false }} companyId={3} onDone={onDone} />);
  expect(screen.getByRole('button', { name: 'View draft' })).toBeTruthy();
  expect(screen.queryByText(/Your access is view-only/)).toBeNull();
  expect(screen.queryByRole('button', { name: 'Approve this payroll' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Request changes' })).toBeNull();
});
it('requires acknowledgement for approval and binds it to the displayed revision', async () => {
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  const approve = screen.getByRole('button', { name: 'Approve this payroll' }) as HTMLButtonElement;
  expect(approve.disabled).toBe(true);
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.click(approve);
  await waitFor(() => expect(clientPayPeriodsApi.approveReview).toHaveBeenCalledWith(5, 3, { revision_id: 11, acknowledgement: period.payroll_review!.acknowledgement, notes: undefined }));
  expect(onDone).toHaveBeenCalled();
  expect((await screen.findByRole('status')).textContent).toContain('Payroll approved. Your payroll firm has your approval.');
});
it('confirms a sent change request', async () => {
  vi.mocked(clientPayPeriodsApi.requestChanges).mockResolvedValueOnce(undefined as never);
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  fireEvent.change(screen.getByLabelText('Note for your payroll firm (needed to request changes)'), { target: { value: 'Add two hours' } });
  fireEvent.click(screen.getByRole('button', { name: 'Request changes' }));
  expect((await screen.findByRole('status')).textContent).toContain('Sent. Your payroll firm is working on your change.');
});
it('requires a change note and preserves it after a failed request', async () => {
  vi.mocked(clientPayPeriodsApi.requestChanges).mockRejectedValueOnce(new Error('Connection lost'));
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  const request = screen.getByRole('button', { name: 'Request changes' }) as HTMLButtonElement;
  expect(request.disabled).toBe(true);
  const note = screen.getByLabelText('Note for your payroll firm (needed to request changes)');
  fireEvent.change(note, { target: { value: 'Add two hours' } });
  fireEvent.click(request);
  expect(await screen.findByText('Connection lost')).toBeTruthy();
  expect(note).toHaveProperty('value', 'Add two hours');
  expect(clientPayPeriodsApi.requestChanges).toHaveBeenCalledWith(5, 3, { revision_id: 11, note: 'Add two hours' });
});
it('offers the audited current preview and keeps a prior request visible in history', async () => {
  vi.mocked(clientPayPeriodsApi.previewPdf).mockResolvedValue({ blob: new Blob(), filename: 'preview.pdf' });
  render(<ClientPayrollReview payPeriod={{ ...period, payroll_review_history: [{ ...period.payroll_review!, id: 10, revision: 1, status: 'superseded', change_request_note: 'Earlier request' }] }} companyId={3} onDone={onDone} />);
  fireEvent.click(screen.getByRole('button', { name: 'View draft' }));
  await waitFor(() => expect(clientPayPeriodsApi.previewPdf).toHaveBeenCalledWith(5, 3, 11));
  expect(screen.getByText('Earlier request')).toBeTruthy();
});

it.each(['approve', 'changes', 'preview'])('reloads stale %s and asks for a fresh review while retaining the note', async action => {
  const stale = Object.assign(new Error('Revision changed'), { status: 422, data: { code: 'stale_payroll_review_revision' } });
  vi.mocked(clientPayPeriodsApi.approveReview).mockRejectedValueOnce(stale);
  vi.mocked(clientPayPeriodsApi.requestChanges).mockRejectedValueOnce(stale);
  vi.mocked(clientPayPeriodsApi.previewPdf).mockRejectedValueOnce(stale);
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  fireEvent.change(screen.getByLabelText('Note for your payroll firm (needed to request changes)'), { target: { value: 'Add two hours' } });
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.click(screen.getByRole('button', { name: action === 'approve' ? 'Approve this payroll' : action === 'changes' ? 'Request changes' : 'View draft' }));
  expect(await screen.findByText('This payroll was updated. Look over the latest draft.')).toBeTruthy();
  await waitFor(() => expect(onDone).toHaveBeenCalledOnce());
  expect(screen.getByRole('checkbox')).toHaveProperty('checked', false);
  expect(screen.getByLabelText('Note for your payroll firm (needed to request changes)')).toHaveProperty('value', 'Add two hours');
});

it('explains changed employee time in plain words without reloading or asking the client to fix it', async () => {
  const message = 'Employee time changed after this payroll was prepared. Cornerstone needs to recheck the updated time before you can approve it.';
  vi.mocked(clientPayPeriodsApi.approveReview).mockRejectedValueOnce(
    Object.assign(new Error(message), { status: 409, data: { code: 'payroll_time_changed', error: message } }),
  );
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  fireEvent.change(screen.getByLabelText('Note for your payroll firm (needed to request changes)'), { target: { value: 'Looks right' } });
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.click(screen.getByRole('button', { name: 'Approve this payroll' }));

  expect(await screen.findByText(message)).toBeTruthy();
  expect(screen.queryByText('This payroll was updated. Look over the latest draft.')).toBeNull();
  expect(screen.queryByText(/recalculate|late-correction/i)).toBeNull();
  expect(onDone).not.toHaveBeenCalled();
  expect(clientPayPeriodsApi.approveReview).toHaveBeenCalledOnce();
  expect(screen.getByRole('checkbox')).toHaveProperty('checked', false);
  expect(screen.getByLabelText('Note for your payroll firm (needed to request changes)')).toHaveProperty('value', 'Looks right');
});

it('shows no review card for an unpublished internal revision after setting-off payroll commits', () => {
  const { container } = render(<ClientPayrollReview payPeriod={{ ...period, status: 'committed', client_payroll_approval_required: false,
    payroll_review: { ...period.payroll_review!, published_at: null }, payroll_review_history: [] }} companyId={3} onDone={onDone} />);
  expect(container.textContent).toBe('');
});

it.each([422, 409])('shows an ordinary %s error without reloading or resetting acknowledgement', async status => {
  vi.mocked(clientPayPeriodsApi.approveReview).mockRejectedValueOnce(Object.assign(new Error('Select an active client portal user.'), { status, data: { code: 'invalid_approver' } }));
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.click(screen.getByRole('button', { name: 'Approve this payroll' }));
  expect(await screen.findByText('Select an active client portal user.')).toBeTruthy();
  expect(onDone).not.toHaveBeenCalled();
  expect(screen.getByRole('checkbox')).toHaveProperty('checked', true);
});
it('hides an already published review when the setting is disabled', () => {
  const { container } = render(<ClientPayrollReview payPeriod={{ ...period, client_payroll_approval_required: false }} companyId={3} onDone={onDone} />);
  expect(container.textContent).toBe('');
});

it('offers all pay stubs explicitly and preserves a failed download for retry', async () => {
  vi.mocked(clientPayPeriodsApi.previewPdf).mockRejectedValueOnce(new Error('Download failed. Try again.'));
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} />);
  fireEvent.click(screen.getByRole('button', { name: 'All pay stubs (including paper-check employees)' }));
  expect(await screen.findByText('Download failed. Try again.')).toBeTruthy();
  expect(clientPayPeriodsApi.previewPdf).toHaveBeenCalledWith(5, 3, 11, 'all_stubs');
  expect((screen.getByRole('button', { name: 'All pay stubs (including paper-check employees)' }) as HTMLButtonElement).disabled).toBe(false);
});

it('shows the published preview without decision controls when access is read-only', () => {
  render(<ClientPayrollReview payPeriod={{ ...period, can_decide_payroll_review: false }} companyId={3} onDone={onDone} />);
  expect(screen.getByRole('button', { name: 'View draft' })).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Approve this payroll' })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Request changes' })).toBeNull();
});

it('identifies an override and displays its reason in the client portal', () => {
  render(<ClientPayrollReview payPeriod={{ ...period, status: 'committed', payroll_review: {
    ...period.payroll_review!,
    status: 'approved',
    approval_method: 'cornerstone_override',
    override_reason: 'Client requested staff approval.',
  } }} companyId={3} onDone={onDone} />);
  expect(screen.getByRole('status').textContent).toContain('Approved by your payroll firm on your behalf');
  expect(screen.getByText('Client requested staff approval.')).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Approve this payroll' })).toBeNull();
});

it('shows honest approval confirmation across queued, sent, and not_sent states', () => {
  const { rerender } = render(
    <ClientPayrollReview
      payPeriod={{
        ...period,
        can_decide_payroll_review: false,
        payroll_review: { ...period.payroll_review!, status: 'approved', approved_by_name: 'Casey Manager', notification_status: 'queued', notification_queued: true },
      }}
      companyId={3}
      onDone={onDone}
    />,
  );
  expect(screen.getByRole('status').textContent).toContain('Recorded. Your payroll firm has it.');
  expect(screen.getByRole('status').textContent).not.toContain('was notified by email');

  rerender(
    <ClientPayrollReview
      payPeriod={{
        ...period,
        can_decide_payroll_review: false,
        payroll_review: { ...period.payroll_review!, status: 'approved', approved_by_name: 'Casey Manager', notification_status: 'sent', notification_queued: false },
      }}
      companyId={3}
      onDone={onDone}
    />,
  );
  expect(screen.getByRole('status').textContent).toContain('Your payroll firm was notified by email.');
  expect(screen.getByRole('status').textContent).not.toContain('being sent an email');

  rerender(
    <ClientPayrollReview
      payPeriod={{
        ...period,
        can_decide_payroll_review: false,
        payroll_review: { ...period.payroll_review!, status: 'approved', approved_by_name: 'Casey Manager', notification_status: 'not_sent', notification_queued: false },
      }}
      companyId={3}
      onDone={onDone}
    />,
  );
  expect(screen.getByRole('status').textContent).toContain('Recorded. Your payroll firm has it.');
  expect(screen.getByRole('status').textContent).not.toContain('being sent an email');
});

it('shows honest change-request confirmation across queued, sent, and not_sent states', () => {
  const { rerender } = render(
    <ClientPayrollReview
      payPeriod={{
        ...period,
        can_decide_payroll_review: false,
        payroll_review: {
          ...period.payroll_review!,
          status: 'changes_requested',
          changes_requested_by_name: 'Casey Manager',
          change_request_note: 'Fix regular hours',
          notification_status: 'queued',
          notification_queued: true,
        },
      }}
      companyId={3}
      onDone={onDone}
    />,
  );
  expect(screen.getByRole('status').textContent).toContain('Recorded. Your payroll firm has it.');

  rerender(
    <ClientPayrollReview
      payPeriod={{
        ...period,
        can_decide_payroll_review: false,
        payroll_review: {
          ...period.payroll_review!,
          status: 'changes_requested',
          changes_requested_by_name: 'Casey Manager',
          change_request_note: 'Fix regular hours',
          notification_status: 'sent',
          notification_queued: false,
        },
      }}
      companyId={3}
      onDone={onDone}
    />,
  );
  expect(screen.getByRole('status').textContent).toContain('Your payroll firm was notified by email.');

  rerender(
    <ClientPayrollReview
      payPeriod={{
        ...period,
        can_decide_payroll_review: false,
        payroll_review: {
          ...period.payroll_review!,
          status: 'changes_requested',
          changes_requested_by_name: 'Casey Manager',
          change_request_note: 'Fix regular hours',
          notification_status: 'not_sent',
          notification_queued: false,
        },
      }}
      companyId={3}
      onDone={onDone}
    />,
  );
  expect(screen.getByRole('status').textContent).toContain('Recorded. Your payroll firm has it.');
  expect(screen.getByRole('status').textContent).not.toContain('being sent an email');
});

it('says the firm is working on a requested change and never asks for files again', () => {
  render(<ClientPayrollReview payPeriod={{ ...period, can_decide_payroll_review: false, payroll_review: {
    ...period.payroll_review!, status: 'changes_requested', changes_requested_by_name: 'Casey Manager', change_request_note: 'Add two hours for Mia',
  } }} companyId={3} onDone={onDone} />);
  const status = screen.getByRole('status').textContent ?? '';
  expect(status).toContain('You asked for a change. Your payroll firm is working on it. This payroll isn’t approved yet.');
  expect(status).toContain('Add two hours for Mia');
  expect(status).toContain('You don’t need to send your files again.');
  expect(screen.queryByText(/send (updated|payroll) files/i)).toBeNull();
  expect(screen.queryByRole('button', { name: 'Approve this payroll' })).toBeNull();
});

it('offers a question next to Request changes and keeps approval open', () => {
  render(<ClientPayrollReview payPeriod={period} companyId={3} onDone={onDone} questionHref="/messages?thread_id=55" />);
  const link = screen.getByRole('link', { name: 'Send a message' });
  expect(link.getAttribute('href')).toBe('/messages?thread_id=55');
  expect(link.parentElement?.textContent).toBe('Just have a question? Send a message. You can still approve.');
  expect(screen.getByRole('button', { name: 'Approve this payroll' })).toBeTruthy();
});

it('never says revision to the client', () => {
  const { container } = render(<ClientPayrollReview payPeriod={{ ...period, payroll_review_history: [{ ...period.payroll_review!, id: 10, revision: 1, status: 'superseded' }] }} companyId={3} onDone={onDone} />);
  // The acknowledgement is the server's own wording; everything else is ours.
  expect((container.textContent ?? '').replace(period.payroll_review!.acknowledgement!, '')).not.toMatch(/revision/i);
});

it('does not promise a newer draft when staff took one back', () => {
  render(
    <ClientPayrollReview
      payPeriod={{
        ...period,
        payroll_review: undefined,
        can_decide_payroll_review: false,
        payroll_review_history: [{ ...period.payroll_review!, status: 'superseded' }],
      }}
      companyId={3}
      onDone={onDone}
    />,
  );
  expect(screen.getByText(/No longer current/)).toBeTruthy();
  expect(screen.queryByText(/newer draft/)).toBeNull();
});
