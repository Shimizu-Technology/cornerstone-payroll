// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { DEMO_SITES } from './demo-sites';
import { PublicWebsite } from './PublicWebsite';
import { DEFAULT_UPLOAD_LIMITS } from './submit-tax-intake';
import { INTAKE_DRAFT_KEY, INTAKE_SENT_KEY } from './tax-intake-draft';

const BASE = '/website-preview/accounting_tax_firm';
const SUBMISSION_ID = '5f0c2a52-8e0f-4a4e-9a51-0d8b1d7f6c11';
const MB = 1024 * 1024;

function renderIntake(search = '', subPath = '/intake') {
  return render(
    <MemoryRouter initialEntries={[`${BASE}${subPath}${search}`]}>
      <Routes>
        <Route path={`${BASE}/*`} element={<PublicWebsite data={DEMO_SITES.accounting_tax_firm} basePath={BASE} />} />
      </Routes>
    </MemoryRouter>,
  );
}

const sentBodies: Array<Record<string, unknown>> = [];
let fetchMock: MockInstance<typeof fetch>;

function mockApi({ submit = 'ok' as 'ok' | 'down' } = {}) {
  let filesRemaining = 15;
  let bytesRemaining = 100 * MB;
  fetchMock = vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
    const url = String(input);
    if (url.endsWith('/public/tax_intake/submissions')) {
      if (submit === 'down') throw new TypeError('Failed to fetch');
      sentBodies.push(JSON.parse(String(init?.body)).submission);
      return Response.json({
        submission: { id: SUBMISSION_ID, status: 'received', upload_token: 'signed-upload-token', upload_token_expires_at: '2026-12-13T00:00:00Z', upload_limits: DEFAULT_UPLOAD_LIMITS },
      }, { status: 201 });
    }
    if (url.endsWith(`/submissions/${SUBMISSION_ID}/documents`)) {
      const file = (init?.body as FormData).get('file') as File;
      filesRemaining -= 1;
      bytesRemaining -= file.size;
      return Response.json({
        document: { id: 40 + filesRemaining, filename: file.name, byte_size: file.size, category: 'w2', scan_status: 'pending' },
        upload_limits: { ...DEFAULT_UPLOAD_LIMITS, files_remaining: filesRemaining, bytes_remaining: bytesRemaining },
      }, { status: 201 });
    }
    throw new Error(`Unexpected request ${url}`);
  });
}

/** Kiosk countdown intervals still running (React's own scheduler timers aside). Call after vi.useFakeTimers(). */
function trackIntervals(): Set<unknown> {
  const live = new Set<unknown>();
  const set = globalThis.setInterval;
  const clear = globalThis.clearInterval;
  vi.spyOn(globalThis, 'setInterval').mockImplementation(((handler: TimerHandler, timeout?: number) => {
    const id = set(handler, timeout);
    live.add(id);
    return id;
  }) as typeof setInterval);
  vi.spyOn(globalThis, 'clearInterval').mockImplementation(((id?: ReturnType<typeof setInterval>) => {
    live.delete(id);
    clear(id);
  }) as typeof clearInterval);
  return live;
}

/** Fills every required answer with fireEvent, so it also works under fake timers. */
function fillRequired() {
  fireEvent.change(screen.getByLabelText(/^First name/), { target: { value: 'Dana' } });
  fireEvent.change(screen.getByLabelText(/^Last name/), { target: { value: 'Synthetic' } });
  fireEvent.change(screen.getByLabelText(/^Email/), { target: { value: 'dana@example.test' } });
  fireEvent.change(screen.getByLabelText(/^Date of birth/), { target: { value: '1990-01-02' } });
  fireEvent.click(screen.getByRole('button', { name: /Continue/ }));
  fireEvent.click(screen.getByRole('button', { name: /Continue/ }));
  fireEvent.click(screen.getByRole('checkbox', { name: /Send my refund by direct deposit/ }));
  fireEvent.click(screen.getByRole('radio', { name: 'Checking' }));
  fireEvent.change(screen.getByLabelText(/^Routing number/), { target: { value: '123456789' } });
  fireEvent.change(screen.getByLabelText(/^Account number/), { target: { value: '12345678' } });
  fireEvent.click(screen.getByRole('button', { name: /Continue/ }));
  fireEvent.click(screen.getByRole('checkbox', { name: /I understand how my answers are used/ }));
}

