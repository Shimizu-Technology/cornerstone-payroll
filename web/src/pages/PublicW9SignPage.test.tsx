// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { StrictMode } from 'react';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { PublicW9SignPage } from './PublicW9SignPage';
import { ApiError } from '@/services/api';
import { publicW9Api, type PublicW9Request } from '@/services/w9-digital';

vi.mock('@/services/w9-digital', async () => {
  const actual = await vi.importActual<typeof import('@/services/w9-digital')>('@/services/w9-digital');
  return {
    ...actual,
    publicW9Api: {
      exchange: vi.fn(),
      sendOtp: vi.fn(),
      verifyOtp: vi.fn(),
      notMeantForMe: vi.fn(),
      recordStep: vi.fn(),
      preview: vi.fn(),
      sign: vi.fn(),
    },
  };
});

const requestFixture: PublicW9Request = {
  company_name: 'Harbor Synthetic Co',
  demo_company: false,
  form_revision: '2024-03',
  form_label: 'Form W-9 (Rev. March 2024)',
  official_form_url: 'https://www.irs.gov/pub/irs-pdf/fw9.pdf',
  paper_alternative_notice: 'Electronic Form W-9 signing is optional. You may provide a paper Form W-9 instead.',
  ceremony: {
    id: 7,
    version: '2024-03-approved-1',
    form_revision: '2024-03',
    certification_text: 'Under penalties of perjury, I certify that:\n1. Synthetic item one; and\n2. Synthetic item two; and\n3. Synthetic item three.',
    program_notice: 'Electronic Form W-9 signing is optional.',
    digest: 'a'.repeat(64),
    status: 'approved',
  },
};

const unavailable = () => new ApiError('This link cannot be used.', 404, undefined, { code: 'link_unavailable' });

function renderPage(entry = '/w9#t=test-token-123') {
  const router = createMemoryRouter([{ path: '/w9', element: <PublicW9SignPage /> }], { initialEntries: [entry] });
  render(<StrictMode><RouterProvider router={router} /></StrictMode>);
  return router;
}

type User = ReturnType<typeof userEvent.setup>;

async function verifyEmail(user: User) {
  await user.click(await screen.findByRole('button', { name: 'Send code' }));
  await user.type(await screen.findByLabelText('6-digit verification code'), '123456');
  await user.click(screen.getByRole('button', { name: 'Verify code & continue' }));
}

async function fillAddress(user: User) {
  await user.type(await screen.findByLabelText(/Line 5 — Address/), '100 Marine Corps Dr');
  await user.type(screen.getByLabelText('Line 6 — City'), 'Tamuning');
  await user.type(screen.getByLabelText('ZIP code'), '96913');
}

