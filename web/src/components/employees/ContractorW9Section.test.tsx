// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { saveBlob } from '@/lib/save-blob';
import type { BlobDownload } from '@/services/api';
import { signedFormUploadsApi } from '@/services/signed-form-uploads';
import { sendDownloadRequest } from '@/services/step-up-download';
import { contractorW9Api, type ContractorW9Overview, type W9SubmissionSummary } from '@/services/w9-digital';
import { NO_ONBOARDING_PERMISSIONS } from '@/services/onboarding-requests';
import { ContractorW9Section } from './ContractorW9Section';

vi.mock('@/services/step-up-download', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/step-up-download')>(),
  sendDownloadRequest: vi.fn(),
}));
vi.mock('@/lib/save-blob', () => ({ saveBlob: vi.fn() }));

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

function buildOverview(overrides: Partial<ContractorW9Overview> = {}): ContractorW9Overview {
  return {
    employee_id: 1,
    w9_on_file: false,
    recipient_email_default: 'contractor.one@example.test',
    delivery_blocked: false,
    delivery_blocked_status: null,
    delivery_blocked_at: null,
    paper_uploads_enabled: false,
    can_invite: true,
    ceremony_gate_blocked: false,
    can_upload_paper: false,
    can_download_paper: false,
    paper_retention_notice: '',
    invites: [],
    submissions: [],
    ...overrides,
  };
}

it('keeps the newest overview when an earlier load answers last', async () => {
  const answers: Array<(value: { data: ContractorW9Overview }) => void> = [];
  vi.spyOn(contractorW9Api, 'get').mockImplementation(() => new Promise((resolve) => { answers.push(resolve); }));
  const { rerender } = render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);
  answers[0]({ data: buildOverview() });
  await screen.findByText('Send digital W-9 request', { selector: 'h4' });

  // The reload after sending is still waiting when a newer load starts.
  vi.spyOn(contractorW9Api, 'sendInvite').mockResolvedValue({ data: { masked_email: 'c***@example.test', delivery_status: 'sent' } as never });
  await userEvent.click(screen.getByRole('checkbox'));
  await userEvent.click(screen.getByRole('button', { name: 'Send digital W-9 request' }));
  await waitFor(() => expect(answers).toHaveLength(2));
  rerender(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="client" /></MemoryRouter>);
  await waitFor(() => expect(answers).toHaveLength(3));
  answers[2]({ data: buildOverview({ recipient_email_default: 'newest@example.test' }) });
  await waitFor(() => expect(screen.getByLabelText<HTMLInputElement>('Contractor email').value).toBe('newest@example.test'));
  answers[1]({ data: buildOverview({ recipient_email_default: 'stale@example.test' }) });
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(screen.getByLabelText<HTMLInputElement>('Contractor email').value).toBe('newest@example.test');
});

function paperScan(id: number, uploadId: number): W9SubmissionSummary {
  return {
    id,
    source: 'paper_upload',
    form_revision: '2024-03',
    received_on: '2026-12-03',
    tin_type: 'ssn',
    masked_tin: '***-**-1010',
    backup_withholding_item2_struck: false,
    applied_for: false,
    signed_form_upload_id: uploadId,
    original_filename: `scan-${uploadId}.pdf`,
    review_request_id: id + 100,
    review_status: 'pending',
    tin_follow_up_due_on: null,
    created_at: '2026-12-03T00:00:00Z',
  };
}

