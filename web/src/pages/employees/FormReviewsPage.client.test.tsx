// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { W4ReviewsPage } from './W4ReviewsPage';
import { W9ReviewsPage } from './W9ReviewsPage';
import api from '@/services/api';
import { sendDownloadRequest } from '@/services/step-up-download';
import type { W4ReviewDetail } from '@/services/w4-reviews';
import type { W9ReviewDetail } from '@/services/w9-digital';

vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return {
    ...actual,
    default: { get: vi.fn(), post: vi.fn(), postBlob: vi.fn(), getBlobWithParams: vi.fn() },
  };
});

vi.mock('@/lib/save-blob', () => ({ saveBlob: vi.fn() }));
vi.mock('@/services/step-up-download', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/step-up-download')>(),
  sendDownloadRequest: vi.fn(),
}));

const pdf = () => new Response('%PDF', { status: 200, headers: { 'Content-Disposition': 'attachment; filename="copy.pdf"' } });

const w9: W9ReviewDetail = {
  id: 31, employee_id: 5, employee_name: 'Casey Synthetic', company_name: 'Harbor Synthetic Co', status: 'pending',
  source: 'contractor_esigned', form_revision: '2024-03', received_on: '2026-12-10', tin_type: 'ssn', masked_tin: '***-**-2020',
  backup_withholding_item2_struck: false, applied_for: false, tin_follow_up_due_on: null, follow_up_overdue: false, flags: [],
  created_at: '2026-12-10T00:00:00Z', proposed_name: null, paper_profile: null, can_review: true, can_apply: true,
  apply_blocked_reason: null, can_download_agency_copy: true, signed_form_upload_id: null, typed_name: 'Casey Synthetic',
  signer_title: null, signed_at: null, auth_method: null, verified_at: null, payload_sha256: 'x', ceremony_digest: null,
  access_events_count: 0, reviewed_by_name: null, reviewed_at: null, applied_at: null, review_reason_code: null,
  review_reason_label: null, review_notes: null, form: null, comparison: [],
};

const w4: W4ReviewDetail = {
  id: 41, company_name: 'Harbor Synthetic Co', employee_id: 6, employee_name: 'Robin Synthetic', received_on: '2026-12-10',
  due_on: '2026-12-31', apply_by: null, attention: false, status: 'pending', signing_mode: 'self_service', changes: [], flags: [],
  comparison: [], can_review: true, can_apply: false, apply_blocked_reason: 'Cornerstone will review this one.',
  can_download_agency_copy: true, scan_upload_ids: [], form_year: 2026, signed_on: '2026-12-10', original_location: null,
  rejection: null,
  timing: { default_effective_on: '2026-12-15', default_pay_date: null, targets: [{
    effective_on: '2026-12-15', pay_date: null, runs: [], recalculation_needed: false, current_election_id: null,
    needs_confirmation: false, changes: [], withholding_preview: { unavailable: 'No preview' }, late: false,
  } as unknown as W4ReviewDetail['timing']['targets'][number]], conflict: null, unavailable_reason: null },
};

function renderAt(path: string, element: React.ReactNode, route: string) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <Routes><Route path={route} element={element} /></Routes>
    </MemoryRouter>,
  );
}

