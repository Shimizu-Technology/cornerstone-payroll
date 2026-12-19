// @vitest-environment jsdom
import { ClerkInstanceContext } from '@clerk/shared/react';
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ContextType, ReactNode } from 'react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { W4ReviewsPage } from './W4ReviewsPage';
import { W9ReviewsPage } from './W9ReviewsPage';
import api from '@/services/api';
import { saveBlob } from '@/lib/save-blob';
import { sendDownloadRequest } from '@/services/step-up-download';
import type { W4ReviewDetail } from '@/services/w4-reviews';
import type { W9ReviewDetail } from '@/services/w9-digital';

// Full copies and client scans go through the real Clerk step-up hook, against
// a stubbed Clerk instance (as in ResetTwoStepDialog.test.tsx).
const { getToken } = vi.hoisted(() => ({ getToken: vi.fn() }));
vi.mock('@clerk/react', async (importOriginal) => ({
  ...await importOriginal<typeof import('@clerk/react')>(),
  useAuth: () => ({ getToken }),
}));
vi.mock('@/lib/useOptionalStepUpRequest', async () => ({
  useOptionalStepUpRequest: (await import('@/lib/useStepUpRequest')).useStepUpRequest,
}));
vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return { ...actual, default: { get: vi.fn(), post: vi.fn(), postBlob: vi.fn(), getBlobWithParams: vi.fn() } };
});
vi.mock('@/services/step-up-download', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/step-up-download')>(),
  sendDownloadRequest: vi.fn(),
}));
vi.mock('@/lib/save-blob', () => ({ saveBlob: vi.fn() }));

type Clerk = NonNullable<ContextType<typeof ClerkInstanceContext>>['value'];
const openReverification = vi.fn<Clerk['__internal_openReverification']>();
const clerk = {
  __internal_openReverification: openReverification,
  session: { reload: () => Promise.resolve() },
} as unknown as Clerk;

const reverification = () => Response.json({
  clerk_error: { type: 'forbidden', reason: 'reverification-error', metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } } },
}, { status: 403 });
const reasonRequired = () => Response.json(
  { error: 'Give a reason for opening the full copy.', code: 'full_copy_reason_required' }, { status: 422 },
);
const pdf = (name: string) => new Response('%PDF', { status: 200, headers: { 'Content-Disposition': `attachment; filename="${name}"` } });

const w4 = {
  id: 41, company_name: 'Harbor Synthetic Co', employee_id: 6, employee_name: 'Robin Synthetic', received_on: '2026-12-10',
  due_on: '2026-12-31', apply_by: null, attention: false, status: 'pending', signing_mode: 'self_service', changes: [], flags: [],
  comparison: [], can_review: true, can_apply: false, apply_blocked_reason: 'Cornerstone will review this one.',
  can_download_agency_copy: true, scan_upload_ids: [91], can_download_scan: true, form_year: 2026, signed_on: '2026-12-10',
  original_location: null, rejection: null,
  timing: { default_effective_on: '2026-12-15', default_pay_date: null, targets: [], conflict: null, unavailable_reason: null },
} as unknown as W4ReviewDetail;

const w9 = {
  id: 31, employee_id: 5, employee_name: 'Casey Synthetic', company_name: 'Harbor Synthetic Co', status: 'pending',
  source: 'contractor_esigned', form_revision: '2024-03', received_on: '2026-12-10', tin_type: 'ssn', masked_tin: '***-**-2020',
  backup_withholding_item2_struck: false, applied_for: false, tin_follow_up_due_on: null, follow_up_overdue: false, flags: [],
  created_at: '2026-12-10T00:00:00Z', proposed_name: null, paper_profile: null, can_review: true, can_apply: true,
  apply_blocked_reason: null, can_download_agency_copy: true, signed_form_upload_id: null, typed_name: 'Casey Synthetic',
  signer_title: null, signed_at: null, auth_method: null, verified_at: null, payload_sha256: 'x', ceremony_digest: null,
  access_events_count: 0, reviewed_by_name: null, reviewed_at: null, applied_at: null, review_reason_code: null,
  review_reason_label: null, review_notes: null, form: null, comparison: [],
} as unknown as W9ReviewDetail;

