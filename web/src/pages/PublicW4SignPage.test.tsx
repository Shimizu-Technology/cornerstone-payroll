// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { StrictMode } from 'react';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { PublicW4SignPage } from './PublicW4SignPage';
import { ApiError } from '@/services/api';
import { publicW4Api } from '@/services/w4-link';
import type { W4Draft, W4DraftState } from '@/employee/w4-contracts';

vi.mock('@/services/w4-link', async () => {
  const actual = await vi.importActual<typeof import('@/services/w4-link')>('@/services/w4-link');
  return {
    ...actual,
    publicW4Api: {
      exchange: vi.fn(),
      sendOtp: vi.fn(),
      verifyOtp: vi.fn(),
      notMeantForMe: vi.fn(),
      draft: vi.fn(),
      saveStep: vi.fn(),
      confirm: vi.fn(),
      sign: vi.fn(),
    },
  };
});

const copy = {
  filing: { options: { single: 'Single or Married filing separately', married: 'Married filing jointly sample' }, caution: 'Caution sample.', tip: 'Tip sample.', skip: 'Skip sample.' },
  jobs: { intro: 'Jobs intro.', a: 'Option a.', b: 'Option b.', c: 'Option c.', end: 'End jobs.' },
  credits: { intro: 'Credits intro.', step3_children_credit: 'a', step3_other_dependents_credit: 'b', w4_dependent_credit: 'c' },
  adjustments: { w4_step4a_other_income: 'a', w4_step4b_deductions: 'b', additional_withholding: 'c' },
  exempt: 'Exempt instructions.',
  instructions: ['Instructions.'],
  privacy: ['Privacy.'],
  jobs_worksheet: { title: 'Multiple Jobs Worksheet', instructions: [], lines: [] },
  deductions_worksheet: { title: 'Deductions Worksheet', instructions: [], lines: [] },
  tables: [{ title: 'Married Filing Jointly', rows: [{ range: '$0 - 9,999', values: [0] }] }],
};

const draftState = (draft: W4Draft | null = null, ssnOnFile = true): W4DraftState => ({
  legal_name: 'Rowan Q Sample',
  ssn_on_file: ssnOnFile,
  // Before the SSN matches, the link shows only the name.
  suggested_entries: { first_name: 'Rowan', middle_initial: 'Q', last_name: 'Sample' },
  editions: [{ year: 2027, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: copy }],
  draft,
});

const entries = {
  first_name: 'Rowan', middle_initial: 'Q', last_name: 'Sample', address_line1: '1 Test Way', city: 'Hagatna', state: 'GU',
  zip: '96910', nonresident_alien: false, filing_status: 'single',
};
const review = { entries, ssn_last4: '0000', payload_sha256: 'f'.repeat(64) };
const filledDraft: W4Draft = {
  id: '41', year: 2027, entries, steps: ['identity', 'filing', 'jobs', 'credits', 'adjustments', 'exempt'], ssn_verified: true, preview: review,
};

const unavailable = () => new ApiError('This link can’t be used.', 404, undefined, { code: 'link_unavailable' });

function renderPage(entry = '/w4#t=test-token-123') {
  const router = createMemoryRouter([{ path: '/w4', element: <PublicW4SignPage /> }], { initialEntries: [entry] });
  render(<StrictMode><RouterProvider router={router} /></StrictMode>);
  return router;
}

type User = ReturnType<typeof userEvent.setup>;

async function verifyEmail(user: User) {
  await user.click(await screen.findByRole('button', { name: 'Send code' }));
  await user.type(await screen.findByLabelText('6-digit verification code'), '123456');
  await user.click(screen.getByRole('button', { name: 'Verify code & continue' }));
}

