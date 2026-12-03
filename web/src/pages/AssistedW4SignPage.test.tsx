// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { AssistedW4SignPage } from './AssistedW4SignPage';
import * as assistedService from '@/services/w4-assisted';

const sampleCopy = {
  filing: {
    options: {
      single: 'Single or Married filing separately',
      married: 'Married filing jointly or Qualifying surviving spouse',
      head_of_household: 'Head of household',
    },
    caution: 'Caution sample.',
    tip: 'Tip sample.',
    skip: 'Skip sample.',
  },
  jobs: {
    intro: 'Multiple jobs intro.',
    a: 'Option a.',
    b: 'Option b.',
    c: 'Option c.',
    end: 'End jobs.',
  },
  credits: {
    intro: 'Credits intro.',
    step3_children_credit: 'Children credit hint.',
    step3_other_dependents_credit: 'Other dependents hint.',
    w4_dependent_credit: 'Total credits hint.',
  },
  adjustments: {
    w4_step4a_other_income: 'Other income hint.',
    w4_step4b_deductions: 'Deductions hint.',
    additional_withholding: 'Extra withholding hint.',
  },
  exempt: 'Exempt instructions.',
  instructions: ['Official instructions paragraph.'],
  privacy: ['Privacy notice paragraph.'],
  jobs_worksheet: { title: 'Multiple Jobs Worksheet', instructions: [], lines: [] },
  deductions_worksheet: { title: 'Deductions Worksheet', instructions: [], lines: [] },
  tables: [{ title: 'Married Filing Jointly', rows: [{ range: '$0 - 9,999', values: [0] }] }],
};

const sampleRedeemed: assistedService.AssistedW4RedeemedSession = {
  session_token: 'rotated_session_token_xyz',
  company_name: 'Demo Island Co',
  legal_name: 'Ana M. Danon Cruz',
  ssn_on_file: true,
  facilitator_name: 'Facilitator Admin',
  assisted_id_type: 'guam_driver_license',
  assisted_id_type_label: "Guam Driver's License",
  identity_note: "Identity verified in person by Facilitator Admin using Guam Driver's License.",
  assisted_notice: 'You are completing and signing this form yourself in person. Nobody else may enter your withholding choices or sign for you.',
  form_year: 2026,
  edition: { year: 2026, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: sampleCopy },
  suggested_entries: {
    first_name: 'Ana',
    middle_initial: 'M',
    last_name: 'Danon Cruz',
    address_line1: '101 Sample St',
    city: 'Agana',
    state: 'GU',
    zip: '96910',
  },
  idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
  expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
};

const grant = 'synthetic_launch_handle'.padEnd(43, '0');

function putHandoffOnRoute() {
  window.history.replaceState(null, '', assistedService.assistedW4HandoffPath(grant));
}