function renderAt(path: string, element: ReactNode, route: string) {
  return render(
    <ClerkInstanceContext.Provider value={{ value: clerk }}>
      <MemoryRouter initialEntries={[path]}>
        <Routes><Route path={route} element={element} /></Routes>
      </MemoryRouter>
    </ClerkInstanceContext.Provider>,
  );
}

const tokens = () => vi.mocked(sendDownloadRequest).mock.calls.map((call) => call[0]);

describe('full copies ask for the second factor and retry', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    getToken.mockResolvedValueOnce('session-token').mockResolvedValue('verified-token');
    openReverification.mockImplementation((props) => props?.afterVerification?.({}));
  });
  afterEach(cleanup);

  it('retries a client W-4 full copy after Clerk verifies the manager', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: w4 });
    vi.mocked(sendDownloadRequest).mockResolvedValueOnce(reverification()).mockResolvedValueOnce(pdf('form-w4-full.pdf'));
    renderAt('/companies/7/employees/w4-reviews/41', <W4ReviewsPage audience="client" />, '/companies/:companyId/employees/w4-reviews/:reviewId?');

    await userEvent.click(await screen.findByRole('button', { name: 'Copy for tax agency' }));
    await userEvent.type(screen.getByLabelText('Why do you need the full copy?'), 'Tax agency asked for it');
    await userEvent.click(screen.getByRole('button', { name: 'Download full copy' }));

    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.anything(), 'form-w4-full.pdf'));
    expect(openReverification).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({ level: 'second_factor' }));
    expect(tokens()).toEqual(['session-token', 'verified-token']);
    expect(vi.mocked(sendDownloadRequest).mock.calls[1].slice(1)).toEqual([
      7, '/client/w4_reviews/41/agency_copy', { method: 'POST', body: { reason: 'Tax agency asked for it' } },
    ]);
    expect(api.postBlob).not.toHaveBeenCalled();
  });

  it('retries a client W-9 full copy after Clerk verifies the manager', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: w9 });
    vi.mocked(sendDownloadRequest).mockResolvedValueOnce(reverification()).mockResolvedValueOnce(pdf('form-w9-full.pdf'));
    renderAt('/companies/7/employees/w9-reviews/31', <W9ReviewsPage audience="client" />, '/companies/:companyId/employees/w9-reviews/:reviewId?');

    await userEvent.click(await screen.findByRole('button', { name: /Download agency \/ payer copy/ }));
    await userEvent.type(screen.getByLabelText('Why do you need the full copy?'), 'Payer copy for the 1099');
    await userEvent.click(screen.getByRole('button', { name: 'Download full copy' }));

    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.anything(), 'form-w9-full.pdf'));
    expect(tokens()).toEqual(['session-token', 'verified-token']);
    expect(vi.mocked(sendDownloadRequest).mock.calls[1].slice(1)).toEqual([
      7, '/client/w9_reviews/31/agency_copy', { method: 'POST', body: { reason: 'Payer copy for the 1099' } },
    ]);
  });

  it('asks a client manager for a reason before a signed scan, then for the second factor', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: w4 });
    vi.mocked(sendDownloadRequest)
      .mockResolvedValueOnce(reasonRequired())
      .mockResolvedValueOnce(reverification())
      .mockResolvedValueOnce(pdf('signed-w4.pdf'));
    renderAt('/companies/7/employees/w4-reviews/41', <W4ReviewsPage audience="client" />, '/companies/:companyId/employees/w4-reviews/:reviewId?');

    await userEvent.click(await screen.findByRole('button', { name: 'Download signed original' }));
    await userEvent.type(await screen.findByLabelText('Why do you need the full copy?'), 'Checking the signature');
    await userEvent.click(screen.getByRole('button', { name: 'Download full copy' }));

    await waitFor(() => expect(saveBlob).toHaveBeenCalledWith(expect.anything(), 'signed-w4.pdf'));
    const path = '/client/employees/6/signed_form_uploads/91/download';
    expect(vi.mocked(sendDownloadRequest).mock.calls.map((call) => call.slice(2))).toEqual([
      [path, { method: 'GET' }],
      [path, { method: 'GET', params: { reason: 'Checking the signature' } }],
      [path, { method: 'GET', params: { reason: 'Checking the signature' } }],
    ]);
    expect(openReverification).toHaveBeenCalledOnce();
    expect(screen.queryByLabelText('Why do you need the full copy?')).toBeNull();
  });
});