describe('ContractorW9Section scan downloads', () => {
  it('asks for the reason without submitting the employee form around it', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({ can_download_paper: true, submissions: [paperScan(1, 91)] }),
    });
    vi.mocked(sendDownloadRequest)
      .mockResolvedValueOnce(Response.json({ error: 'Give a reason for opening the full copy.', code: 'full_copy_reason_required' }, { status: 422 }))
      .mockResolvedValueOnce(new Response('%PDF', { headers: { 'Content-Type': 'application/pdf' } }));
    const saveEmployee = vi.fn((event: { preventDefault: () => void }) => event.preventDefault());

    render(
      <MemoryRouter>
        <form aria-label="Employee" onSubmit={saveEmployee}>
          <ContractorW9Section companyId={1} employeeId={1} audience="client" />
        </form>
      </MemoryRouter>,
    );

    await userEvent.click(await screen.findByRole('button', { name: 'Download scan' }));
    await userEvent.type(await screen.findByLabelText('Why do you need the full copy?'), 'Checking the signature{enter}');
    await userEvent.click(screen.getByRole('button', { name: 'Download full copy' }));

    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.anything(), 'scan-91.pdf'));
    expect(vi.mocked(sendDownloadRequest).mock.calls[1].slice(2)).toEqual([
      '/client/employees/1/signed_form_uploads/91/download', { method: 'POST', body: { reason: 'Checking the signature' } },
    ]);
    expect(saveEmployee).not.toHaveBeenCalled();
  });

  it('turns every scan button off while one download is running', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({ can_download_paper: true, submissions: [paperScan(1, 91), paperScan(2, 92)] }),
    });
    let finish: (value: BlobDownload) => void = () => {};
    vi.spyOn(signedFormUploadsApi, 'download').mockReturnValue(new Promise((resolve) => { finish = resolve; }));

    render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);

    const [first, second] = await screen.findAllByRole('button', { name: 'Download scan' });
    await userEvent.click(first);
    expect(screen.getByRole('button', { name: 'Downloading…' }).hasAttribute('disabled')).toBe(true);
    expect(second.hasAttribute('disabled')).toBe(true);

    finish({ blob: new Blob(['%PDF']) });
    await waitFor(() => expect(screen.getAllByRole('button', { name: 'Download scan' }).every((button) => !button.hasAttribute('disabled'))).toBe(true));
  });
});