describe('client manager form reviews', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(cleanup);

  it('lists W-9s from the client API', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: [w9], permissions: { review_w9: true } });
    renderAt('/companies/7/employees/w9-reviews', <W9ReviewsPage audience="client" />, '/companies/:companyId/employees/w9-reviews/:reviewId?');

    expect(await screen.findByRole('link', { name: 'Casey Synthetic' })).toBeTruthy();
    expect(vi.mocked(api.get).mock.calls[0][0]).toBe('/client/w9_reviews');
    expect(screen.getByText(/Cornerstone sees every change you apply before payroll/)).toBeTruthy();
  });

  it('asks for a tick and a reason before replacing a taxpayer ID, and sends both', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: { ...w9, tin_replacement: { current_masked_tin: '***-**-1010', proposed_masked_tin: '***-**-2020', on_file_version: 'v-on-file-1010' } } });
    vi.mocked(api.post).mockResolvedValue({ data: { ...w9, status: 'applied' } });
    renderAt('/companies/7/employees/w9-reviews/31', <W9ReviewsPage audience="client" />, '/companies/:companyId/employees/w9-reviews/:reviewId?');

    const apply = await screen.findByRole('button', { name: 'Apply W-9 to contractor' });
    expect(screen.getByText(/replaces the taxpayer ID on file \(\*\*\*-\*\*-1010\) with \*\*\*-\*\*-2020/)).toBeTruthy();
    expect((apply as HTMLButtonElement).disabled).toBe(true);

    await userEvent.click(screen.getByRole('checkbox', { name: /new taxpayer ID is right/ }));
    expect((apply as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText('Reason for the change'), 'Contractor corrected a typo');
    await userEvent.click(apply);

    await waitFor(() => expect(api.post).toHaveBeenCalled());
    expect(vi.mocked(api.post).mock.calls[0][0]).toBe('/client/w9_reviews/31/apply');
    expect(vi.mocked(api.post).mock.calls[0][1]).toMatchObject({
      tin_replacement: { confirmed: true, reason: 'Contractor corrected a typo', on_file_version: 'v-on-file-1010' },
    });
  });

  it("says when the taxpayer ID on file can't be compared right now", async () => {
    vi.mocked(api.get).mockResolvedValue({ data: { ...w9, tin_replacement: null, tin_replacement_unavailable: true } });
    renderAt('/companies/7/employees/w9-reviews/31', <W9ReviewsPage audience="client" />, '/companies/:companyId/employees/w9-reviews/:reviewId?');

    expect(await screen.findByText(/can.t compare this W-9.s taxpayer ID with the one on file right now/)).toBeTruthy();
    expect(screen.queryByRole('checkbox', { name: /new taxpayer ID is right/ })).toBeNull();
  });

  it('hides Apply on a form Cornerstone must review, and says why', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: w4 });
    renderAt('/companies/7/employees/w4-reviews/41', <W4ReviewsPage audience="client" />, '/companies/:companyId/employees/w4-reviews/:reviewId?');

    expect(await screen.findByText(/Cornerstone will review this one\. You can still open it/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /^Apply/ })).toBeNull();
    expect(screen.getByRole('button', { name: 'Treat as invalid' })).toBeTruthy();
    expect(vi.mocked(api.get).mock.calls[0][0]).toBe('/client/w4_reviews/41');
  });

  it('asks a client manager for a reason before a full copy, and sends it', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: w4 });
    vi.mocked(sendDownloadRequest).mockImplementation(() => Promise.resolve(pdf()));
    renderAt('/companies/7/employees/w4-reviews/41', <W4ReviewsPage audience="client" />, '/companies/:companyId/employees/w4-reviews/:reviewId?');

    await userEvent.click(await screen.findByRole('button', { name: 'Copy for tax agency' }));
    expect(sendDownloadRequest).not.toHaveBeenCalled();
    const submit = screen.getByRole('button', { name: 'Download full copy' });
    expect((submit as HTMLButtonElement).disabled).toBe(true);
    await userEvent.type(screen.getByLabelText('Why do you need the full copy?'), 'Tax agency asked for it');
    await userEvent.click(submit);

    await waitFor(() => expect(sendDownloadRequest).toHaveBeenCalledWith(expect.any(String), 7, '/client/w4_reviews/41/agency_copy',
      { method: 'POST', body: { reason: 'Tax agency asked for it' } }));
  });

  it('hides the signed scans when the client may not download them', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: { ...w4, scan_upload_ids: [91], can_download_scan: false } });
    renderAt('/companies/7/employees/w4-reviews/41', <W4ReviewsPage audience="client" />, '/companies/:companyId/employees/w4-reviews/:reviewId?');

    expect(await screen.findByRole('button', { name: 'View masked W-4' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Download signed original/ })).toBeNull();
    cleanup();

    vi.mocked(api.get).mockResolvedValue({ data: { ...w4, scan_upload_ids: [91], can_download_scan: true } });
    renderAt('/companies/7/employees/w4-reviews/41', <W4ReviewsPage audience="client" />, '/companies/:companyId/employees/w4-reviews/:reviewId?');
    expect(await screen.findByRole('button', { name: /Download signed original/ })).toBeTruthy();
  });

  it('keeps the staff full copy one click, through the admin API', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: { ...w4, can_apply: true, apply_blocked_reason: null } });
    vi.mocked(sendDownloadRequest).mockImplementation(() => Promise.resolve(pdf()));
    renderAt('/companies/7/employees/w4-reviews/41', <W4ReviewsPage />, '/companies/:companyId/employees/w4-reviews/:reviewId?');

    await userEvent.click(await screen.findByRole('button', { name: 'Copy for tax agency' }));
    await waitFor(() => expect(sendDownloadRequest).toHaveBeenCalledWith(expect.any(String), 7, '/admin/w4_reviews/41/agency_copy',
      { method: 'POST', body: {} }));
    expect(screen.getByRole('button', { name: /^Apply starting/ })).toBeTruthy();
  });
});
