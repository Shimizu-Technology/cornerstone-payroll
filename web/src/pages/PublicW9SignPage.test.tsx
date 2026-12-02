// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { PublicW9SignPage } from './PublicW9SignPage';
import { ApiError } from '@/services/api';
import { publicW9Api, type PublicW9InviteInfo } from '@/services/w9-digital';

vi.mock('@/services/w9-digital', async () => {
  const actual = await vi.importActual<typeof import('@/services/w9-digital')>('@/services/w9-digital');
  return {
    ...actual,
    publicW9Api: {
      getInvite: vi.fn(),
      sendOtp: vi.fn(),
      verifyOtp: vi.fn(),
      recordStep: vi.fn(),
      preview: vi.fn(),
      sign: vi.fn(),
    },
  };
});

const inviteFixture: PublicW9InviteInfo = {
  company_name: 'Harbor Synthetic Co',
  demo_company: false,
  masked_email: 'c***y@example.test',
  expires_at: '2026-12-10T00:00:00Z',
  otp_verified: false,
  otp_locked_out: false,
  form_revision: '2024-03',
  form_label: 'Form W-9 (Rev. March 2024)',
  official_form_url: 'https://www.irs.gov/pub/irs-pdf/fw9.pdf',
  paper_alternative_notice: 'Electronic Form W-9 signing is optional. You may provide a paper Form W-9 instead.',
  ceremony: {
    id: 7,
    version: '2024-03-approved-1',
    form_revision: '2024-03',
    certification_text: 'Under penalties of perjury, I certify that:',
    program_notice: 'Electronic Form W-9 signing is optional.',
    digest: 'a'.repeat(64),
    status: 'approved',
  },
};

const prefillFixture = {
  line1_name: 'Casey Synthetic',
  line2_business_name: null,
  line3a_tax_classification: 'individual_sole_proprietor' as const,
  line5_address: '100 Marine Corps Dr',
  line6_city: 'Tamuning',
  line6_state: 'GU',
  line6_zip: '96913',
};

function renderPage() {
  return render(
    <MemoryRouter initialEntries={['/w9#t=test-token-123']}>
      <Routes>
        <Route path="/w9" element={<PublicW9SignPage />} />
      </Routes>
    </MemoryRouter>,
  );
}