describe('AssistedW4SignPage', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    window.history.replaceState(null, '', '/assisted-w4');
    localStorage.clear();
    sessionStorage.clear();
  });

  afterEach(() => {
    cleanup();
    window.history.replaceState(null, '', '/assisted-w4');
  });

  it('lands on clean signed-out screen when reloaded with no in-memory launch grant', async () => {
    render(
      <MemoryRouter initialEntries={['/assisted-w4']}>
        <AssistedW4SignPage />
      </MemoryRouter>,
    );

    expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
    expect(screen.getByText(/This device is signed out/i)).toBeTruthy();
  });

  it('reads the launch handle only on the assisted route and immediately removes the fragment', () => {
    window.history.replaceState(null, '', `/login#handoff=${grant}`);
    expect(assistedService.takePendingLaunchGrant()).toBeNull();

    window.history.replaceState(null, '', `/assisted-w4/#handoff=${grant}`);
    expect(assistedService.takePendingLaunchGrant()).toBe(grant);
    expect(window.location.pathname).toBe('/assisted-w4');
    expect(window.location.hash).toBe('');
    expect(window.history.state).toBeNull();
    expect(assistedService.takePendingLaunchGrant()).toBeNull();

    window.history.replaceState(null, '', '/assisted-w4#handoff=malformed');
    expect(assistedService.takePendingLaunchGrant()).toBeNull();
    expect(window.location.hash).toBe('');
  });

  it('aborts the grant and never opens employee screens if manager sign-out cannot be verified', async () => {
    putHandoffOnRoute();
    vi.spyOn(assistedService, 'verifyManagerSignedOut').mockResolvedValue(false);
    const abortSpy = vi.spyOn(assistedService.w4AssistedApi, 'abortGrant').mockResolvedValue(undefined);
    const redeemSpy = vi.spyOn(assistedService.w4AssistedApi, 'redeemGrant');

    render(
      <MemoryRouter initialEntries={['/assisted-w4']}>
        <AssistedW4SignPage />
      </MemoryRouter>,
    );

    await waitFor(() => expect(abortSpy).toHaveBeenCalledWith(grant, 'signout_failed'));
    expect(redeemSpy).not.toHaveBeenCalled();
    expect(await screen.findByText(/Manager sign-out could not be confirmed/i)).toBeTruthy();
  });

  it('enforces strict §2.1 Sign screen order, zero storage residue, autocomplete=off, and plain receipt', async () => {
    putHandoffOnRoute();
    vi.spyOn(assistedService, 'verifyManagerSignedOut').mockResolvedValue(true);
    vi.spyOn(assistedService.w4AssistedApi, 'redeemGrant').mockResolvedValue(sampleRedeemed);
    const ackSpy = vi.spyOn(assistedService.w4AssistedApi, 'acknowledgeSession').mockResolvedValue({
      acknowledged_at: new Date().toISOString(),
      idle_expires_at: sampleRedeemed.idle_expires_at,
      expires_at: sampleRedeemed.expires_at,
    });

    const stepResponses: Record<string, assistedService.AssistedW4StepResult> = {
      identity: {
        step: 'identity',
        year: 2026,
        entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, exempt_intent: false },
        steps: ['identity'],
        ssn_verified: true,
        ssn_last4: '4040',
        idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
        expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
      },
      filing: {
        step: 'filing',
        year: 2026,
        entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, exempt_intent: false, filing_status: 'married' },
        steps: ['identity', 'filing'],
        ssn_verified: true,
        ssn_last4: '4040',
        idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
        expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
      },
      jobs: {
        step: 'jobs',
        year: 2026,
        entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, exempt_intent: false, filing_status: 'married', w4_step2_multiple_jobs: false },
        steps: ['identity', 'filing', 'jobs'],
        ssn_verified: true,
        ssn_last4: '4040',
        idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
        expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
      },
      credits: {
        step: 'credits',
        year: 2026,
        entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, exempt_intent: false, filing_status: 'married', w4_step2_multiple_jobs: false },
        steps: ['identity', 'filing', 'jobs', 'credits'],
        ssn_verified: true,
        ssn_last4: '4040',
        idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
        expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
      },
      adjustments: {
        step: 'adjustments',
        year: 2026,
        entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, exempt_intent: false, filing_status: 'married', w4_step2_multiple_jobs: false, additional_withholding: '25.00' },
        steps: ['identity', 'filing', 'jobs', 'credits', 'adjustments'],
        ssn_verified: true,
        ssn_last4: '4040',
        idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
        expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
      },
      exempt: {
        step: 'exempt',
        year: 2026,
        entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, exempt_intent: false, filing_status: 'married', w4_step2_multiple_jobs: false, additional_withholding: '25.00', withholding_exempt: false },
        steps: ['identity', 'filing', 'jobs', 'credits', 'adjustments', 'exempt'],
        ssn_verified: true,
        ssn_last4: '4040',
        idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
        expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
      },
      review: {
        step: 'review',
        year: 2026,
        entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, exempt_intent: false, filing_status: 'married', w4_step2_multiple_jobs: false, additional_withholding: '25.00', withholding_exempt: false },
        steps: ['identity', 'filing', 'jobs', 'credits', 'adjustments', 'exempt', 'review'],
        ssn_verified: true,
        ssn_last4: '4040',
        idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
        expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
        review: {
          entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, filing_status: 'married', w4_step2_multiple_jobs: false, additional_withholding: '25.00', withholding_exempt: false },
          ssn_last4: '4040',
          payload_sha256: 'a'.repeat(64),
        },
        ceremony: {
          id: '42',
          digest: 'b'.repeat(64),
          text: 'Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete.\n\nType your full legal name below to sign.',
        },
        legal_name: 'Ana M. Danon Cruz',
        identity_note: sampleRedeemed.identity_note,
        assisted_notice: sampleRedeemed.assisted_notice,
      },
    };

    vi.spyOn(assistedService.w4AssistedApi, 'saveStep').mockImplementation(async (_token, payload) => stepResponses[payload.step]);
    vi.spyOn(assistedService.w4AssistedApi, 'sign').mockResolvedValue({
      received_on: '2026-12-03',
      facilitator_name: 'Facilitator Admin',
      expected_pay_date: '2026-12-15',
      apply_by_pay_date: '2026-12-31',
      due_on: '2027-01-02',
    });

    const { container } = render(
      <MemoryRouter initialEntries={['/assisted-w4']}>
        <AssistedW4SignPage />
      </MemoryRouter>,
    );

    // Step 1: Identity
    await screen.findByRole('heading', { name: /Step 1\(a\)–\(b\)/i });
    expect(ackSpy).toHaveBeenCalledWith('rotated_session_token_xyz', expect.any(AbortSignal));
    const ssnInput = screen.getByLabelText('Social Security number');
    expect(ssnInput.getAttribute('autocomplete')).toBe('off');
    fireEvent.change(ssnInput, { target: { value: '900-43-4040' } });
    fireEvent.click(screen.getByLabelText('No'));
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    // Filing -> Jobs -> Credits -> Adjustments -> Exempt -> Review
    await screen.findByRole('heading', { name: /Step 1\(c\)/i });
    fireEvent.click(screen.getByLabelText(/Married filing jointly/i));
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await screen.findByRole('heading', { name: /Step 2/i });
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await screen.findByRole('heading', { name: /Step 3/i });
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await screen.findByRole('heading', { name: /Step 4/i });
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await screen.findByRole('heading', { name: /Exempt from withholding/i });
    fireEvent.click(screen.getByLabelText('No'));
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await screen.findByRole('heading', { name: /Review your W-4/i });
    fireEvent.click(screen.getByRole('button', { name: 'Continue to sign' }));

    // Sign screen: assert STRICT §2.1 DOM order:
    // 1. Identity verification note & assisted general copy ABOVE selections
    // 2. W-4 selections
    // 3. Verbatim jurat immediately below selections
    // 4. Typed legal name immediately below jurat as final entry
    await screen.findByRole('heading', { name: 'Sign your W-4' });
    const noticeEl = screen.getByTestId('assisted-w4-identity-notice');
    const selectionsEl = screen.getByTestId('assisted-w4-selections');
    const juratEl = screen.getByTestId('assisted-w4-jurat');
    const signatureEl = screen.getByTestId('assisted-w4-signature-entry');

    expect(noticeEl.compareDocumentPosition(selectionsEl) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(selectionsEl.compareDocumentPosition(juratEl) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(juratEl.compareDocumentPosition(signatureEl) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();

    const typedNameInput = screen.getByLabelText('Type your full legal name');
    expect(typedNameInput.getAttribute('autocomplete')).toBe('off');
    fireEvent.change(typedNameInput, { target: { value: 'Ana M. Danon Cruz' } });
    fireEvent.click(screen.getByRole('button', { name: 'Sign W-4' }));

    // Plain receipt: contains date + facilitator name, ZERO SSN / dollar amounts / PDF download link.
    await screen.findByRole('heading', { name: 'W-4 received' });
    const receiptText = container.textContent ?? '';
    expect(receiptText).toContain('Facilitator Admin');
    expect(receiptText).not.toContain('4040');
    expect(receiptText).not.toContain('$25.00');
    expect(receiptText).not.toContain('Download');

    // Finish & close transitions to clean signed-out screen.
    fireEvent.click(screen.getByRole('button', { name: /Finish & close/i }));
    expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
    expect(localStorage.length).toBe(0);
    expect(sessionStorage.length).toBe(0);
  });

  it('automatically blanks employee inputs and revokes the session when the idle deadline elapses', async () => {
    putHandoffOnRoute();
    vi.spyOn(assistedService, 'verifyManagerSignedOut').mockResolvedValue(true);
    const soon = new Date(Date.now() + 80).toISOString();
    const later = new Date(Date.now() + 60_000).toISOString();
    vi.spyOn(assistedService.w4AssistedApi, 'redeemGrant').mockResolvedValue({
      ...sampleRedeemed,
      idle_expires_at: soon,
      expires_at: later,
    });
    vi.spyOn(assistedService.w4AssistedApi, 'acknowledgeSession').mockResolvedValue({
      acknowledged_at: new Date().toISOString(),
      idle_expires_at: soon,
      expires_at: later,
    });
    const cancelSpy = vi.spyOn(assistedService.w4AssistedApi, 'cancelSession').mockResolvedValue(undefined);

    render(
      <MemoryRouter initialEntries={['/assisted-w4']}>
        <AssistedW4SignPage />
      </MemoryRouter>,
    );

    await screen.findByRole('heading', { name: /Step 1\(a\)–\(b\)/i });
    const ssnInput = screen.getByLabelText('Social Security number');
    fireEvent.change(ssnInput, { target: { value: '900-43-4040' } });

    expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
    expect(screen.queryByLabelText('Social Security number')).toBeNull();
    expect(cancelSpy).toHaveBeenCalledWith('rotated_session_token_xyz', { keepalive: true });
  });

  it('aborts in-flight step requests and ignores late responses after pagehide', async () => {
    putHandoffOnRoute();
    vi.spyOn(assistedService, 'verifyManagerSignedOut').mockResolvedValue(true);
    const farFuture = new Date(Date.now() + 15 * 60_000).toISOString();
    vi.spyOn(assistedService.w4AssistedApi, 'redeemGrant').mockResolvedValue({
      ...sampleRedeemed,
      idle_expires_at: farFuture,
      expires_at: farFuture,
    });
    vi.spyOn(assistedService.w4AssistedApi, 'acknowledgeSession').mockResolvedValue({
      acknowledged_at: new Date().toISOString(),
      idle_expires_at: farFuture,
      expires_at: farFuture,
    });
    const cancelSpy = vi.spyOn(assistedService.w4AssistedApi, 'cancelSession').mockResolvedValue(undefined);

    let capturedSignal: AbortSignal | undefined;
    let resolveStep!: (value: assistedService.AssistedW4StepResult) => void;
    vi.spyOn(assistedService.w4AssistedApi, 'saveStep').mockImplementation((_token, _payload, signal) => {
      capturedSignal = signal;
      return new Promise<assistedService.AssistedW4StepResult>((resolve) => {
        resolveStep = resolve;
      });
    });

    render(
      <MemoryRouter initialEntries={['/assisted-w4']}>
        <AssistedW4SignPage />
      </MemoryRouter>,
    );

    await screen.findByRole('heading', { name: /Step 1\(a\)–\(b\)/i });
    fireEvent.change(screen.getByLabelText('Social Security number'), { target: { value: '900-43-4040' } });
    fireEvent.click(screen.getByLabelText('No'));
    fireEvent.click(screen.getByRole('button', { name: 'Continue' }));

    await waitFor(() => expect(capturedSignal).toBeDefined());
    expect(capturedSignal?.aborted).toBe(false);

    // Fire pagehide while the step request is still in flight.
    window.dispatchEvent(new Event('pagehide'));

    expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
    expect(capturedSignal?.aborted).toBe(true);
    expect(cancelSpy).toHaveBeenCalledWith('rotated_session_token_xyz', { keepalive: true });

    // A late server response arriving after pagehide must not repopulate employee screens.
    resolveStep({
      step: 'identity',
      year: 2026,
      entries: { ...sampleRedeemed.suggested_entries, nonresident_alien: false, exempt_intent: false },
      steps: ['identity'],
      ssn_verified: true,
      ssn_last4: '4040',
      idle_expires_at: farFuture,
      expires_at: farFuture,
    });
    await new Promise((resolve) => setTimeout(resolve, 25));

    expect(screen.getByRole('heading', { name: 'Session ended' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: /Step 1\(c\)/i })).toBeNull();
  });

  it('aborts in-flight grant redemption via keepalive grant cancellation and cancels any late redeemed token after pagehide', async () => {
    putHandoffOnRoute();
    vi.spyOn(assistedService, 'verifyManagerSignedOut').mockResolvedValue(true);
    const abortSpy = vi.spyOn(assistedService.w4AssistedApi, 'abortGrant').mockResolvedValue(undefined);
    const cancelSpy = vi.spyOn(assistedService.w4AssistedApi, 'cancelSession').mockResolvedValue(undefined);

    let capturedSignal: AbortSignal | undefined;
    let resolveRedeem!: (value: assistedService.AssistedW4RedeemedSession) => void;
    vi.spyOn(assistedService.w4AssistedApi, 'redeemGrant').mockImplementation((_grant, signal) => {
      capturedSignal = signal;
      return new Promise<assistedService.AssistedW4RedeemedSession>((resolve) => {
        resolveRedeem = resolve;
      });
    });

    render(
      <MemoryRouter initialEntries={['/assisted-w4']}>
        <AssistedW4SignPage />
      </MemoryRouter>,
    );

    await waitFor(() => expect(capturedSignal).toBeDefined());
    expect(capturedSignal?.aborted).toBe(false);

    // Fire pagehide while redeemGrant is still pending (e.g. Clerk read-back in flight).
    // Grant-based cancellation must fire immediately even when the aborted fetch never resolves.
    window.dispatchEvent(new Event('pagehide'));

    expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
    expect(capturedSignal?.aborted).toBe(true);
    expect(abortSpy).toHaveBeenCalledWith(grant, 'cancelled');

    // A late redeemGrant resolution must not reopen employee screens and must also revoke its token.
    resolveRedeem({
      ...sampleRedeemed,
      session_token: 'late_redeemed_token',
      idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
      expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
    });
    await waitFor(() => expect(cancelSpy).toHaveBeenCalledWith('late_redeemed_token', { keepalive: true }));

    expect(screen.getByRole('heading', { name: 'Session ended' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: /Step 1\(a\)–\(b\)/i })).toBeNull();
  });

  it('sends a keepalive grant abort on ambiguous redeem failures (network error, 5xx, non-JSON) before clearing the grant', async () => {
    const ambiguousErrors: Array<{ label: string; err: unknown }> = [
      { label: 'network error', err: new TypeError('Failed to fetch') },
      { label: '502 proxy error', err: new assistedService.AssistedW4Error('http_502', 'Bad gateway', 502) },
      { label: 'non-JSON 200', err: new assistedService.AssistedW4Error('invalid_response', 'Could not read response', 200) },
    ];

    for (const { label, err } of ambiguousErrors) {
      vi.clearAllMocks();
      putHandoffOnRoute();
      vi.spyOn(assistedService, 'verifyManagerSignedOut').mockResolvedValue(true);
      vi.spyOn(assistedService.w4AssistedApi, 'redeemGrant').mockRejectedValue(err);
      const abortSpy = vi.spyOn(assistedService.w4AssistedApi, 'abortGrant').mockResolvedValue(undefined);

      render(<AssistedW4SignPage />);

      expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
      expect(abortSpy, `expected abortGrant on ${label}`).toHaveBeenCalledWith(
        grant,
        'cancelled',
      );
      expect(assistedService.takePendingLaunchGrant()).toBeNull();
      cleanup();
    }
  });

  it('cancels the rotated session token if acknowledgement fails after redemption', async () => {
    putHandoffOnRoute();
    vi.spyOn(assistedService, 'verifyManagerSignedOut').mockResolvedValue(true);
    vi.spyOn(assistedService.w4AssistedApi, 'redeemGrant').mockResolvedValue(sampleRedeemed);
    vi.spyOn(assistedService.w4AssistedApi, 'acknowledgeSession').mockRejectedValue(new TypeError('Failed to fetch'));
    const cancelSpy = vi.spyOn(assistedService.w4AssistedApi, 'cancelSession').mockResolvedValue(undefined);

    render(<AssistedW4SignPage />);

    expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
    expect(cancelSpy).toHaveBeenCalledWith('rotated_session_token_xyz', { keepalive: true });
  });

  it.each(['pagehide', 'beforeunload', 'popstate'])('cancels with the rotated token synchronously on %s during ACK', async (event) => {
    putHandoffOnRoute();
    vi.spyOn(assistedService, 'verifyManagerSignedOut').mockResolvedValue(true);
    vi.spyOn(assistedService.w4AssistedApi, 'redeemGrant').mockResolvedValue(sampleRedeemed);
    const ackSpy = vi.spyOn(assistedService.w4AssistedApi, 'acknowledgeSession')
      .mockImplementation(() => new Promise(() => {}));
    const abortSpy = vi.spyOn(assistedService.w4AssistedApi, 'abortGrant').mockResolvedValue(undefined);
    const cancelSpy = vi.spyOn(assistedService.w4AssistedApi, 'cancelSession').mockResolvedValue(undefined);

    render(<AssistedW4SignPage />);
    await waitFor(() => expect(ackSpy).toHaveBeenCalled());

    window.dispatchEvent(new Event(event));

    expect(cancelSpy).toHaveBeenCalledWith(sampleRedeemed.session_token, { keepalive: true });
    expect(abortSpy).not.toHaveBeenCalled();
    expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
  });

  it('uses a full-document navigation when leaving via Sign in to Payroll', async () => {
    const replaceSpy = vi.spyOn(assistedService.assistedW4Navigation, 'replace').mockImplementation(() => {});

    render(<AssistedW4SignPage />);

    expect(await screen.findByRole('heading', { name: 'Session ended' })).toBeTruthy();
    const exitLink = screen.getByRole('link', { name: 'Sign in to Payroll' });
    expect(exitLink.getAttribute('href')).toBe('/login');
    fireEvent.click(exitLink);
    expect(replaceSpy).toHaveBeenCalledWith('/login');
  });
});
