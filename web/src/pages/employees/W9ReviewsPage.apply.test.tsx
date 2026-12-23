// @vitest-environment jsdom
import { ClerkInstanceContext } from '@clerk/shared/react';
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ContextType } from 'react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api from '@/services/api';
import type { W9ReviewDetail } from '@/services/w9-digital';
import { W9ReviewsPage } from './W9ReviewsPage';

vi.mock('@clerk/react', async (importOriginal) => ({
  ...await importOriginal<typeof import('@clerk/react')>(),
  useAuth: () => ({ getToken: vi.fn() }),
}));
vi.mock('@/services/api', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/api')>();
  return { ...actual, default: { get: vi.fn(), post: vi.fn(), postBlob: vi.fn(), getBlobWithParams: vi.fn() } };
});

type Clerk = NonNullable<ContextType<typeof ClerkInstanceContext>>['value'];
const clerk = { __internal_openReverification: vi.fn(), session: { reload: () => Promise.resolve() } } as unknown as Clerk;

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

function renderReview() {
  return render(
    <ClerkInstanceContext.Provider value={{ value: clerk }}>
      <FeedbackProvider>
        <MemoryRouter initialEntries={['/companies/7/employees/w9-reviews/31']}>
          <Routes><Route path="/companies/:companyId/employees/w9-reviews/:reviewId?" element={<W9ReviewsPage />} /></Routes>
        </MemoryRouter>
      </FeedbackProvider>
    </ClerkInstanceContext.Provider>,
  );
}

describe('W-9 review', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(cleanup);

  it('says the W-9 was applied, inline and with a toast', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: w9 });
    vi.mocked(api.post).mockResolvedValue({ data: { ...w9, status: 'applied', can_review: false } });
    const scrolled = vi.fn();
    Element.prototype.scrollIntoView = scrolled;
    renderReview();

    await userEvent.click(await screen.findByRole('button', { name: 'Apply W-9 to contractor' }));
    await waitFor(() => expect(api.post).toHaveBeenCalledWith(expect.stringContaining('/31/apply'), expect.anything(), expect.anything()));
    expect((await screen.findByTestId('w9-applied')).textContent).toBe("W-9 applied to Casey Synthetic's record.");
    // Beside where Apply was, and brought into view.
    expect(screen.queryByRole('button', { name: 'Apply W-9 to contractor' })).toBeNull();
    await waitFor(() => expect(scrolled).toHaveBeenCalledWith(expect.objectContaining({ block: 'center' })));
    await waitFor(() => expect(screen.getAllByText("W-9 applied to Casey Synthetic's record.").length).toBeGreaterThanOrEqual(2));
  });

  it('keeps the contractor profile beside a paper scan in view while scrolling', async () => {
    vi.mocked(api.get).mockResolvedValue({ data: {
      ...w9, source: 'paper_upload', signed_form_upload_id: 91,
      paper_profile: { name: 'Casey Synthetic', masked_tin: '***-**-2020', address: '1 Example Way', version: 'v1' },
    } });
    renderReview();

    const profile = await screen.findByTestId('w9-paper-profile');
    expect(profile.className).toContain('lg:sticky');
    expect(profile.className).toContain('lg:self-start');
    expect(profile.style.top).toBe('16px');
  });
});