describe('ContractorW9Section', () => {
  it('shows the plain-language review status in contractor W-9 history', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({
        recipient_email_default: null,
        can_invite: false,
        submissions: [{
          id: 1,
          source: 'contractor_esigned',
          form_revision: '2024-03',
          received_on: '2026-12-03',
          tin_type: 'applied_for',
          masked_tin: null,
          backup_withholding_item2_struck: false,
          applied_for: true,
          signed_form_upload_id: null,
          original_filename: null,
          review_request_id: 2,
          review_status: 'applied_for_pending_tin',
          tin_follow_up_due_on: '2027-02-01',
          created_at: '2026-12-03T00:00:00Z',
        }],
      }),
    });

    render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);

    expect(await screen.findByText('Applied For — TIN pending')).toBeTruthy();
  });

  it.each(['staff', 'client'] as const)(
    'shows delivered, delayed, bounced, complained, and failed invite statuses for %s users and scopes the fix-email hint to current blockers',
    async (audience) => {
      vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
        data: buildOverview({
          invites: [
            {
              id: 10,
              status: 'pending',
              masked_email: 'c***1@example.test',
              email_binding_confirmed_at: '2026-12-18T00:00:00Z',
              expires_at: '2027-01-01T00:00:00Z',
              completed_at: null,
              access_events_count: 1,
              revoke_reason: null,
              delivery_status: 'delivered',
              delivery_status_at: '2026-12-18T01:00:00Z',
              bounce_type: null,
              blocks_current_email: false,
              created_at: '2026-12-18T00:00:00Z',
            },
            {
              id: 11,
              status: 'revoked',
              masked_email: 'c***2@example.test',
              email_binding_confirmed_at: '2026-12-17T00:00:00Z',
              expires_at: '2026-12-31T00:00:00Z',
              completed_at: null,
              access_events_count: 1,
              revoke_reason: null,
              delivery_status: 'delayed',
              delivery_status_at: '2026-12-17T01:00:00Z',
              bounce_type: null,
              blocks_current_email: false,
              created_at: '2026-12-17T00:00:00Z',
            },
            {
              id: 12,
              status: 'pending',
              masked_email: 'c***3@example.test',
              email_binding_confirmed_at: '2026-12-16T00:00:00Z',
              expires_at: '2026-12-30T00:00:00Z',
              completed_at: null,
              access_events_count: 1,
              revoke_reason: null,
              delivery_status: 'bounced',
              delivery_status_at: '2026-12-16T01:00:00Z',
              bounce_type: 'Permanent',
              blocks_current_email: true,
              created_at: '2026-12-16T00:00:00Z',
            },
            {
              id: 13,
              status: 'revoked',
              masked_email: 'o***d@example.test',
              email_binding_confirmed_at: '2026-12-15T00:00:00Z',
              expires_at: '2026-12-29T00:00:00Z',
              completed_at: null,
              access_events_count: 1,
              revoke_reason: null,
              delivery_status: 'complained',
              delivery_status_at: '2026-12-15T01:00:00Z',
              bounce_type: null,
              blocks_current_email: false,
              created_at: '2026-12-15T00:00:00Z',
            },
            {
              id: 14,
              status: 'revoked',
              masked_email: 'c***5@example.test',
              email_binding_confirmed_at: '2026-12-14T00:00:00Z',
              expires_at: '2026-12-28T00:00:00Z',
              completed_at: null,
              access_events_count: 1,
              revoke_reason: null,
              delivery_status: 'failed',
              delivery_status_at: '2026-12-14T01:00:00Z',
              bounce_type: null,
              blocks_current_email: false,
              created_at: '2026-12-14T00:00:00Z',
            },
          ],
        }),
      });

      render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience={audience} /></MemoryRouter>);

      expect(await screen.findByText('Recent W-9 invites')).toBeTruthy();
      expect(screen.getByText('Email · Delivered')).toBeTruthy();
      expect(screen.getByText('Email · Delivery delayed')).toBeTruthy();
      expect(screen.getByText('Email · Bounced')).toBeTruthy();
      expect(screen.getByText('Email · Marked as spam')).toBeTruthy();
      expect(screen.getByText('Email · Send failed')).toBeTruthy();
      expect(screen.getByText(/Permanent bounce/)).toBeTruthy();
      expect(screen.getByText(/Created Dec 14, 2026/)).toBeTruthy();
      // Only the invite with blocks_current_email=true displays the profile fix hint.
      expect(screen.getAllByText('Fix email address in contractor profile to resend.')).toHaveLength(1);
    },
  );

  it('blocks sending when the current contractor email has bounced', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({
        delivery_blocked: true,
        delivery_blocked_status: 'bounced',
        delivery_blocked_at: '2026-12-18T02:00:00Z',
        can_invite: false,
        invites: [{
          id: 20,
          status: 'pending',
          masked_email: 'c***1@example.test',
          email_binding_confirmed_at: '2026-12-18T01:00:00Z',
          expires_at: '2027-01-01T01:00:00Z',
          completed_at: null,
          access_events_count: 1,
          revoke_reason: null,
          delivery_status: 'bounced',
          delivery_status_at: '2026-12-18T02:00:00Z',
          bounce_type: 'Permanent',
          blocks_current_email: true,
          created_at: '2026-12-18T01:00:00Z',
        }],
      }),
    });

    render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="client" /></MemoryRouter>);

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('A previous W-9 email to this address bounced.');
    expect((screen.getByRole('button', { name: 'Send digital W-9 request' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('checkbox') as HTMLInputElement).disabled).toBe(true);
  });

  it('blocks sending when the current contractor email was marked as spam', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({
        delivery_blocked: true,
        delivery_blocked_status: 'complained',
        delivery_blocked_at: '2026-12-18T02:00:00Z',
        can_invite: false,
        invites: [{
          id: 21,
          status: 'pending',
          masked_email: 'c***1@example.test',
          email_binding_confirmed_at: '2026-12-18T01:00:00Z',
          expires_at: '2027-01-01T01:00:00Z',
          completed_at: null,
          access_events_count: 1,
          revoke_reason: null,
          delivery_status: 'complained',
          delivery_status_at: '2026-12-18T02:00:00Z',
          bounce_type: null,
          blocks_current_email: true,
          created_at: '2026-12-18T01:00:00Z',
        }],
      }),
    });

    render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('A previous W-9 email to this address was marked as spam.');
    expect((screen.getByRole('button', { name: 'Send digital W-9 request' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it.each([
    ['bounced', 'The W-9 email to c***1@example.test bounced. Update the contractor\'s email address before resending.'],
    ['complained', 'The W-9 email to c***1@example.test was marked as spam. Update the contractor\'s email address before resending.'],
    ['failed', 'Digital W-9 request created for c***1@example.test, but the email could not be sent right now.'],
  ] as const)('shows immediate error feedback when sendInvite returns delivery_status=%s', async (deliveryStatus, expectedMessage) => {
    const user = userEvent.setup();
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({ data: buildOverview() });
    vi.spyOn(contractorW9Api, 'sendInvite').mockResolvedValue({
      data: {
        id: 30,
        status: 'pending',
        masked_email: 'c***1@example.test',
        email_binding_confirmed_at: '2026-12-18T01:00:00Z',
        expires_at: '2027-01-01T01:00:00Z',
        completed_at: null,
        access_events_count: 1,
        revoke_reason: null,
        delivery_status: deliveryStatus,
        delivery_status_at: '2026-12-18T01:00:01Z',
        bounce_type: deliveryStatus === 'bounced' ? 'Permanent' : null,
        blocks_current_email: deliveryStatus !== 'failed',
        created_at: '2026-12-18T01:00:00Z',
      },
    });

    render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);

    const checkbox = await screen.findByRole('checkbox');
    await user.click(checkbox);
    await user.click(screen.getByRole('button', { name: 'Send digital W-9 request' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain(expectedMessage);
  });

  it('still displays invite delivery status for read-only viewers without the send form', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({
        can_invite: false,
        invites: [{
          id: 22,
          status: 'pending',
          masked_email: 'c***1@example.test',
          email_binding_confirmed_at: '2026-12-18T01:00:00Z',
          expires_at: '2027-01-01T01:00:00Z',
          completed_at: null,
          access_events_count: 1,
          revoke_reason: null,
          delivery_status: 'bounced',
          delivery_status_at: '2026-12-18T02:00:00Z',
          bounce_type: 'Permanent',
          blocks_current_email: true,
          created_at: '2026-12-18T01:00:00Z',
        }],
      }),
    });

    render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="client" readOnly /></MemoryRouter>);

    expect(await screen.findByText('Email · Bounced')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Send digital W-9 request' })).toBeNull();
  });
});

it.each([
  { reason: 'recipient_reported', shown: true },
  { reason: 'reissued', shown: false },
])('tells the sender when the last link was stopped as $reason: $shown', async ({ reason, shown }) => {
  vi.spyOn(contractorW9Api, 'get').mockResolvedValue({ data: {
    employee_id: 1,
    w9_on_file: false,
    recipient_email_default: 'casey@example.test',
    paper_uploads_enabled: false,
    can_invite: true,
    ceremony_gate_blocked: false,
    can_upload_paper: false,
    can_download_paper: false,
    paper_retention_notice: '',
    invites: [{
      id: 3, status: 'revoked', masked_email: 'c***y@example.test', email_binding_confirmed_at: '2026-12-03T00:00:00Z',
      expires_at: '2026-12-10T00:00:00Z', completed_at: null, access_events_count: 2, revoke_reason: reason,
      created_at: '2026-12-03T00:00:00Z',
    }],
    submissions: [],
  } });

  render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);

  await screen.findByRole('button', { name: 'Send digital W-9 request' });
  expect(screen.queryAllByText(/reached the wrong person/)).toHaveLength(shown ? 1 : 0);
});