describe('PublicW9SignPage', () => {
  afterEach(() => cleanup());

  beforeEach(() => {
    vi.clearAllMocks();
    vi.mocked(publicW9Api.getInvite).mockResolvedValue({ data: inviteFixture });
    vi.mocked(publicW9Api.sendOtp).mockResolvedValue({
      data: { masked_email: 'c***y@example.test', otp_expires_at: '2026-12-03T00:10:00Z' },
    });
    vi.mocked(publicW9Api.verifyOtp).mockResolvedValue({
      data: { session_token: 'sess-tok-1', verified_at: '2026-12-03T00:00:00Z', prefill: prefillFixture },
    });
    vi.mocked(publicW9Api.recordStep).mockResolvedValue({ data: { recorded: true } });
  });

  it.each([
    { step: 1, label: /Line 1 — Name/, value: 'Casey Updated', next: /Continue to Address & TIN/i },
    { step: 2, label: /Line 5 — Address/, value: '200 Synthetic Ave', next: /Continue to Part II Certification/i },
  ])('reopens step $step with its edits after email verification expires', async ({ step, label, value, next }) => {
    const user = userEvent.setup();
    async function verifyEmail() {
      await user.click(await screen.findByRole('button', { name: 'Send 6-digit verification code' }));
      await user.type(screen.getByLabelText('6-digit verification code'), '123456');
      await user.click(screen.getByRole('button', { name: 'Verify code & continue' }));
    }

    renderPage();
    await verifyEmail();
    if (step === 2) {
      await user.click(await screen.findByRole('button', { name: /Continue to Address & TIN/i }));
      await user.selectOptions(await screen.findByLabelText('TIN type'), 'applied_for');
    }

    const field = await screen.findByLabelText(label);
    await user.clear(field);
    await user.type(field, value);
    vi.mocked(publicW9Api.recordStep).mockRejectedValueOnce(new ApiError('Verification expired', 401));
    await user.click(screen.getByRole('button', { name: next }));
    await user.click(await screen.findByRole('button', { name: 'Verify email again' }));
    await verifyEmail();

    expect(await screen.findByLabelText(label)).toHaveProperty('value', value);
    expect(screen.getByRole('button', { name: next })).toBeTruthy();
  });

  it('redirects non-U.S. persons to Form W-8 / 8233 instead of W-9 signing', async () => {
    const user = userEvent.setup();
    renderPage();

    await screen.findByText('Harbor Synthetic Co');
    await user.click(screen.getByRole('button', { name: 'Send 6-digit verification code' }));
    await user.type(screen.getByLabelText('6-digit verification code'), '123456');
    await user.click(screen.getByRole('button', { name: 'Verify code & continue' }));

    await screen.findByText(/Step 1: Name & Federal Tax Classification/i);
    await user.click(screen.getByRole('button', { name: /Continue to Address & TIN/i }));
    await screen.findByText(/Step 2: Address & Part I Taxpayer Identification Number/i);
    await user.selectOptions(screen.getByLabelText('TIN type'), 'applied_for');
    await user.click(screen.getByRole('button', { name: /Continue to Part II Certification/i }));

    await screen.findByText(/Are you a U\.S\. citizen or other U\.S\. person/i);
    expect(screen.getByLabelText(/Yes — I am a U.S. citizen/i)).toHaveProperty('checked', false);
    expect(screen.getByLabelText(/No — I am a foreign person or foreign entity/i)).toHaveProperty('checked', false);
    expect(screen.getByRole('button', { name: /Review & Sign Form W-9/i })).toHaveProperty('disabled', true);
    await user.click(screen.getByLabelText(/No — I am a foreign person or foreign entity/i));

    expect(await screen.findByText(/Do not use Form W-9 — furnish Form W-8 or Form 8233 instead/i)).toBeTruthy();
    expect(screen.getByRole('button', { name: /Review & Sign Form W-9/i })).toHaveProperty('disabled', true);
  });

  it('supports Applied For and item 2 strikeout through preview and sign without echoing full TIN', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW9Api.preview).mockResolvedValue({
      data: {
        canonical_payload: {
          form_revision: '2024-03',
          line1_name: 'Casey Synthetic',
          line2_business_name: null,
          line3a_tax_classification: 'individual_sole_proprietor',
          line3a_llc_tax_code: null,
          line3a_other_description: null,
          line3b_foreign_partners: false,
          line4_exempt_payee_code: null,
          line4_fatca_exemption_code: null,
          line5_address: '100 Marine Corps Dr',
          line6_city: 'Tamuning',
          line6_state: 'GU',
          line6_zip: '96913',
          line7_account_numbers: null,
          tin_type: 'applied_for',
          tin_last4: null,
          backup_withholding_item2_struck: true,
          us_person_certified: true,
        },
        payload_sha256: 'b'.repeat(64),
        preview_token: 'signed-preview-fixture',
        masked_tin: null,
        ceremony: inviteFixture.ceremony,
      },
    });
    vi.mocked(publicW9Api.sign).mockResolvedValue({
      data: {
        submission_id: 91,
        received_on: '2026-12-03',
        tin_type: 'applied_for',
        masked_tin: null,
        backup_withholding_item2_struck: true,
        applied_for: true,
        status: 'pending',
      },
    });

    renderPage();
    await screen.findByText('Harbor Synthetic Co');
    await user.click(screen.getByRole('button', { name: 'Send 6-digit verification code' }));
    await user.type(screen.getByLabelText('6-digit verification code'), '654321');
    await user.click(screen.getByRole('button', { name: 'Verify code & continue' }));

    await screen.findByText(/Step 1: Name & Federal Tax Classification/i);
    await user.click(screen.getByRole('button', { name: /Continue to Address & TIN/i }));

    await screen.findByLabelText('TIN type');
    await user.selectOptions(screen.getByLabelText('TIN type'), 'applied_for');
    await user.click(screen.getByRole('button', { name: /Continue to Part II Certification/i }));

    await user.click(screen.getByLabelText(/Yes — I am a U.S. citizen/i));
    await user.click(screen.getByLabelText(/I have been notified by the IRS that I am currently subject to backup withholding/i));
    await user.click(screen.getByRole('button', { name: /Review & Sign Form W-9/i }));

    await screen.findByText('Review & Sign Form W-9');
    expect(screen.getByText(/Part II item 2 crossed out \(backup withholding\)/i)).toBeTruthy();
    await user.type(screen.getByLabelText('Type your full legal name'), 'Casey Synthetic');
    await user.click(screen.getByRole('button', { name: 'Sign Form W-9' }));

    await waitFor(() => {
      expect(screen.getByText('Form W-9 received')).toBeTruthy();
    });
    expect(screen.getByText(/Applied For \(awaiting taxpayer ID\)/i)).toBeTruthy();
  });
});