describe('PublicW9SignPage', () => {
  afterEach(() => cleanup());

  beforeEach(() => {
    vi.clearAllMocks();
    vi.mocked(publicW9Api.exchange).mockReset().mockResolvedValue({ data: { state: 'ready', link_session: 'link-session-1' } });
    vi.mocked(publicW9Api.sendOtp).mockReset().mockResolvedValue({ data: { state: 'code_sent' } });
    vi.mocked(publicW9Api.notMeantForMe).mockReset().mockResolvedValue({ data: { state: 'stopped' } });
    vi.mocked(publicW9Api.verifyOtp).mockReset().mockResolvedValue({
      data: {
        session_token: 'sess-tok-1', verified_at: '2026-12-03T00:00:00Z', request: requestFixture,
        prefill: { line1_name: 'Casey Synthetic' },
      },
    });
    vi.mocked(publicW9Api.recordStep).mockResolvedValue({ data: { recorded: true } });
  });

  it('opens the link once, drops the token from the address, and says nothing about the request before the code', async () => {
    const user = userEvent.setup();
    const router = renderPage();

    await screen.findByRole('button', { name: 'Send code' });
    expect(publicW9Api.exchange).toHaveBeenCalledTimes(1);
    expect(publicW9Api.exchange).toHaveBeenCalledWith('test-token-123');
    expect(router.state.location.hash).toBe('');
    expect(router.state.historyAction).toBe('REPLACE');
    expect(publicW9Api.sendOtp).not.toHaveBeenCalled();
    expect(document.body.textContent).not.toContain('Harbor Synthetic Co');
    expect(document.body.textContent).not.toContain('Demo');
    expect(document.body.textContent).not.toContain('@');

    // Send code goes away once the code is sent; focus moves to the code field, not the page body.
    await user.click(screen.getByRole('button', { name: 'Send code' }));
    const code = await screen.findByLabelText('6-digit verification code');
    await waitFor(() => expect(document.activeElement).toBe(code));
    await user.type(code, '123456');
    await user.click(screen.getByRole('button', { name: 'Verify code & continue' }));
    expect(await screen.findByText('Harbor Synthetic Co')).toBeTruthy();
    expect(publicW9Api.verifyOtp).toHaveBeenCalledWith('link-session-1', '123456');
  });

  it('asks for the email again when the address has no token, and starts over for another link', async () => {
    const user = userEvent.setup();
    const router = renderPage('/w9');
    expect(screen.getByText('Open the link in your email again to continue.')).toBeTruthy();
    expect(publicW9Api.exchange).not.toHaveBeenCalled();

    await act(() => router.navigate('/w9#t=first-token'));
    await verifyEmail(user);
    await screen.findByText('Harbor Synthetic Co');
    await act(() => router.navigate('/w9#t=second-token'));
    await screen.findByRole('button', { name: 'Send code' });
    expect(vi.mocked(publicW9Api.exchange).mock.calls).toEqual([['first-token'], ['second-token']]);
    expect(screen.queryByText('Harbor Synthetic Co')).toBeNull();
  });

  it('stops a misdirected link only after the second step', async () => {
    const user = userEvent.setup();
    renderPage();
    await user.click(await screen.findByRole('button', { name: "This wasn't meant for me" }));
    expect(screen.getByText("Stop this link? We'll tell the sender it reached the wrong person.")).toBeTruthy();
    expect(publicW9Api.notMeantForMe).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: 'Cancel' }));
    await user.click(screen.getByRole('button', { name: "This wasn't meant for me" }));
    await user.click(screen.getByRole('button', { name: 'Confirm' }));

    expect(await screen.findByText(/This link is stopped/)).toBeTruthy();
    expect(publicW9Api.notMeantForMe).toHaveBeenCalledExactlyOnceWith('link-session-1');
    expect(screen.queryByRole('button', { name: 'Send code' })).toBeNull();
  });

  it('sends one request for a double click', async () => {
    renderPage();
    fireEvent.click(await screen.findByRole('button', { name: "This wasn't meant for me" }));
    const confirm = screen.getByRole('button', { name: 'Confirm' });
    act(() => { confirm.click(); confirm.click(); });
    expect(await screen.findByText(/This link is stopped/)).toBeTruthy();
    expect(publicW9Api.notMeantForMe).toHaveBeenCalledTimes(1);
    expect(publicW9Api.exchange).toHaveBeenCalledTimes(1);
  });

  it('opens the link again when its session lapsed, and stops when the link itself is gone', async () => {
    const user = userEvent.setup();
    renderPage();
    const send = await screen.findByRole('button', { name: 'Send code' });
    vi.mocked(publicW9Api.sendOtp).mockRejectedValueOnce(unavailable());
    vi.mocked(publicW9Api.exchange).mockResolvedValueOnce({ data: { state: 'ready', link_session: 'link-session-2' } });
    await user.click(send);
    await screen.findByLabelText('6-digit verification code');
    expect(vi.mocked(publicW9Api.sendOtp).mock.calls).toEqual([['link-session-1'], ['link-session-2']]);

    vi.mocked(publicW9Api.verifyOtp).mockRejectedValueOnce(unavailable());
    vi.mocked(publicW9Api.exchange).mockRejectedValueOnce(unavailable());
    await user.type(screen.getByLabelText('6-digit verification code'), '123456');
    await user.click(screen.getByRole('button', { name: 'Verify code & continue' }));
    expect((await screen.findByRole('alert')).textContent).toContain('This link cannot be used.');
    expect(screen.queryByLabelText('6-digit verification code')).toBeNull();
  });

  it('keeps the code field when a code was sent moments ago, and offers a retry after a network error', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW9Api.exchange).mockRejectedValueOnce(new TypeError('Failed to fetch'));
    renderPage();
    await user.click(await screen.findByRole('button', { name: 'Try again' }));
    vi.mocked(publicW9Api.sendOtp).mockRejectedValueOnce(
      new ApiError('Wait one minute before sending another code.', 429, undefined, { code: 'otp_resend_cooldown' }),
    );
    await user.click(await screen.findByRole('button', { name: 'Send code' }));
    expect(await screen.findByText('Wait one minute before sending another code.')).toBeTruthy();
    expect(screen.getByLabelText('6-digit verification code')).toBeTruthy();
  });

  it.each([
    { step: 1, label: /Line 1 — Name/, value: 'Casey Updated', next: /Continue to Address & TIN/i },
    { step: 2, label: /Line 5 — Address/, value: '200 Synthetic Ave', next: /Continue to Part II Certification/i },
  ])('reopens step $step with its edits after email verification expires', async ({ step, label, value, next }) => {
    const user = userEvent.setup();
    renderPage();
    await verifyEmail(user);
    if (step === 2) {
      await user.click(await screen.findByRole('button', { name: /Continue to Address & TIN/i }));
      await user.selectOptions(await screen.findByLabelText('TIN type'), 'applied_for');
      await fillAddress(user);
    }

    const field = await screen.findByLabelText(label);
    await user.clear(field);
    await user.type(field, value);
    vi.mocked(publicW9Api.recordStep).mockRejectedValueOnce(new ApiError('Verification expired', 401));
    await user.click(screen.getByRole('button', { name: next }));
    await user.click(await screen.findByRole('button', { name: 'Verify email again' }));
    await verifyEmail(user);

    expect(await screen.findByLabelText(label)).toHaveProperty('value', value);
    expect(screen.getByRole('button', { name: next })).toBeTruthy();
  });

  it('redirects non-U.S. persons to Form W-8 / 8233 instead of W-9 signing', async () => {
    const user = userEvent.setup();
    renderPage();

    await verifyEmail(user);

    await screen.findByText(/Step 1: Name & Federal Tax Classification/i);
    await user.click(screen.getByRole('button', { name: /Continue to Address & TIN/i }));
    await screen.findByText(/Step 2: Address & Part I Taxpayer Identification Number/i);
    await user.selectOptions(screen.getByLabelText('TIN type'), 'applied_for');
    await fillAddress(user);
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
        ceremony: requestFixture.ceremony,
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
    await verifyEmail(user);

    await screen.findByText(/Step 1: Name & Federal Tax Classification/i);
    await user.click(screen.getByRole('button', { name: /Continue to Address & TIN/i }));

    await screen.findByLabelText('TIN type');
    await user.selectOptions(screen.getByLabelText('TIN type'), 'applied_for');
    await fillAddress(user);
    await user.click(screen.getByRole('button', { name: /Continue to Part II Certification/i }));

    await user.click(screen.getByLabelText(/Yes — I am a U.S. citizen/i));
    await user.click(screen.getByLabelText(/I have been notified by the IRS that I am currently subject to backup withholding/i));
    expect(screen.getByText('Synthetic item two; and').tagName).toBe('S');
    expect(screen.getByText('Synthetic item one; and').tagName).toBe('SPAN');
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
  it('takes the signer back to the step with the field the preview refused', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW9Api.preview).mockRejectedValue(new ApiError(
      'Enter a valid Social Security Number (XXX-XX-XXXX).', 422, undefined,
      { error: 'Enter a valid Social Security Number (XXX-XX-XXXX).', details: { tin: ['Enter a valid Social Security Number (XXX-XX-XXXX).'] } },
    ));
    renderPage();
    await verifyEmail(user);

    await screen.findByText(/Step 1: Name & Federal Tax Classification/i);
    await user.click(screen.getByRole('button', { name: /Continue to Address & TIN/i }));
    await screen.findByLabelText('TIN type');
    await user.selectOptions(screen.getByLabelText('TIN type'), 'applied_for');
    await fillAddress(user);
    await user.click(screen.getByRole('button', { name: /Continue to Part II Certification/i }));
    await user.click(screen.getByLabelText(/Yes — I am a U.S. citizen/i));
    await user.click(screen.getByRole('button', { name: /Review & Sign Form W-9/i }));

    expect(await screen.findByText(/Step 2: Address & Part I Taxpayer Identification Number/i)).toBeTruthy();
    expect(screen.getByRole('alert').textContent).toContain('Enter a valid Social Security Number');
  });

  async function reachCertification(user: User) {
    renderPage();
    await verifyEmail(user);
    await screen.findByText(/Step 1: Name & Federal Tax Classification/i);
    await user.click(screen.getByRole('button', { name: /Continue to Address & TIN/i }));
    await screen.findByLabelText('TIN type');
    await user.selectOptions(screen.getByLabelText('TIN type'), 'applied_for');
    await fillAddress(user);
    await user.click(screen.getByRole('button', { name: /Continue to Part II Certification/i }));
    await user.click(screen.getByLabelText(/Yes — I am a U.S. citizen/i));
    await user.click(screen.getByRole('button', { name: /Review & Sign Form W-9/i }));
  }

  it('takes the signer back to Step 1 for a name or classification the preview refused', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW9Api.preview).mockRejectedValue(new ApiError(
      'Enter the name shown on your income tax return.', 422, undefined,
      { error: 'Enter the name shown on your income tax return.', details: { line1_name: ['Enter the name shown on your income tax return.'] } },
    ));
    await reachCertification(user);

    expect(await screen.findByText(/Step 1: Name & Federal Tax Classification/i)).toBeTruthy();
    expect(screen.getByRole('alert').textContent).toContain('Enter the name shown on your income tax return');
  });

  it.each([
    ['an expired session (401)', 401],
    ['a link that is gone (404)', 404],
  ])('stays on the certification step for %s, even with field details', async (_label, status) => {
    const user = userEvent.setup();
    vi.mocked(publicW9Api.preview).mockRejectedValue(new ApiError(
      'This link cannot be used.', status, undefined,
      { error: 'This link cannot be used.', details: { line1_name: ['ignored'], tin: ['ignored'] } },
    ));
    await reachCertification(user);

    // The error is shown, and the signer is not sent back to a form step.
    expect((await screen.findAllByText(/This link cannot be used|verification expired|verify your email again/i)).length).toBeGreaterThan(0);
    expect(screen.queryByText(/Step 1: Name & Federal Tax Classification/i)).toBeNull();
    expect(screen.queryByText(/Step 2: Address & Part I Taxpayer Identification Number/i)).toBeNull();
  });
});