it('tells the page whether the upload form is on screen', async () => {
  const get = vi.spyOn(contractorW9Api, 'get').mockResolvedValue({ data: buildOverview({ paper_uploads_enabled: true, can_upload_paper: true }) });
  const onShown = vi.fn();
  const section = () => render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" onUploadFormShown={onShown} /></MemoryRouter>);
  const { unmount } = section();
  await screen.findByText('Upload signed paper W-9', { selector: 'h4' });
  await waitFor(() => expect(onShown).toHaveBeenLastCalledWith(true));
  unmount();
  expect(onShown).toHaveBeenLastCalledWith(false);

  onShown.mockClear();
  get.mockResolvedValue({ data: buildOverview({ paper_uploads_enabled: true, can_upload_paper: false }) });
  section();
  await waitFor(() => expect(screen.queryByText('Loading W-9 details…')).toBeNull());
  expect(screen.queryByText('Upload signed paper W-9', { selector: 'h4' })).toBeNull();
  expect(onShown).not.toHaveBeenCalledWith(true);
});

it('tells the page the upload form is gone when W-9 collection closes while the page stays open', async () => {
  vi.spyOn(contractorW9Api, 'get')
    .mockResolvedValueOnce({ data: buildOverview({ paper_uploads_enabled: true, can_upload_paper: true }) })
    .mockResolvedValue({ data: buildOverview({ paper_uploads_enabled: true, can_upload_paper: false }) });
  vi.spyOn(contractorW9Api, 'uploadPaper').mockResolvedValue({ data: {} } as never);
  const onShown = vi.fn();
  render(<FeedbackProvider><MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" onUploadFormShown={onShown} /></MemoryRouter></FeedbackProvider>);
  await screen.findByText('Upload signed paper W-9', { selector: 'h4' });
  await waitFor(() => expect(onShown).toHaveBeenLastCalledWith(true));

  await userEvent.upload(screen.getByLabelText(/Signed Form W-9 scan/), new File(['%PDF-1.4'], 'w9.pdf', { type: 'application/pdf' }));
  await userEvent.type(screen.getByLabelText('Date received'), '2026-12-20');
  await userEvent.click(screen.getByRole('checkbox', { name: /complete and legible/ }));
  await userEvent.click(screen.getByRole('button', { name: 'Upload signed paper W-9' }));

  await waitFor(() => expect(screen.queryByText('Upload signed paper W-9', { selector: 'h4' })).toBeNull());
  await waitFor(() => expect(onShown).toHaveBeenLastCalledWith(false));
});

it('confirms a paper W-9 upload inline and with a toast', async () => {
  vi.spyOn(contractorW9Api, 'get').mockResolvedValue({ data: buildOverview({ paper_uploads_enabled: true, can_upload_paper: true }) });
  const upload = vi.spyOn(contractorW9Api, 'uploadPaper').mockResolvedValue({ data: {} } as never);
  render(
    <FeedbackProvider>
      <MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>
    </FeedbackProvider>,
  );
  await screen.findByText('Upload signed paper W-9', { selector: 'h4' });

  await userEvent.upload(screen.getByLabelText(/Signed Form W-9 scan/), new File(['%PDF-1.4'], 'w9.pdf', { type: 'application/pdf' }));
  await userEvent.type(screen.getByLabelText('Date received'), '2026-12-20');
  await userEvent.click(screen.getByRole('checkbox', { name: /complete and legible/ }));
  await userEvent.click(screen.getByRole('button', { name: 'Upload signed paper W-9' }));

  await waitFor(() => expect(upload).toHaveBeenCalled());
  const message = 'Signed paper W-9 uploaded. It is waiting in the W-9 review queue.';
  // Once inline beside the form, once in the toast that stays in view after the reload.
  await waitFor(() => expect(screen.getAllByText(message).length).toBeGreaterThanOrEqual(2));
});

it('dates a W-9 invite on the Guam business day, not the UTC one', async () => {
  // 00:30 on Dec 22 in Guam is still Dec 21 in UTC.
  vi.spyOn(contractorW9Api, 'get').mockResolvedValue({ data: buildOverview({
    invites: [{
      id: 30, status: 'pending', masked_email: 'c***4@example.test', email_binding_confirmed_at: '2026-12-21T14:30:00Z',
      expires_at: '2027-01-04T14:30:00Z', completed_at: null, access_events_count: 0, revoke_reason: null,
      delivery_status: 'delivered', delivery_status_at: '2026-12-21T14:31:00Z', bounce_type: null, blocks_current_email: false,
      created_at: '2026-12-21T14:30:00Z',
    }],
  }) });

  render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);

  expect(await screen.findByText(/Sent Dec 22, 2026 · Expires Jan 5, 2027 · Updated Dec 22, 2026/)).toBeTruthy();
  expect(screen.queryByText(/Dec 21, 2026/)).toBeNull();
});