describe('PublicW4SignPage', () => {
  afterEach(() => cleanup());

  beforeEach(() => {
    vi.clearAllMocks();
    window.scrollTo = vi.fn() as unknown as typeof window.scrollTo;
    vi.mocked(publicW4Api.exchange).mockReset().mockResolvedValue({ data: { state: 'ready', link_session: 'link-session-1' } });
    vi.mocked(publicW4Api.sendOtp).mockReset().mockResolvedValue({ data: { state: 'code_sent' } });
    vi.mocked(publicW4Api.notMeantForMe).mockReset().mockResolvedValue({ data: { state: 'stopped' } });
    vi.mocked(publicW4Api.verifyOtp).mockReset().mockResolvedValue({
      data: {
        session_token: 'sess-tok-1', verified_at: '2026-12-22T00:00:00Z', session_expires_at: '2026-12-22T00:30:00Z',
        request: { company_name: 'Harbor Synthetic Co', demo_company: false, paper_alternative_notice: 'You can give Harbor Synthetic Co a signed paper Form W-4 instead.' },
      },
    });
    vi.mocked(publicW4Api.draft).mockReset().mockResolvedValue({ data: draftState() });
    vi.mocked(publicW4Api.saveStep).mockReset();
    vi.mocked(publicW4Api.confirm).mockReset();
    vi.mocked(publicW4Api.sign).mockReset();
  });

  it('takes the token out of the address and sends it only to exchange', async () => {
    const router = renderPage();
    await screen.findByRole('button', { name: 'Send code' });
    expect(router.state.location.hash).toBe('');
    expect(publicW4Api.exchange).toHaveBeenCalledTimes(1);
    expect(publicW4Api.exchange).toHaveBeenCalledWith('test-token-123');
    expect(screen.queryByText('Harbor Synthetic Co')).toBeNull();
  });

  it('shows the same message for any link that cannot be used', async () => {
    vi.mocked(publicW4Api.exchange).mockRejectedValue(unavailable());
    renderPage();
    expect((await screen.findByRole('alert')).textContent).toContain('This link can’t be used.');
    expect(screen.queryByRole('button', { name: 'Send code' })).toBeNull();
  });

  it('verifies the email, fills in the W-4, and signs it with no app login', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.saveStep)
      .mockResolvedValueOnce({ data: filledDraft })
      .mockResolvedValueOnce({ data: { ...filledDraft, steps: [...filledDraft.steps, 'review'], review } });
    vi.mocked(publicW4Api.confirm).mockResolvedValue({
      data: { review, legal_name: 'Rowan Q Sample', ceremony: { id: '3', digest: 'd'.repeat(64), text: 'Under penalties of perjury, synthetic.' } },
    });
    vi.mocked(publicW4Api.sign).mockResolvedValue({
      data: { year: 2027, received_on: '2026-12-22', expected_pay_date: '2027-01-08', apply_by_pay_date: null, due_on: '2027-01-21' },
    });
    renderPage();
    await verifyEmail(user);

    expect(await screen.findByRole('heading', { name: 'Step 1(a)–(b) · Personal information' })).toBeTruthy();
    expect(screen.getByText('Requested by')).toBeTruthy();
    expect((screen.getByLabelText('First name') as HTMLInputElement).value).toBe('Rowan');
    expect((screen.getByLabelText('Mailing address') as HTMLInputElement).value).toBe('');
    await user.type(screen.getByLabelText('Mailing address'), '1 Test Way');
    await user.type(screen.getByLabelText('City or town'), 'Hagatna');
    await user.type(screen.getByLabelText('State or territory'), 'GU');
    await user.type(screen.getByLabelText('ZIP code'), '96910');
    await user.type(screen.getByLabelText('Social Security number'), '000000000');
    await user.click(screen.getByRole('radio', { name: 'No' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));

    await waitFor(() => expect(publicW4Api.saveStep).toHaveBeenCalledTimes(1));
    const [token, body] = vi.mocked(publicW4Api.saveStep).mock.calls[0];
    expect(token).toBe('sess-tok-1');
    expect(body).toMatchObject({ step: 'identity', year: 2027, ssn: '000000000' });
    expect(body.w4_entries).not.toHaveProperty('filing_status');

    expect(await screen.findByRole('heading', { name: 'Review your W-4' })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Continue to sign' }));
    await waitFor(() => expect(publicW4Api.confirm).toHaveBeenCalledWith('sess-tok-1', { draft_id: '41', payload_sha256: review.payload_sha256 }));

    expect(await screen.findByText('Under penalties of perjury, synthetic.')).toBeTruthy();
    await user.type(screen.getByLabelText('Type your full legal name'), 'Rowan Q Sample');
    await user.click(screen.getByRole('button', { name: 'Sign W-4' }));

    expect(await screen.findByRole('heading', { name: /W-4 received on/ })).toBeTruthy();
    expect(publicW4Api.sign).toHaveBeenCalledWith('sess-tok-1', expect.objectContaining({
      draft_id: '41', typed_name: 'Rowan Q Sample', ceremony_version_id: '3', payload_sha256: review.payload_sha256,
    }));
    expect(screen.queryByLabelText('Social Security number')).toBeNull();
    expect(screen.queryByText('1 Test Way')).toBeNull();
  });

  it('asks for the email code again when the session lapses and resumes on the same page', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.draft).mockResolvedValue({ data: draftState({ ...filledDraft, steps: ['identity'] }) });
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('Verify your email again to continue.', 401, undefined, { code: 'otp_verification_required' }),
    );
    renderPage();
    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: 'Step 1(c) · Filing status' })).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: 'Single or Married filing separately' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));

    expect(await screen.findByRole('heading', { name: 'Verify your email again' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: "This wasn't meant for me" })).toBeNull();
    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: 'Step 1(c) · Filing status' })).toBeTruthy();
    expect(publicW4Api.draft).toHaveBeenCalledTimes(2);
  });

  it('reloads the saved draft when a save finds it changed, since the token is gone from the address', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.draft).mockResolvedValue({ data: draftState({ ...filledDraft, steps: ['identity'] }) });
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('Your W-4 changed in another window. Check it and continue.', 409, undefined, { code: 'w4_draft_changed' }),
    );
    renderPage();
    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: 'Step 1(c) · Filing status' })).toBeTruthy();
    expect(publicW4Api.draft).toHaveBeenCalledTimes(1);
    await user.click(screen.getByRole('radio', { name: 'Single or Married filing separately' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));

    await waitFor(() => expect(publicW4Api.draft).toHaveBeenCalledTimes(2));
    expect(publicW4Api.draft).toHaveBeenLastCalledWith('sess-tok-1');
    expect((await screen.findByRole('alert')).textContent).toContain('Your W-4 changed in another window.');
    expect(screen.getByRole('heading', { name: 'Step 1(c) · Filing status' })).toBeTruthy();
    // The reload finished inside the failed request, so the page takes input again.
    expect((screen.getByRole('button', { name: 'Continue' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('offers a retry when the draft does not load after verifying', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.draft)
      .mockRejectedValueOnce(new ApiError('Something went wrong. Try again.', 500))
      .mockResolvedValue({ data: draftState({ ...filledDraft, steps: ['identity'] }) });
    renderPage();
    await verifyEmail(user);

    expect((await screen.findByRole('alert')).textContent).toContain('Something went wrong. Try again.');
    expect(screen.queryByText('Opening your Form W-4…')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByRole('heading', { name: 'Step 1(c) · Filing status' })).toBeTruthy();
    expect(publicW4Api.draft).toHaveBeenCalledTimes(2);
  });

  it('sends a draft load that finds the session lapsed back to email verification', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.draft).mockRejectedValueOnce(
      new ApiError('Verify your email again to continue.', 401, undefined, { code: 'otp_verification_required' }),
    );
    renderPage();
    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: 'Verify your email again' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Try again' })).toBeNull();
  });

  it('keeps what was entered on the page whose save the lapsed session refused', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('Verify your email again to continue.', 401, undefined, { code: 'otp_verification_required' }),
    );
    renderPage();
    await verifyEmail(user);
    await screen.findByRole('heading', { name: 'Step 1(a)–(b) · Personal information' });
    await user.type(screen.getByLabelText('Mailing address'), '9 Kept Rd');
    await user.type(screen.getByLabelText('City or town'), 'Hagatna');
    await user.type(screen.getByLabelText('State or territory'), 'GU');
    await user.type(screen.getByLabelText('ZIP code'), '96910');
    await user.type(screen.getByLabelText('Social Security number'), '000000000');
    await user.click(screen.getByRole('radio', { name: 'No' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));

    const notice = (await screen.findByRole('alert')).textContent;
    expect(notice).toContain('What you entered on this page stays filled in');
    expect(notice).toContain('Social Security number again');
    expect(screen.queryByText(/Your answers are saved/)).toBeNull();
    await verifyEmail(user);
    await screen.findByRole('heading', { name: 'Step 1(a)–(b) · Personal information' });
    expect((screen.getByLabelText('Mailing address') as HTMLInputElement).value).toBe('9 Kept Rd');
    expect((screen.getByLabelText('ZIP code') as HTMLInputElement).value).toBe('96910');
    expect((screen.getByLabelText('Social Security number') as HTMLInputElement).value).toBe('');
  });

  it('puts back only the refused page’s answers, not older values from other pages', async () => {
    const user = userEvent.setup();
    const onJobs = { ...filledDraft, steps: ['identity', 'filing'], entries: { ...entries, w4_step2_multiple_jobs: false } } as W4Draft;
    vi.mocked(publicW4Api.draft)
      .mockResolvedValueOnce({ data: draftState(onJobs) })
      // Filing status changed in another window while the session lapsed.
      .mockResolvedValue({ data: draftState({ ...onJobs, entries: { ...onJobs.entries, filing_status: 'married' } }) });
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('Verify your email again to continue.', 401, undefined, { code: 'otp_verification_required' }),
    );
    renderPage();
    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: /Step 2/ })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    expect((await screen.findByRole('alert')).textContent).toContain('What you entered on this page stays filled in.');

    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: /Step 2/ })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Back' }));
    expect(await screen.findByRole('heading', { name: 'Step 1(c) · Filing status' })).toBeTruthy();
    expect((screen.getByRole('radio', { name: 'Married filing jointly sample' }) as HTMLInputElement).checked).toBe(true);
  });

  it('keeps no unsaved answers and says the saved ones are kept when review’s save finds the session lapsed', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.draft).mockResolvedValue({ data: draftState({ ...filledDraft, review }) });
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('Verify your email again to continue.', 401, undefined, { code: 'otp_verification_required' }),
    );
    renderPage();
    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: 'Review your W-4' })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Continue to sign' }));
    const notice = (await screen.findByRole('alert')).textContent;
    expect(notice).toContain('Your saved answers are kept.');
    expect(notice).not.toContain('stays filled in');
  });

  it('forgets unsaved answers once the link stops working', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('Verify your email again to continue.', 401, undefined, { code: 'otp_verification_required' }),
    );
    renderPage();
    await verifyEmail(user);
    await screen.findByRole('heading', { name: 'Step 1(a)–(b) · Personal information' });
    await user.type(screen.getByLabelText('Mailing address'), '9 Kept Rd');
    await user.type(screen.getByLabelText('City or town'), 'Hagatna');
    await user.type(screen.getByLabelText('State or territory'), 'GU');
    await user.type(screen.getByLabelText('ZIP code'), '96910');
    await user.type(screen.getByLabelText('Social Security number'), '000000000');
    await user.click(screen.getByRole('radio', { name: 'No' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await screen.findByRole('heading', { name: 'Verify your email again' });

    // The link is closed before they verify again: the page wipes everything.
    // (A 404 is retried once on a fresh link session.)
    vi.mocked(publicW4Api.verifyOtp).mockRejectedValueOnce(unavailable()).mockRejectedValueOnce(unavailable());
    await verifyEmail(user);
    expect((await screen.findByRole('alert')).textContent).toContain('This link can’t be used.');
    expect(screen.queryByDisplayValue('9 Kept Rd')).toBeNull();
    expect(screen.queryByLabelText('Mailing address')).toBeNull();
  });

  it('asks for the email code again when the conflict reload finds the session lapsed', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.draft)
      .mockResolvedValueOnce({ data: draftState({ ...filledDraft, steps: ['identity'] }) })
      .mockRejectedValueOnce(new ApiError('Verify your email again to continue.', 401, undefined, { code: 'otp_verification_required' }));
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('Your W-4 changed in another window. Check it and continue.', 409, undefined, { code: 'w4_draft_changed' }),
    );
    renderPage();
    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: 'Step 1(c) · Filing status' })).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: 'Single or Married filing separately' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));

    expect(await screen.findByRole('heading', { name: 'Verify your email again' })).toBeTruthy();
    expect(screen.queryByText(/changed in another window/)).toBeNull();
    // The conflict reload had nothing unsaved to keep.
    expect(screen.getByRole('alert').textContent).toContain('Your saved answers are kept.');
  });

  it('says only the saved answers are kept when the conflict reload on the identity page finds the session lapsed', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.draft)
      .mockResolvedValueOnce({ data: draftState() })
      .mockRejectedValueOnce(new ApiError('Verify your email again to continue.', 401, undefined, { code: 'otp_verification_required' }));
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('Your W-4 changed in another window. Check it and continue.', 409, undefined, { code: 'w4_draft_changed' }),
    );
    renderPage();
    await verifyEmail(user);
    await screen.findByRole('heading', { name: 'Step 1(a)–(b) · Personal information' });
    await user.type(screen.getByLabelText('Mailing address'), '9 Kept Rd');
    await user.type(screen.getByLabelText('City or town'), 'Hagatna');
    await user.type(screen.getByLabelText('State or territory'), 'GU');
    await user.type(screen.getByLabelText('ZIP code'), '96910');
    await user.type(screen.getByLabelText('Social Security number'), '000000000');
    await user.click(screen.getByRole('radio', { name: 'No' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));

    expect(await screen.findByRole('heading', { name: 'Verify your email again' })).toBeTruthy();
    // The reload replaced this page's answers, so none are kept to fill back in.
    const notice = screen.getByRole('alert').textContent;
    expect(notice).toContain('Your saved answers are kept.');
    expect(notice).not.toContain('stays filled in');
    expect(notice).not.toContain('Social Security number again');
  });

  it('points the invalid SSN field at the mismatch message', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.saveStep).mockRejectedValueOnce(
      new ApiError('That Social Security number doesn’t match your employer’s record.', 422, undefined, { code: 'w4_ssn_mismatch' }),
    );
    renderPage();
    await verifyEmail(user);
    await screen.findByRole('heading', { name: 'Step 1(a)–(b) · Personal information' });
    await user.type(screen.getByLabelText('Mailing address'), '1 Test Way');
    await user.type(screen.getByLabelText('City or town'), 'Hagatna');
    await user.type(screen.getByLabelText('State or territory'), 'GU');
    await user.type(screen.getByLabelText('ZIP code'), '96910');
    await user.type(screen.getByLabelText('Social Security number'), '000000001');
    await user.click(screen.getByRole('radio', { name: 'No' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));

    const alert = await screen.findByRole('alert');
    const ssn = screen.getByLabelText('Social Security number');
    expect(ssn.getAttribute('aria-invalid')).toBe('true');
    expect(ssn.getAttribute('aria-errormessage')).toBe(alert.id);
    expect(ssn.getAttribute('aria-describedby')?.split(' ')).toContain(alert.id);
  });

  it('sends the worker to paper when no SSN is on file', async () => {
    const user = userEvent.setup();
    vi.mocked(publicW4Api.draft).mockResolvedValue({ data: draftState(null, false) });
    renderPage();
    await verifyEmail(user);
    expect(await screen.findByRole('heading', { name: 'Give your employer a paper Form W-4' })).toBeTruthy();
    expect(screen.queryByLabelText('Social Security number')).toBeNull();
  });

  it('stops a link that reached the wrong person', async () => {
    const user = userEvent.setup();
    renderPage();
    await user.click(await screen.findByRole('button', { name: "This wasn't meant for me" }));
    await user.click(screen.getByRole('button', { name: 'Confirm' }));
    expect(await screen.findByText(/This link is stopped/)).toBeTruthy();
    expect(publicW4Api.notMeantForMe).toHaveBeenCalledWith('link-session-1');
  });
});