describe('Public Personal Tax Intake (#991)', () => {
  beforeEach(() => {
    sentBodies.length = 0;
    sessionStorage.clear();
    vi.stubGlobal('requestAnimationFrame', (callback: FrameRequestCallback) => { callback(0); return 0; });
    vi.stubGlobal('scrollTo', vi.fn());
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it('loads without calling the API and never asks for a Social Security number', () => {
    mockApi();
    renderIntake();
    expect(screen.getByRole('heading', { level: 1, name: 'Personal tax intake' })).toBeTruthy();
    expect(screen.getByText(/Don’t enter your Social Security number here/)).toBeTruthy();
    expect(screen.queryByLabelText(/Social Security/i)).toBeNull();
    expect(screen.getByRole('link', { name: 'Send a business tax inquiry' }).getAttribute('href')).toBe(`${BASE}/intake/business`);
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('explains each missing answer in plain words, then walks four steps and sends the answers', async () => {
    mockApi();
    const user = userEvent.setup();
    renderIntake('', '/intake/personal');

    await user.click(screen.getByRole('button', { name: /Continue/ }));
    expect(screen.getByText('Enter your first name.')).toBeTruthy();
    expect(screen.getByText('Enter your email address so the office can reach you.')).toBeTruthy();
    expect(document.activeElement).toBe(screen.getByLabelText(/^First name/));

    await user.type(screen.getByLabelText(/^First name/), 'Dana');
    await user.type(screen.getByLabelText(/^Last name/), 'Synthetic');
    await user.type(screen.getByLabelText(/^Email/), 'dana@example.test');
    await user.click(screen.getByRole('button', { name: /Continue/ }));
    expect(screen.getByRole('heading', { level: 2, name: 'Household' })).toBeTruthy();
    await user.selectOptions(screen.getByLabelText(/^Filing status/), 'married_filing_jointly');
    await user.type(screen.getByLabelText(/^Spouse’s full name/), 'Sam Synthetic');
    await user.click(screen.getByRole('button', { name: 'Add a dependent' }));
    await user.type(screen.getByLabelText('Full name'), 'Kid Synthetic');
    await user.click(screen.getByRole('button', { name: /Continue/ }));
    await user.click(screen.getByRole('button', { name: /Continue/ }));
    expect(screen.getByRole('heading', { level: 2, name: 'Review and send' })).toBeTruthy();
    expect(within(screen.getByRole('region', { name: 'Household' })).getByText('Kid Synthetic')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Send my answers' }));
    expect(screen.getByText('Check the box to confirm you read how the office uses your answers.')).toBeTruthy();
    expect(fetchMock).not.toHaveBeenCalled();

    await user.click(screen.getByRole('checkbox', { name: /I understand how my answers are used/ }));
    await user.click(screen.getByRole('button', { name: 'Send my answers' }));
    expect(await screen.findByRole('heading', { name: 'Thanks, we got your answers' })).toBeTruthy();
    expect(sentBodies).toEqual([expect.objectContaining({
      source: 'public_intake', first_name: 'Dana', email: 'dana@example.test', filing_status: 'married_filing_jointly',
      spouse_name: 'Sam Synthetic', dependents: [{ name: 'Kid Synthetic' }], notice_acknowledged: true,
    })]);
    expect(sentBodies[0]).not.toHaveProperty('bank_account_number');
    // The answers left the tab: only a marker without anything personal stays.
    expect(sessionStorage.getItem(INTAKE_DRAFT_KEY)).toBeNull();
    expect(JSON.stringify({ ...sessionStorage })).not.toContain('signed-upload-token');
  });

  it('uploads a PDF with the token, updates the files and space left, and refuses an oversized file before sending it', async () => {
    mockApi();
    const user = userEvent.setup();
    renderIntake();
    fillRequired();
    await user.click(screen.getByRole('button', { name: 'Send my answers' }));
    await screen.findByRole('heading', { name: 'Thanks, we got your answers' });

    expect(screen.getByTestId('intake-files-left').textContent).toBe('15 of 15');
    expect(screen.getByTestId('intake-bytes-left').textContent).toBe('100.0 MB of 100.0 MB');
    const pdf = new File(['x'.repeat(2 * MB)], 'w2-2025.pdf', { type: 'application/pdf' });
    await user.upload(screen.getByLabelText('Choose files'), pdf);
    expect(await screen.findByText('Received · virus check next')).toBeTruthy();
    expect(screen.getByTestId('intake-files-left').textContent).toBe('14 of 15');
    expect(screen.getByTestId('intake-bytes-left').textContent).toBe('98.0 MB of 100.0 MB');
    const uploadCall = fetchMock.mock.calls.find(([url]) => String(url).endsWith('/documents'));
    expect(new Headers(uploadCall?.[1]?.headers).get('X-Tax-Intake-Upload-Token')).toBe('signed-upload-token');

    const huge = new File(['x'], 'scan.pdf', { type: 'application/pdf' });
    Object.defineProperty(huge, 'size', { value: 26 * MB });
    await user.upload(screen.getByLabelText('Choose files'), huge);
    expect(screen.getByRole('alert').textContent).toContain('scan.pdf: each file can be up to 25.0 MB.');
    expect(fetchMock.mock.calls.filter(([url]) => String(url).endsWith('/documents'))).toHaveLength(1);
  });

  it('keeps the answers and shows the office’s phone and email when the API is unreachable', async () => {
    mockApi({ submit: 'down' });
    const user = userEvent.setup();
    renderIntake();
    fillRequired();
    await user.click(screen.getByRole('button', { name: 'Send my answers' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('We couldn’t send your answers right now.');
    expect(within(alert).getByRole('link', { name: /Call/ }).getAttribute('href')).toMatch(/^tel:/);
    expect(within(alert).getByRole('link', { name: /Email/ }).getAttribute('href')).toMatch(/^mailto:/);
    expect(screen.getByRole('button', { name: 'Send my answers' })).toBeTruthy();
  });

  it('brings back the step and answers after a reload, without the birth date or bank details', async () => {
    mockApi();
    const first = renderIntake();
    fillRequired();
    first.unmount();

    renderIntake();
    expect(screen.getByRole('heading', { level: 2, name: 'Review and send' })).toBeTruthy();
    expect(screen.getByText(/We kept your answers from before/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Edit about you' }));
    expect((screen.getByLabelText(/^First name/) as HTMLInputElement).value).toBe('Dana');
    expect((screen.getByLabelText(/^Date of birth/) as HTMLInputElement).value).toBe('');
    expect(sessionStorage.getItem(INTAKE_DRAFT_KEY)).not.toContain('123456789');
  });

  describe('front-desk kiosk (?mode=kiosk)', () => {
    it('hides the site navigation and links, and sends the answers as a kiosk intake', async () => {
      mockApi();
      renderIntake('?mode=kiosk');
      expect(screen.queryByRole('navigation')).toBeNull();
      expect(screen.queryByRole('contentinfo')).toBeNull();
      // Only the skip link, which stays on the page.
      expect(screen.queryAllByRole('link').map((link) => link.textContent)).toEqual(['Skip to main content']);
      expect(screen.queryByRole('button', { name: 'Open menu' })).toBeNull();

      fillRequired();
      fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));
      await screen.findByRole('heading', { name: 'Thanks, we got your answers' });
      expect(sentBodies[0]).toMatchObject({ source: 'kiosk', bank_account_number: '12345678' });
      expect(sessionStorage.length).toBe(0);
    });

    it('sends the tablet code from front-desk mode only, and offers staff the setup (#1531)', async () => {
      localStorage.setItem('public-tax-intake:front-desk-code', 'tablet-code--sig');
      try {
        mockApi();
        renderIntake('?mode=kiosk');
        expect(screen.getByText('Office staff: set up this tablet')).toBeTruthy();
        fillRequired();
        fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));
        await screen.findByRole('heading', { name: 'Thanks, we got your answers' });
        const submitted = fetchMock.mock.calls.find(([input]) => String(input).endsWith('/public/tax_intake/submissions'));
        expect(new Headers(submitted?.[1]?.headers).get('X-Tax-Intake-Office-Token')).toBe('tablet-code--sig');
        expect(localStorage.getItem('public-tax-intake:front-desk-code')).toBe('tablet-code--sig');

        cleanup();
        fetchMock.mockClear();
        mockApi();
        renderIntake('');
        expect(screen.queryByText('Office staff: set up this tablet')).toBeNull();
        fillRequired();
        fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));
        await screen.findByRole('heading', { name: 'Thanks, we got your answers' });
        const web = fetchMock.mock.calls.find(([input]) => String(input).endsWith('/public/tax_intake/submissions'));
        expect(new Headers(web?.[1]?.headers).get('X-Tax-Intake-Office-Token')).toBeNull();
      } finally {
        localStorage.clear();
      }
    });

    it('clears every answer, the upload token and the file list 15 seconds after sending', async () => {
      mockApi();
      renderIntake('?mode=kiosk');
      fillRequired();
      vi.useFakeTimers();
      const intervals = trackIntervals();
      await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Send my answers' })); });
      await act(async () => { await vi.advanceTimersByTimeAsync(0); });
      expect(screen.getByRole('heading', { name: 'Thanks, we got your answers' })).toBeTruthy();
      expect(screen.getByTestId('kiosk-seconds-left').textContent).toBe('15');

      const pdf = new File(['%PDF'], 'id.pdf', { type: 'application/pdf' });
      await act(async () => { fireEvent.change(screen.getByLabelText('Choose files'), { target: { files: [pdf] } }); });
      await act(async () => { await vi.advanceTimersByTimeAsync(0); });
      expect(screen.getByText('id.pdf')).toBeTruthy();

      await act(async () => { await vi.advanceTimersByTimeAsync(14_000); });
      expect(screen.getByTestId('kiosk-seconds-left').textContent).toBe('1');
      await act(async () => { await vi.advanceTimersByTimeAsync(1_000); });

      expect(screen.getByRole('heading', { level: 2, name: 'About you' })).toBeTruthy();
      expect(screen.queryByText('Thanks, we got your answers')).toBeNull();
      expect(screen.queryByText('id.pdf')).toBeNull();
      expect((screen.getByLabelText(/^First name/) as HTMLInputElement).value).toBe('');
      expect((screen.getByLabelText(/^Email/) as HTMLInputElement).value).toBe('');
      expect(document.body.textContent).not.toContain('Dana');
      expect(sessionStorage.length).toBe(0);
      expect(intervals.size).toBe(0);
    });

    it('starts the next person right away, and stops its timer when the page closes', async () => {
      mockApi();
      const view = renderIntake('?mode=kiosk');
      fillRequired();
      vi.useFakeTimers();
      const intervals = trackIntervals();
      await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Send my answers' })); });
      await act(async () => { await vi.advanceTimersByTimeAsync(0); });
      expect(intervals.size).toBe(1);

      fireEvent.click(screen.getByRole('button', { name: 'Start next person' }));
      expect(screen.getByRole('heading', { level: 2, name: 'About you' })).toBeTruthy();
      expect((screen.getByLabelText(/^First name/) as HTMLInputElement).value).toBe('');
      expect(intervals.size).toBe(0);

      fillRequired();
      await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Send my answers' })); });
      await act(async () => { await vi.advanceTimersByTimeAsync(0); });
      expect(intervals.size).toBe(1);
      view.unmount();
      expect(intervals.size).toBe(0);
    });

    it('never restores a draft another visit left in the tab', () => {
      sessionStorage.setItem(INTAKE_DRAFT_KEY, JSON.stringify({ step: 'review', values: { first_name: 'Earlier Visitor' } }));
      mockApi();
      renderIntake('?mode=kiosk');
      expect(screen.getByRole('heading', { level: 2, name: 'About you' })).toBeTruthy();
      expect((screen.getByLabelText(/^First name/) as HTMLInputElement).value).toBe('');
      expect(sessionStorage.length).toBe(0);
    });
  });

  it('waits for an upload before counting down, then restarts the 15 seconds', async () => {
    mockApi();
    let release: () => void = () => undefined;
    const original = fetchMock.getMockImplementation();
    fetchMock.mockImplementation(async (input, init) => {
      if (String(input).endsWith('/documents')) await new Promise<void>((resolve) => { release = resolve; });
      return original!(input, init);
    });
    renderIntake('?mode=kiosk');
    fillRequired();
    vi.useFakeTimers();
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Send my answers' })); });
    await act(async () => { await vi.advanceTimersByTimeAsync(5_000); });
    expect(screen.getByTestId('kiosk-seconds-left').textContent).toBe('10');

    await act(async () => { fireEvent.change(screen.getByLabelText('Choose files'), { target: { files: [new File(['%PDF'], 'w2.pdf', { type: 'application/pdf' })] } }); });
    await act(async () => { await vi.advanceTimersByTimeAsync(30_000); });
    expect(screen.getByText('Waiting for your upload to finish.')).toBeTruthy();

    await act(async () => { release(); await vi.advanceTimersByTimeAsync(0); });
    expect(screen.getByTestId('kiosk-seconds-left').textContent).toBe('15');
    expect(screen.getByText('Received · virus check next')).toBeTruthy();
  });
});

describe('Public Personal Tax Intake hardening (#991 R1)', () => {
  beforeEach(() => {
    sentBodies.length = 0;
    sessionStorage.clear();
    vi.stubGlobal('requestAnimationFrame', (callback: FrameRequestCallback) => { callback(0); return 0; });
    vi.stubGlobal('scrollTo', vi.fn());
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  /** Focus moves on the next frame, after React has drawn the new step, as in a browser. */
  function deferAnimationFrames() {
    vi.stubGlobal('requestAnimationFrame', (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0));
  }

  /** A questionnaire request the test answers later, after the visitor has moved on. */
  function deferSubmit() {
    let answer: (response: Response) => void = () => undefined;
    let signal: AbortSignal | undefined;
    vi.spyOn(globalThis, 'fetch').mockImplementation((_input, init) => {
      signal = init?.signal ?? undefined;
      return new Promise<Response>((resolve) => { answer = resolve; });
    });
    return { answer: (response: Response) => answer(response), signal: () => signal };
  }

  it.each([
    ['a stored submission', () => Response.json({ submission: { id: SUBMISSION_ID, upload_token: 'late-token', upload_limits: DEFAULT_UPLOAD_LIMITS } }, { status: 201 })],
    ['field errors', () => Response.json({ code: 'tax_intake_invalid', fields: ['email'] }, { status: 422 })],
  ])('ignores %s that arrive after Start over, so the next visitor never inherits them', async (_label, late) => {
    const pending = deferSubmit();
    renderIntake('?mode=kiosk');
    fillRequired();
    fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));
    expect(screen.getByRole('button', { name: /Sending/ })).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Start over' }));
    expect(pending.signal()?.aborted).toBe(true);
    fireEvent.change(screen.getByLabelText(/^First name/), { target: { value: 'Visitor Two' } });

    await act(async () => { pending.answer(late()); await Promise.resolve(); });
    expect(screen.queryByText('Thanks, we got your answers')).toBeNull();
    expect(screen.getByRole('heading', { level: 2, name: 'About you' })).toBeTruthy();
    expect((screen.getByLabelText(/^First name/) as HTMLInputElement).value).toBe('Visitor Two');
    expect(screen.queryByText('Check your email address.')).toBeNull();
    expect(screen.queryByText('Choose files')).toBeNull();
  });

  it('turns off browser autofill for every personal field in kiosk mode, and keeps it on the web', () => {
    mockApi();
    const kiosk = renderIntake('?mode=kiosk');
    expect(document.querySelector('form')?.getAttribute('autocomplete')).toBe('off');
    for (const name of [/^First name/, /^Last name/, /^Email/, /^Phone/, /^Date of birth/, /^Mailing address/]) {
      expect(screen.getByLabelText(name).getAttribute('autocomplete')).toBe('off');
    }
    kiosk.unmount();

    renderIntake();
    expect(document.querySelector('form')?.getAttribute('autocomplete')).toBeNull();
    expect(screen.getByLabelText(/^First name/).getAttribute('autocomplete')).toBe('given-name');
    expect(screen.getByLabelText(/^Email/).getAttribute('autocomplete')).toBe('email');
  });

  it('never offers a phone or email link on a kiosk when sending fails', async () => {
    mockApi({ submit: 'down' });
    renderIntake('?mode=kiosk');
    fillRequired();
    fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));
    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('let the front desk know');
    expect(alert.textContent).toContain(DEMO_SITES.accounting_tax_firm.site.branding.contact_phone);
    expect(document.querySelectorAll('a[href^="tel:"], a[href^="mailto:"]')).toHaveLength(0);
  });

  it('opens the earliest step the API names, and shows errors that have no line of their own', async () => {
    deferAnimationFrames();
    const fields = vi.fn(() => ['bank_routing_number', 'email']);
    vi.spyOn(globalThis, 'fetch').mockImplementation(async () => Response.json({ code: 'tax_intake_invalid', fields: fields() }, { status: 422 }));
    renderIntake();
    fillRequired();
    fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));
    expect(await screen.findByRole('heading', { level: 2, name: 'About you' })).toBeTruthy();
    expect(screen.getByText('Check your email address.')).toBeTruthy();
    await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText(/^Email/)));

    fields.mockReturnValue(['submission', 'has_prior_year_return']);
    for (let step = 0; step < 3; step += 1) fireEvent.click(screen.getByRole('button', { name: /Continue/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));
    const alert = await screen.findByRole('alert');
    expect(screen.getByRole('heading', { level: 2, name: 'Income and refund' })).toBeTruthy();
    expect(alert.textContent).toContain('Answer again whether you filed a tax return last year.');
    expect(alert.textContent).toContain('Some answers couldn’t be saved as they are.');
  });

  it('shows a submission-wide refusal on the review step instead of dropping it', async () => {
    deferAnimationFrames();
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(Response.json({ code: 'tax_intake_invalid', fields: ['submission'] }, { status: 422 }));
    renderIntake();
    fillRequired();
    fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));
    const alert = await screen.findByRole('alert');
    expect(screen.getByRole('heading', { level: 2, name: 'Review and send' })).toBeTruthy();
    expect(alert.textContent).toContain('Some answers couldn’t be saved as they are. Check each step, then send again.');
    await waitFor(() => expect(document.activeElement).toBe(alert));
  });

  it('keeps the "already sent" note until a new intake starts, then saves that one as a draft', () => {
    sessionStorage.setItem(INTAKE_SENT_KEY, '1');
    mockApi();
    renderIntake();
    expect(screen.getByText('Your answers were already sent from this tab.')).toBeTruthy();
    expect(sessionStorage.getItem(INTAKE_DRAFT_KEY)).toBeNull();

    fireEvent.change(screen.getByLabelText(/^First name/), { target: { value: 'Next Person' } });
    expect(screen.queryByText('Your answers were already sent from this tab.')).toBeNull();
    expect(sessionStorage.getItem(INTAKE_DRAFT_KEY)).toContain('Next Person');
  });

  it('refuses a file whose name has no extension, even with a PDF type', async () => {
    mockApi();
    const user = userEvent.setup();
    renderIntake();
    fillRequired();
    await user.click(screen.getByRole('button', { name: 'Send my answers' }));
    await screen.findByRole('heading', { name: 'Thanks, we got your answers' });
    await user.upload(screen.getByLabelText('Choose files'), new File(['%PDF'], 'pdf', { type: 'application/pdf' }));
    expect(screen.getByRole('alert').textContent).toContain('pdf: use a PDF, PNG, or JPEG.');
    expect(fetchMock.mock.calls.filter(([url]) => String(url).endsWith('/documents'))).toHaveLength(0);
  });
});