it('tells a demo sender where the W-9 email goes, without showing the one-time link', async () => {
  vi.spyOn(contractorW9Api, 'get').mockResolvedValue({ data: buildOverview() });
  vi.spyOn(contractorW9Api, 'sendInvite').mockResolvedValue({
    data: { masked_email: 'c***@example.test', delivery_status: 'sent', demo: true } as never,
  });
  render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);
  await screen.findByText('Send digital W-9 request', { selector: 'h4' });

  await userEvent.click(screen.getByRole('checkbox'));
  await userEvent.click(screen.getByRole('button', { name: 'Send digital W-9 request' }));

  const notice = await screen.findByText(/This is a demo company, so the email goes out only to addresses listed in Demo access/);
  expect(notice.textContent).toContain('Digital W-9 invite created for c***@example.test.');
  expect(notice.textContent).not.toMatch(/Demo link|\/w9#t=|https?:/);
});

describe('during a support session', () => {
  const REASON = 'Exit Sign in as first. Requests to employees go out under your own sign-in.';

  it('hides sending and uploading, and says why once', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({ can_invite: false, paper_uploads_enabled: true, can_upload_paper: false, read_only_reason: REASON }),
    });
    render(<MemoryRouter><FeedbackProvider><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></FeedbackProvider></MemoryRouter>);

    expect(await screen.findByText(REASON)).toBeTruthy();
    expect(screen.getAllByText(REASON)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: 'Send digital W-9 request' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Upload signed paper W-9' })).toBeNull();
    expect(screen.queryByRole('checkbox')).toBeNull();
  });

  it("doesn't point at a resend form it hides", async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({
        can_invite: false, read_only_reason: REASON,
        onboarding: {
          permissions: NO_ONBOARDING_PERMISSIONS, w9_intake: null, open_request: null, quarantined_at: '2026-12-20T00:00:00Z',
        },
      }),
    });
    render(<MemoryRouter><FeedbackProvider><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></FeedbackProvider></MemoryRouter>);

    const notice = await screen.findByTestId('w9-quarantined-notice');
    expect(notice.textContent).toContain("Fix the address in the contractor's profile.");
    expect(notice.textContent).not.toContain('resend');
  });

  it('hides nothing in a normal session', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: buildOverview({ paper_uploads_enabled: true, can_upload_paper: true, read_only_reason: null }),
    });
    render(<MemoryRouter><FeedbackProvider><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></FeedbackProvider></MemoryRouter>);

    expect(await screen.findByRole('button', { name: 'Send digital W-9 request' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Upload signed paper W-9' })).toBeTruthy();
    expect(screen.queryByText(REASON)).toBeNull();
  });
});
