// @vitest-environment jsdom
// Piece 3b: a contractor sees a waiting W-9 on Home and in Tax forms, and signs
// it in the app with the tax number on its own step. Fictional people only.
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { parseContext } from './contracts';
import { W9_CLASSIFICATIONS, w9Line3bApplies, w9NameDiffers, w9TinTypesFor, type W9Answers } from './w9-contracts';

const terms = {
  version: '2026-12-11.terms-v2.privacy-static', title: 'Employee App Terms',
  terms_url: '/legal/terms/2', privacy_url: '/privacy', accepted: true,
};
const NUMBER = '899-43-1010';
const CERTIFICATION = 'Under penalties of perjury, I certify that:\n1. The number shown on this form is my correct taxpayer identification number; and\n2. I am not subject to backup withholding; and\n3. I am a U.S. citizen or other U.S. person (defined below); and\n4. The FATCA code(s) entered on this form (if any) indicating that I am exempt from FATCA reporting is correct.';
const NOTICE = 'When you select Sign Form W-9, you are making the Part II certification above under penalties of perjury.';

interface Call { request: string; body: unknown }

interface ApiOptions {
  checkTin?: (body: Record<string, unknown>) => Response;
  preview?: () => Response | Promise<Response>;
  sign?: () => Response | Promise<Response>;
  /** The name on the worker's record; absent from an older server. */
  nameOnRecord?: string;
  /** Context reads after the first; a never-settling promise holds them. */
  laterContext?: () => Record<string, unknown> | Promise<Record<string, unknown>>;
}

function api(context: Record<string, unknown>, options: ApiOptions = {}) {
  let contextReads = 0;
  const calls: Call[] = [];
  vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
    const url = new URL(String(input), 'http://localhost');
    const request = `${init?.method ?? 'GET'} ${url.pathname.replace(/^\/api\/v1/, '')}`;
    const body: unknown = init?.body ? JSON.parse(String(init.body)) : null;
    calls.push({ request, body });
    if (request === 'GET /employee/links') return Response.json({ links: [{ id: 42, company_name: 'Coral Kitchen', status: 'active' }] });
    if (request === 'GET /employee/context') {
      contextReads += 1;
      const answer = contextReads > 1 && options.laterContext ? await options.laterContext() : context;
      return Response.json({ first_name: 'Elliot', worker_type: '1099', features: { stubs: true, tax_forms: true }, terms, ...answer });
    }
    if (request === 'GET /employee/statements') return Response.json({ statements: [], years: [], next_page: null });
    if (request === 'GET /employee/tax_forms') return Response.json({ tax_forms: [] });
    if (request === 'GET /employee/help') {
      return Response.json({ help_contacts: [{ name: 'Rina Calvo', role: 'Office manager', phone: '6715550110', email: 'rina@example.com' }] });
    }
    if (request === 'GET /employee/w9') {
      return Response.json({ data: {
        company_name: 'Coral Kitchen', can_sign: true, form_label: 'Form W-9 (Rev. March 2024)', official_form_url: 'https://www.irs.gov/pub/irs-pdf/fw9.pdf',
        ceremony: { id: 7, certification_text: CERTIFICATION, program_notice: NOTICE, digest: 'a'.repeat(64), status: 'approved' }, submissions: [],
        ...(options.nameOnRecord ? { name_on_record: options.nameOnRecord } : {}),
      } });
    }
    if (request === 'POST /employee/w9/check_tin') return options.checkTin?.(record(record(body)?.w9)) ?? Response.json({ data: { ok: true } });
    if (request === 'POST /employee/w9/preview') {
      return options.preview?.() ?? Response.json({ data: {
        canonical_payload: { ...record(record(body)?.w9), tin: undefined, tin_last4: '1010' }, payload_sha256: 'b'.repeat(64),
        preview_token: 'p'.repeat(43), masked_tin: '***-**-1010',
        ceremony: { id: 7, certification_text: CERTIFICATION, program_notice: NOTICE, digest: 'a'.repeat(64), status: 'approved' },
      } });
    }
    if (request === 'POST /employee/w9/sign') {
      return options.sign?.() ?? signed();
    }
    if (request.startsWith('GET /employee/')) return Response.json({});
    return new Response(null, { status: 404 });
  }));
  return calls;
}

function signed(receiptEmailed = true): Response {
  return Response.json({ data: { submission_id: 1, received_on: '2026-12-29', tin_type: 'ssn', masked_tin: '***-**-1010',
    backup_withholding_item2_struck: false, applied_for: false, status: 'pending', receipt_emailed: receiptEmailed } }, { status: 201 });
}

function record(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === 'object' ? value as Record<string, unknown> : {};
}

beforeEach(() => {
  window.history.pushState({}, '', '/');
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
});

afterAll(() => {
  vi.unstubAllEnvs();
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
});

describe('parseContext w9_request', () => {
  it('reads an open or signed W-9 for a contractor, and never for an employee', () => {
    expect(parseContext({ worker_type: '1099', w9_request: { state: 'open', requested_on: '2026-12-28', can_sign_online: true } }).w9Request)
      .toEqual({ state: 'open', requestedOn: '2026-12-28', canSignOnline: true });
    expect(parseContext({ worker_type: '1099', w9_request: { state: 'signed', signed_on: '2026-12-29', can_sign_online: false } }).w9Request)
      .toEqual({ state: 'signed', signedOn: '2026-12-29' });
    expect(parseContext({ worker_type: '1099', w9_request: { state: 'open' } }).w9Request)
      .toEqual({ state: 'open', requestedOn: null, canSignOnline: false });
    expect(parseContext({ worker_type: 'w2', w9_request: { state: 'open', can_sign_online: true } }).w9Request).toBeUndefined();
    expect(parseContext({ worker_type: '1099', w9_request: { state: 'closed' } }).w9Request).toBeUndefined();
  });
});

describe('the number kinds the app offers match the server (docs/contracts/fixtures/w9_number_kinds.v1.json)', () => {
  const contract = JSON.parse(readFileSync(path.resolve(__dirname, '../../../docs/contracts/fixtures/w9_number_kinds.v1.json'), 'utf8')) as {
    allowed_tin_types: Record<string, string[]>;
    line3b_applies: { classification: string; llc_tax_code: string | null; applies: boolean }[];
  };

  it('offers the kinds W9Digital.allowed_tin_types allows', () => {
    expect(Object.keys(contract.allowed_tin_types).sort()).toEqual(W9_CLASSIFICATIONS.map((option) => option.value).sort());
    for (const [classification, kinds] of Object.entries(contract.allowed_tin_types)) {
      expect(w9TinTypesFor(classification as W9Answers['line3a_tax_classification'])).toEqual(kinds);
    }
  });

  it('shows line 3b where W9Digital.line3b_applicable? applies it', () => {
    for (const row of contract.line3b_applies) {
      expect(w9Line3bApplies({
        line3a_tax_classification: row.classification as W9Answers['line3a_tax_classification'],
        line3a_llc_tax_code: (row.llc_tax_code ?? '') as W9Answers['line3a_llc_tax_code'],
      })).toBe(row.applies);
    }
  });
});

// What ContextController answers for each case (spec/requests/employee_w9_in_app_spec.rb checks the server side).
function contextFor(open: boolean, online: boolean, workerType: '1099' | 'w2', signed: boolean): Record<string, unknown> {
  const base = { worker_type: workerType, features: { stubs: true, tax_forms: true, ...(workerType === 'w2' ? { withholding: true } : {}) } };
  if (workerType === 'w2') return base;
  if (signed) return { ...base, w9_request: { state: 'signed', signed_on: '2026-12-29', can_sign_online: false } };
  if (open) return { ...base, w9_request: { state: 'open', requested_on: '2026-12-28', can_sign_online: online } };
  return base;
}

describe('Home and Tax forms, for every case', () => {
  const cases = [true, false].flatMap((open) => [true, false].flatMap((online) => (['1099', 'w2'] as const).flatMap((workerType) =>
    [true, false].map((signed) => ({ open, online, workerType, signed })))));

  it.each(cases)('open request $open, online $online, $workerType, signed $signed', async ({ open, online, workerType, signed }) => {
    const calls = api(contextFor(open, online, workerType, signed));
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Hi, Elliot' })).toBeTruthy();

    const check = async (): Promise<void> => {
      const asked = screen.queryByRole('region', { name: 'Coral Kitchen asked you for a W-9' });
      const done = screen.queryByRole('region', { name: 'Your W-9 for Coral Kitchen' });
      if (workerType === 'w2' || (!open && !signed)) {
        expect(asked).toBeNull();
        expect(done).toBeNull();
        expect(screen.queryByText(/W-9/)).toBeNull();
        return;
      }
      if (signed) {
        expect(asked).toBeNull();
        expect(within(done as HTMLElement).getByText('Signed on Dec 29, 2026.')).toBeTruthy();
        expect(within(done as HTMLElement).getByText("Coral Kitchen checks it next. You don't need to do anything else.")).toBeTruthy();
        expect(within(done as HTMLElement).queryByRole('link')).toBeNull();
        return;
      }
      const card = within(asked as HTMLElement);
      expect(card.getByText(/Form W-9 gives Coral Kitchen your name, address and taxpayer number\. They need it to report what they pay you to the IRS on your 1099-NEC\./)).toBeTruthy();
      expect(card.getByText('Asked on Dec 28, 2026.')).toBeTruthy();
      if (online) {
        expect(card.getByRole('link', { name: 'Fill out your W-9' }).getAttribute('href')).toBe('/taxes/w9');
        expect(card.queryByTestId('paper-w9')).toBeNull();
      } else {
        expect(card.queryByRole('link', { name: 'Fill out your W-9' })).toBeNull();
        expect(card.getByTestId('paper-w9').textContent).toContain('give it to Rina Calvo (Office manager)');
        expect(card.getByRole('link', { name: 'Blank Form W-9 (IRS, PDF)' }).getAttribute('href')).toBe('https://www.irs.gov/pub/irs-pdf/fw9.pdf');
      }
    };

    await waitFor(check);
    await userEvent.click(screen.getAllByRole('link', { name: 'Tax forms' })[0]);
    expect(await screen.findByRole('heading', { level: 1, name: 'Tax forms' })).toBeTruthy();
    await waitFor(check);
    if (workerType === '1099') {
      // Contractors still see nothing about the W-4 or the W-2GU.
      expect(screen.queryByText(/W-4|W-2GU/)).toBeNull();
    } else {
      expect(screen.getAllByText(/W-2GU/).length).toBeGreaterThan(0);
    }
    // Opening the app, Home and Tax forms never opens the form, which can add a draft signing version.
    expect(calls.filter((call) => call.request.includes('/employee/w9'))).toEqual([]);
  });
});

async function fillToNumberStep(user: ReturnType<typeof userEvent.setup>): Promise<void> {
  expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
  await user.type(screen.getByRole('textbox', { name: /Line 1 · Name, as shown on your income tax return/ }), 'Elliot Fictional');
  await user.click(screen.getByRole('radio', { name: 'Individual/sole proprietor' }));
  await user.click(screen.getByRole('button', { name: 'Continue' }));
  expect(await screen.findByRole('heading', { level: 1, name: 'Your address' })).toBeTruthy();
  await user.type(screen.getByRole('textbox', { name: /Line 5 · Street address/ }), '100 Marine Corps Dr');
  await user.type(screen.getByRole('textbox', { name: /Line 6 · City or town/ }), 'Hagatna');
  await user.type(screen.getByRole('textbox', { name: /ZIP code/ }), '96910');
  await user.click(screen.getByRole('button', { name: 'Continue' }));
  expect(await screen.findByRole('heading', { level: 1, name: 'Your taxpayer number' })).toBeTruthy();
}

/** From the number step: a good SSN, then the statements. */
async function numberToCertify(user: ReturnType<typeof userEvent.setup>): Promise<void> {
  await user.click(screen.getByRole('radio', { name: 'Social Security number (SSN)' }));
  await user.type(screen.getByLabelText('Social Security number'), NUMBER);
  await user.keyboard('{Enter}');
  expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
}

/** From the statements: say yes, review, and stop on the sign step. */
async function certifyToSign(user: ReturnType<typeof userEvent.setup>): Promise<void> {
  await user.click(screen.getByRole('radio', { name: "Yes, I'm a U.S. citizen or other U.S. person" }));
  await user.click(screen.getByRole('button', { name: 'Confirm it’s you and review' }));
  expect(await screen.findByRole('heading', { level: 1, name: 'Check and sign your W-9' })).toBeTruthy();
}

/** Signs from Tax forms and lands on the receipt. */
async function signFromTaxForms(user: ReturnType<typeof userEvent.setup>): Promise<void> {
  window.history.pushState({}, '', '/taxes');
  render(<EmployeeApp />);
  await user.click(await screen.findByRole('link', { name: 'Fill out your W-9' }));
  await fillToNumberStep(user);
  await numberToCertify(user);
  await certifyToSign(user);
  await user.type(screen.getByRole('textbox', { name: 'Type your full legal name to sign' }), 'Elliot Fictional');
  await user.keyboard('{Enter}');
  expect(await screen.findByRole('heading', { level: 1, name: 'W-9 signed' })).toBeTruthy();
}

function everythingStored(): string {
  return JSON.stringify({ local: { ...localStorage }, session: { ...sessionStorage }, url: window.location.href, history: window.history.state });
}

// Whole form flows: well under a second alone, longer when the suite runs in parallel.
describe('signing the W-9 in the app', { timeout: 20_000 }, () => {
  const openOnline = { w9_request: { state: 'open', requested_on: '2026-12-28', can_sign_online: true } };

  it('explains line 2 and FATCA in plain words, and never picks a tax classification', async () => {
    api(openOnline);
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
    expect(screen.getByTestId('w9-disregarded-help').textContent).toContain('a business with one owner, such as a one-owner LLC, that isn\'t a corporation');
    expect(screen.getByText(/Leave it blank if you don't have one\.$/, { selector: '#w9-line2-hint' })).toBeTruthy();
    expect(screen.getByTestId('w9-fatca-help').textContent).toContain('If this form isn\'t for an account outside the United States, you can leave it blank.');
    expect(screen.getByText("Choose one. This app can't tell you which one is yours.", { exact: false })).toBeTruthy();
    for (const option of W9_CLASSIFICATIONS) expect((screen.getByRole('radio', { name: option.label }) as HTMLInputElement).checked).toBe(false);
  });

  it('checks the number on its own step with the server, shows its plain reason, and finishes by keyboard', async () => {
    const reason = 'The 4th and 5th digits of a Social Security number are never 00. Check them.';
    const calls = api(openOnline, {
      // What the server says once the W-9 waits for review.
      laterContext: () => ({ w9_request: { state: 'signed', signed_on: '2026-12-29' } }),
      checkTin: (body) => (String(body.tin).includes('-00-')
        ? Response.json({ error: reason, code: 'w9_ssn_group_zero', details: { tin: [reason] } }, { status: 422 })
        : Response.json({ data: { ok: true } })),
    });
    const user = userEvent.setup();
    // As a current browser answers; the other case has its own test.
    vi.stubGlobal('CSS', { supports: () => true });
    render(<EmployeeApp />);
    await user.click(await screen.findByRole('link', { name: 'Fill out your W-9' }));
    await fillToNumberStep(user);

    await user.click(screen.getByRole('radio', { name: 'Social Security number (SSN)' }));
    const number = screen.getByLabelText('Social Security number') as HTMLInputElement;
    // Drawn as dots without type="password", so no password manager offers or saves anything.
    expect(number.type).toBe('text');
    expect(number.autocomplete).toBe('off');
    expect(number.closest('.emp-field')?.classList.contains('emp-field-masked')).toBe(true);
    expect(number.getAttribute('data-1p-ignore')).toBe('true');
    expect(number.getAttribute('data-lpignore')).toBe('true');
    expect(document.querySelector('input[type="password"]')).toBeNull();
    await user.type(number, '899-00-1010');
    await user.keyboard('{Enter}');

    // The server's reason beside the field, named for a screen reader, and the cursor in it.
    await waitFor(() => expect(number.getAttribute('aria-invalid')).toBe('true'));
    expect(screen.getByText(reason)).toBeTruthy();
    expect(number.getAttribute('aria-describedby')).toContain('w9-tin-error');
    expect(document.activeElement).toBe(number);
    expect(screen.getByRole('heading', { level: 1, name: 'Your taxpayer number' })).toBeTruthy();

    await user.clear(number);
    await user.type(number, NUMBER);
    await user.keyboard('{Enter}');
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
    const certification = screen.getByTestId('w9-certification');
    expect(certification.textContent).toContain('Under penalties of perjury, I certify that:');
    await user.click(screen.getByRole('radio', { name: "Yes, I'm a U.S. citizen or other U.S. person" }));
    await user.click(screen.getByRole('button', { name: 'Confirm it’s you and review' }));

    expect(await screen.findByRole('heading', { level: 1, name: 'Check and sign your W-9' })).toBeTruthy();
    const review = screen.getByTestId('w9-review');
    expect(review.textContent).toContain('***-**-1010');
    expect(review.textContent).not.toContain(NUMBER);
    expect(screen.getByText(NOTICE)).toBeTruthy();
    await user.type(screen.getByRole('textbox', { name: 'Type your full legal name to sign' }), 'Elliot Fictional');
    await user.keyboard('{Enter}');

    expect(await screen.findByRole('heading', { level: 1, name: 'W-9 signed' })).toBeTruthy();
    expect(screen.getByTestId('w9-receipt').textContent).toContain('Signed on Dec 29, 2026.');
    expect(screen.getByText("Coral Kitchen checks your W-9 next. You don't need to do anything else.")).toBeTruthy();
    expect(screen.getByText('A receipt is on its way to your email.')).toBeTruthy();
    expect(screen.queryByText(NUMBER)).toBeNull();

    // The number went only in request bodies: checked, then checked again on the last two steps.
    expect(calls.filter((call) => JSON.stringify(call.body ?? '').includes(NUMBER)).map((call) => call.request))
      .toEqual(['POST /employee/w9/check_tin', 'POST /employee/w9/preview', 'POST /employee/w9/sign']);
    expect(calls.every((call) => !call.request.includes('899'))).toBe(true);
    expect(everythingStored()).not.toContain('1010');

    // Home now says it was signed, and what happens next.
    await user.click(screen.getByRole('link', { name: 'Back to Tax forms' }));
    expect(await screen.findByRole('region', { name: 'Your W-9 for Coral Kitchen' })).toBeTruthy();
  });

  it('sends the person back to the number step when the last check refuses it', async () => {
    const reason = 'An EIN never starts with 00. Check the first two digits.';
    api(openOnline, {
      preview: () => Response.json({ error: reason, code: 'w9_ein_prefix_zero', details: { tin: [reason] } }, { status: 422 }),
    });
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    await fillToNumberStep(user);
    await user.click(screen.getByRole('radio', { name: 'Employer identification number (EIN)' }));
    await user.type(screen.getByLabelText('EIN'), '12-3456789');
    await user.keyboard('{Enter}');
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: "Yes, I'm a U.S. citizen or other U.S. person" }));
    await user.click(screen.getByRole('button', { name: 'Confirm it’s you and review' }));

    expect(await screen.findByRole('heading', { level: 1, name: 'Your taxpayer number' })).toBeTruthy();
    expect(screen.getByText(reason)).toBeTruthy();
    expect(screen.getByLabelText('EIN').getAttribute('aria-invalid')).toBe('true');
  });

  it('keeps the other answers when the person leaves halfway, and asks for the number again', async () => {
    const calls = api(openOnline);
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    await fillToNumberStep(user);
    await user.click(screen.getByRole('radio', { name: 'Social Security number (SSN)' }));
    await user.type(screen.getByLabelText('Social Security number'), NUMBER);
    await user.keyboard('{Enter}');
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();

    // Leave for Home, then come back from the card.
    await user.click(screen.getAllByRole('link', { name: 'Home' })[0]);
    expect(await screen.findByRole('heading', { level: 1, name: 'Hi, Elliot' })).toBeTruthy();
    expect(everythingStored()).not.toContain('1010');
    await user.click(await screen.findByRole('link', { name: 'Fill out your W-9' }));

    expect(await screen.findByRole('heading', { level: 1, name: 'Your taxpayer number' })).toBeTruthy();
    expect(screen.getByText("Your other answers are saved. Enter your number again: the app doesn't keep it.")).toBeTruthy();
    expect((screen.getByRole('radio', { name: 'Social Security number (SSN)' }) as HTMLInputElement).checked).toBe(true);
    expect((screen.getByLabelText('Social Security number') as HTMLInputElement).value).toBe('');
    await user.click(screen.getByRole('button', { name: 'Back' }));
    await user.click(screen.getByRole('button', { name: 'Back' }));
    expect((screen.getByRole('textbox', { name: /Line 1 · Name/ }) as HTMLInputElement).value).toBe('Elliot Fictional');
    expect(calls.filter((call) => call.request === 'GET /employee/w9')).toHaveLength(2);
  });

  it("sends anyone else to Tax forms without opening the form", async () => {
    for (const context of [
      { w9_request: { state: 'open', requested_on: '2026-12-28', can_sign_online: false } },
      { w9_request: { state: 'signed', signed_on: '2026-12-29' } },
      {},
      { worker_type: 'w2', w9_request: { state: 'open', can_sign_online: true } },
    ]) {
      const calls = api(context);
      window.history.pushState({}, '', '/taxes/w9');
      render(<EmployeeApp />);
      expect(await screen.findByRole('heading', { level: 1, name: 'Tax forms' })).toBeTruthy();
      expect(calls.filter((call) => call.request.includes('/employee/w9'))).toEqual([]);
      cleanup();
      vi.unstubAllGlobals();
    }
  });

  describe('after signing, the cards follow the server', () => {
    const signedNow = { w9_request: { state: 'signed', signed_on: '2026-12-29' } };

    it('shows signed until the next answer, and nothing once the W-9 is applied', async () => {
      let later: Record<string, unknown> = openOnline;
      api(openOnline, { laterContext: () => later });
      const user = userEvent.setup();
      await signFromTaxForms(user);
      later = {};
      await user.click(screen.getByRole('link', { name: 'Back to Tax forms' }));
      expect(await screen.findByRole('heading', { level: 1, name: 'Tax forms' })).toBeTruthy();
      await waitFor(() => expect(screen.queryByRole('region', { name: 'Your W-9 for Coral Kitchen' })).toBeNull());
      expect(screen.queryByRole('region', { name: 'Coral Kitchen asked you for a W-9' })).toBeNull();
    });

    it('asks again when the server sends a new request', async () => {
      let later: Record<string, unknown> = openOnline;
      api(openOnline, { laterContext: () => later });
      const user = userEvent.setup();
      await signFromTaxForms(user);
      later = { w9_request: { state: 'open', requested_on: '2027-01-05', can_sign_online: true } };
      await user.click(screen.getByRole('link', { name: 'Back to Tax forms' }));
      const card = await screen.findByRole('region', { name: 'Coral Kitchen asked you for a W-9' });
      expect(within(card).getByText('Asked on Jan 5, 2027.')).toBeTruthy();
      expect(within(card).getByRole('link', { name: 'Fill out your W-9' })).toBeTruthy();
    });

    it('never opens a second form on browser Back and Forward right after signing', async () => {
      let later: Record<string, unknown> | null = openOnline;
      // After signing, the next context read hasn't answered yet.
      const calls = api(openOnline, { laterContext: () => (later ? later : new Promise(() => {})) });
      const user = userEvent.setup();
      await signFromTaxForms(user);
      later = null;
      const travel = async (go: () => void): Promise<void> => {
        const landed = new Promise<void>((resolve) => window.addEventListener('popstate', () => resolve(), { once: true }));
        await act(async () => { go(); await landed; await new Promise((resolve) => setTimeout(resolve, 50)); });
      };
      await travel(() => window.history.back());
      expect(await screen.findByRole('heading', { level: 1, name: 'Tax forms' })).toBeTruthy();
      expect(within(screen.getByRole('region', { name: 'Your W-9 for Coral Kitchen' })).getByText('Signed on Dec 29, 2026.')).toBeTruthy();
      await travel(() => window.history.forward());
      await waitFor(() => expect(window.location.pathname).toBe('/taxes'));
      expect(screen.getByRole('heading', { level: 1, name: 'Tax forms' })).toBeTruthy();
      expect(screen.queryByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeNull();
      // The form was opened once, to sign; coming back never opened it again.
      expect(calls.filter((call) => call.request === 'GET /employee/w9')).toHaveLength(1);
    });

    it('says where a copy is when the receipt email did not go out', async () => {
      api(openOnline, { laterContext: () => signedNow, sign: () => signed(false) });
      const user = userEvent.setup();
      await signFromTaxForms(user);
      const receipt = screen.getByTestId('w9-receipt');
      expect(receipt.textContent).not.toContain('on its way to your email');
      expect(receipt.textContent).toContain("This app doesn't keep a copy to download. If you need one, ask Rina Calvo (Office manager).");
    });
  });

  it('sends one review and one signature when Review or Sign is tapped twice quickly', async () => {
    let release: (() => void) | undefined;
    const calls = api(openOnline, {
      sign: () => new Promise<Response>((resolve) => { release = () => resolve(signed()); }),
    });
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    await fillToNumberStep(user);
    await numberToCertify(user);
    await user.click(screen.getByRole('radio', { name: "Yes, I'm a U.S. citizen or other U.S. person" }));
    const review = screen.getByRole('button', { name: 'Confirm it’s you and review' });
    act(() => { fireEvent.click(review); fireEvent.click(review); });
    expect(await screen.findByRole('heading', { level: 1, name: 'Check and sign your W-9' })).toBeTruthy();
    expect(calls.filter((call) => call.request === 'POST /employee/w9/preview')).toHaveLength(1);

    await user.type(screen.getByRole('textbox', { name: 'Type your full legal name to sign' }), 'Elliot Fictional');
    const sign = screen.getByRole('button', { name: 'Sign W-9' });
    act(() => { fireEvent.click(sign); fireEvent.click(sign); });
    await waitFor(() => expect(release).toBeDefined());
    await act(async () => { release?.(); });
    expect(await screen.findByRole('heading', { level: 1, name: 'W-9 signed' })).toBeTruthy();
    expect(calls.filter((call) => call.request === 'POST /employee/w9/sign')).toHaveLength(1);
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('still hides the number in a browser that cannot draw a text box as dots', async () => {
    vi.stubGlobal('CSS', { supports: () => false });
    api(openOnline);
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    await fillToNumberStep(user);
    await user.click(screen.getByRole('radio', { name: 'Social Security number (SSN)' }));
    const number = screen.getByLabelText('Social Security number') as HTMLInputElement;
    expect(number.type).toBe('password');
    await user.type(number, '899431010');
    await user.click(screen.getByRole('button', { name: 'Show number' }));
    expect(number.type).toBe('text');
    expect(number.value).toBe('899431010');
    await user.click(screen.getByRole('button', { name: 'Hide number' }));
    expect(number.type).toBe('password');
  });

  it('keeps a pasted number whole, spaces and all, and hides it again after the step', async () => {
    const calls = api(openOnline);
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    await fillToNumberStep(user);
    await user.click(screen.getByRole('radio', { name: 'Social Security number (SSN)' }));
    const number = screen.getByLabelText('Social Security number') as HTMLInputElement;
    await user.click(number);
    await user.paste('  899 43 1010  ');
    expect(number.value).toBe('899431010');

    const toggle = screen.getByRole('button', { name: 'Show number' });
    await user.click(toggle);
    expect(screen.getByRole('button', { name: 'Hide number' }).getAttribute('aria-pressed')).toBe('true');
    expect(number.closest('.emp-field')?.classList.contains('emp-field-masked')).toBe(false);
    expect(screen.getByLabelText('Social Security number')).toBe(number);
    expect(number.getAttribute('aria-describedby')).toContain('w9-tin-hint');
    expect(document.getElementById('w9-tin-hint')?.textContent).toContain('Shown as you type.');

    await user.click(screen.getByRole('button', { name: 'Continue' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
    expect(record(record(calls.find((call) => call.request === 'POST /employee/w9/check_tin')?.body).w9).tin).toBe('899431010');
    await user.click(screen.getByRole('button', { name: 'Back' }));
    const again = await screen.findByLabelText('Social Security number');
    expect(again.closest('.emp-field')?.classList.contains('emp-field-masked')).toBe(true);
    expect(screen.getByRole('button', { name: 'Show number' }).getAttribute('aria-pressed')).toBe('false');
  });

  it('clears the number when the tax classification changes or the person says they are not a U.S. person', async () => {
    const calls = api(openOnline);
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
    await user.type(screen.getByRole('textbox', { name: /Line 1 · Name/ }), 'Fictional Corp');
    await user.click(screen.getByRole('radio', { name: 'C corporation' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.type(await screen.findByRole('textbox', { name: /Line 5 · Street address/ }), '100 Marine Corps Dr');
    await user.type(screen.getByRole('textbox', { name: /Line 6 · City or town/ }), 'Hagatna');
    await user.type(screen.getByRole('textbox', { name: /ZIP code/ }), '96910');
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.click(await screen.findByRole('radio', { name: 'Employer identification number (EIN)' }));
    await user.type(screen.getByLabelText('EIN'), '99-1234567');
    await user.click(screen.getByRole('button', { name: 'Back' }));
    await user.click(await screen.findByRole('button', { name: 'Back' }));
    // Still an EIN either way, but the number goes with the old classification.
    await user.click(await screen.findByRole('radio', { name: 'S corporation' }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.click(await screen.findByRole('button', { name: 'Continue' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your taxpayer number' })).toBeTruthy();
    expect((screen.getByRole('radio', { name: 'Employer identification number (EIN)' }) as HTMLInputElement).checked).toBe(true);
    expect((screen.getByLabelText('EIN') as HTMLInputElement).value).toBe('');

    await user.type(screen.getByLabelText('EIN'), '99-1234567');
    await user.keyboard('{Enter}');
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: "No, I'm a foreign person or a foreign business" }));
    await user.click(screen.getByRole('radio', { name: "Yes, I'm a U.S. citizen or other U.S. person" }));
    await user.click(screen.getByRole('button', { name: 'Confirm it’s you and review' }));
    await waitFor(() => expect(calls.some((call) => call.request === 'POST /employee/w9/preview')).toBe(true));
    const preview = calls.filter((call) => call.request === 'POST /employee/w9/preview');
    expect(preview.every((call) => record(record(call.body).w9).tin === '')).toBe(true);
  });

  it('says line 3b from the side that has the foreign partners, for a partnership, an LLC taxed as one, and a trust', async () => {
    api(openOnline);
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
    const tail = "has foreign partners, owners or beneficiaries, and I'm giving this form to another partnership, trust or estate it owns part of.";
    await user.click(screen.getByRole('radio', { name: 'Partnership' }));
    expect(screen.getByRole('checkbox', { name: `Line 3b · My partnership ${tail}` })).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: 'Trust/estate' }));
    expect(screen.getByRole('checkbox', { name: `Line 3b · My trust or estate ${tail}` })).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: 'Limited liability company (LLC)' }));
    await user.selectOptions(screen.getByLabelText('LLC tax classification'), 'P');
    expect(screen.getByRole('checkbox', { name: `Line 3b · My LLC (taxed as a partnership) ${tail}` })).toBeTruthy();
    expect(screen.queryByText(/I own part of, and it has foreign/)).toBeNull();
  });

  it('says the number looks like an ITIN and switches with one tap, keeping what was typed', async () => {
    const itin = '900-70-1234';
    const calls = api(openOnline, { checkTin: (body) => (body.tin_type === 'ssn'
      ? Response.json({ error: 'This looks like an ITIN. A Social Security number never starts with 9.', code: 'w9_ssn_area_nine', details: { tin: ['This looks like an ITIN. A Social Security number never starts with 9.'] } }, { status: 422 })
      : Response.json({ data: { ok: true } })) });
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' });
    await fillToNumberStep(user);
    expect(screen.getByText(/the number the IRS gives people who can't get a Social Security number/)).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: 'Social Security number (SSN)' }));
    await user.type(screen.getByLabelText('Social Security number'), itin);
    await user.keyboard('{Enter}');
    expect(await screen.findByText(/This looks like an ITIN\. A Social Security number never starts with 9\./)).toBeTruthy();

    await user.click(screen.getByRole('button', { name: "It's an ITIN. Keep my number." }));
    expect((screen.getByRole('radio', { name: /ITIN/ }) as HTMLInputElement).checked).toBe(true);
    const number = document.getElementById('w9-tin') as HTMLInputElement;
    expect(number.value).toBe(itin);
    expect(document.activeElement).toBe(number);
    expect(screen.queryByText(/This looks like an ITIN/)).toBeNull();
    await user.keyboard('{Enter}');
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
    // As an SSN it was refused; it went on only as an ITIN.
    expect(calls.filter((call) => call.request === 'POST /employee/w9/check_tin').map((call) => record(record(call.body).w9).tin_type)).toEqual(['ssn', 'itin']);
  });

  it('offers no switch for a Social Security number refused for another reason', async () => {
    api(openOnline, { checkTin: () => Response.json({ error: 'Check the 4th and 5th digits.', code: 'w9_ssn_group_zero', details: { tin: ['Check the 4th and 5th digits.'] } }, { status: 422 }) });
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' });
    await fillToNumberStep(user);
    await user.click(screen.getByRole('radio', { name: 'Social Security number (SSN)' }));
    await user.type(screen.getByLabelText('Social Security number'), '899-00-1010');
    await user.keyboard('{Enter}');
    expect(await screen.findByText('Check the 4th and 5th digits.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /It's an ITIN/ })).toBeNull();
  });

  it('starts line 1 with the name on their record, and asks once about a very different one without stopping them', async () => {
    api(openOnline, { nameOnRecord: 'Elliot Fictional' });
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    const name = await screen.findByRole('textbox', { name: /Line 1 · Name/ }) as HTMLInputElement;
    expect(name.value).toBe('Elliot Fictional');
    await user.clear(name);
    await user.type(name, 'Ell');
    await user.click(screen.getByRole('radio', { name: /^Individual/ }));
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    expect(screen.getByTestId('w9-name-question').textContent).toContain('Is this your full legal name?Coral Kitchen has you as Elliot Fictional.');
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your address' })).toBeTruthy();
    // Asked once: going back and on again doesn't ask again.
    await user.click(screen.getByRole('button', { name: 'Back' }));
    await user.click(await screen.findByRole('button', { name: 'Continue' }));
    expect(await screen.findByRole('heading', { level: 1, name: 'Your address' })).toBeTruthy();
  });

  it.each([
    ['Elliot Fictional', 'Elliot Fictional', false], ['FICTIONAL, Elliot R.', 'Elliot Fictional', false], ['Eliot Fictionál Jr', 'Eliot Fictional', false],
    ['Elliot', 'Elliot Fictional', true], ['Coral Design', 'Elliot Fictional', true], ['Anything', null, false], ['', 'Elliot Fictional', false],
  ])('treats "%s" against "%s" on record as different: %s', (typed, onRecord, differs) => {
    expect(w9NameDiffers(typed, onRecord)).toBe(differs);
  });

  it('uses the March 2024 wording in its hints', async () => {
    api(openOnline);
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
    expect(screen.getByText(/The codes apply only to certain entities, not individuals/)).toBeTruthy();
    expect(screen.getByTestId('w9-fatca-help').textContent).toContain('apply only to certain entities with such accounts, not individuals');
    expect(screen.queryByText(/certain organizations/)).toBeNull();
    await user.click(screen.getByRole('radio', { name: 'Trust/estate' }));
    await user.type(screen.getByRole('textbox', { name: /Line 1 · Name/ }), 'Fictional Family Trust');
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.type(await screen.findByRole('textbox', { name: /Line 5 · Street address/ }), '100 Marine Corps Dr');
    await user.type(screen.getByRole('textbox', { name: /Line 6 · City or town/ }), 'Hagatna');
    await user.type(screen.getByRole('textbox', { name: /ZIP code/ }), '96910');
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    expect(await screen.findByText('With the classification you chose on line 3a, the number is an EIN.')).toBeTruthy();
    expect(screen.queryByText(/is a business/)).toBeNull();
    await user.click(screen.getByRole('radio', { name: 'Employer identification number (EIN)' }));
    await user.type(screen.getByLabelText('EIN'), '99-1234567');
    await user.keyboard('{Enter}');
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
    expect(screen.getByText(/U\.S\. persons include U\.S\. citizens and resident aliens, partnerships, corporations, companies and associations created or organized in the United States/)).toBeTruthy();
    expect(screen.getByText(/because I failed to report all interest or dividends on my tax return/)).toBeTruthy();
  });

  it('lets a screen reader hear that item 2 is crossed out, and says so on the certify and sign steps', async () => {
    api(openOnline);
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    await fillToNumberStep(user);
    await numberToCertify(user);
    expect(screen.queryByTestId('w9-item2-note')).toBeNull();
    await user.click(screen.getByRole('checkbox', { name: /currently subject to backup withholding/ }));
    const struck = screen.getByTestId('w9-certification').querySelector('s');
    expect(struck?.textContent).toMatch(/^Crossed out: I am not subject to backup withholding/);
    expect(struck?.querySelector('.sr-only')?.textContent).toBe('Crossed out: ');
    expect(screen.getByTestId('w9-item2-note').textContent).toBe('Item 2 above is crossed out on your signed Form W-9.');
    await certifyToSign(user);
    expect(screen.getByTestId('w9-certification').querySelector('s .sr-only')?.textContent).toBe('Crossed out: ');
    expect(screen.getByTestId('w9-item2-note')).toBeTruthy();
  });

  it('shows everything entered on the review, and ties a step 1 refusal to its field', async () => {
    let refuseClassification = true;
    api(openOnline, {
      preview: () => {
        if (refuseClassification) {
          refuseClassification = false;
          const message = 'Describe the classification.';
          return Response.json({ error: message, code: 'invalid', details: { line3a_tax_classification: [message] } }, { status: 422 });
        }
        return Response.json({ data: {
          canonical_payload: {
            line1_name: 'Fictional Partners', line3a_tax_classification: 'partnership', line3b_foreign_partners: true,
            line4_exempt_payee_code: '5', line4_fatca_exemption_code: 'C', line5_address: '100 Marine Corps Dr', line6_city: 'Hagatna',
            line6_state: 'GU', line6_zip: '96910', line7_account_numbers: 'Vendor 0042', tin_type: 'ein', tin_last4: '4567',
          },
          payload_sha256: 'b'.repeat(64), preview_token: 'p'.repeat(43), masked_tin: '**-***4567',
          ceremony: { id: 7, certification_text: CERTIFICATION, program_notice: NOTICE, digest: 'a'.repeat(64), status: 'approved' },
        } });
      },
    });
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
    await user.type(screen.getByRole('textbox', { name: /Line 1 · Name/ }), 'Fictional Partners');
    await user.click(screen.getByRole('radio', { name: 'Partnership' }));
    await user.click(screen.getByRole('checkbox', { name: /Line 3b/ }));
    await user.type(screen.getByRole('textbox', { name: /Exempt payee code/ }), '5');
    await user.type(screen.getByRole('textbox', { name: /FATCA exemption code/ }), 'C');
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.type(await screen.findByRole('textbox', { name: /Line 5 · Street address/ }), '100 Marine Corps Dr');
    await user.type(screen.getByRole('textbox', { name: /Line 6 · City or town/ }), 'Hagatna');
    await user.type(screen.getByRole('textbox', { name: /ZIP code/ }), '96910');
    await user.type(screen.getByRole('textbox', { name: /Line 7 · Account numbers/ }), 'Vendor 0042');
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.click(await screen.findByRole('radio', { name: 'Employer identification number (EIN)' }));
    await user.type(screen.getByLabelText('EIN'), '99-1234567');
    await user.keyboard('{Enter}');
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
    await user.click(screen.getByRole('radio', { name: "Yes, I'm a U.S. citizen or other U.S. person" }));
    await user.click(screen.getByRole('button', { name: 'Confirm it’s you and review' }));

    // Refused on step 1: the reason is read with the classification choices.
    expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
    const group = document.querySelector('[data-w9-field="line3a_tax_classification"]') as HTMLElement;
    await waitFor(() => expect(group.getAttribute('aria-describedby')).toContain('w9-line3a-error'));
    expect(document.getElementById('w9-line3a-error')?.textContent).toBe('Describe the classification.');

    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.click(await screen.findByRole('button', { name: 'Continue' }));
    await user.clear(await screen.findByLabelText('EIN'));
    await user.type(screen.getByLabelText('EIN'), '99-1234567');
    await user.keyboard('{Enter}');
    await certifyToSign(user);
    const review = within(screen.getByTestId('w9-review'));
    expect(review.getByText('Line 3b foreign partners, owners or beneficiaries').nextElementSibling?.textContent).toBe('Yes, checked');
    expect(review.getByText('Line 4 exempt payee code').nextElementSibling?.textContent).toBe('5');
    expect(review.getByText('Line 4 FATCA exemption code').nextElementSibling?.textContent).toBe('C');
    expect(review.getByText('Line 7 account numbers').nextElementSibling?.textContent).toBe('Vendor 0042');
  });

  it('shows the Other description on the review', async () => {
    api(openOnline, {
      preview: () => Response.json({ data: {
        canonical_payload: { line1_name: 'Fictional Club', line3a_tax_classification: 'other', line3a_other_description: 'Unincorporated club',
          line5_address: '1 Example St', line6_city: 'Hagatna', line6_state: 'GU', line6_zip: '96910', tin_type: 'ein', tin_last4: '4567' },
        payload_sha256: 'b'.repeat(64), preview_token: 'p'.repeat(43), masked_tin: '**-***4567',
        ceremony: { id: 7, certification_text: CERTIFICATION, program_notice: NOTICE, digest: 'a'.repeat(64), status: 'approved' },
      } }),
    });
    const user = userEvent.setup();
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
    await user.type(screen.getByRole('textbox', { name: /Line 1 · Name/ }), 'Fictional Club');
    await user.click(screen.getByRole('radio', { name: 'Other' }));
    await user.type(screen.getByRole('textbox', { name: /Describe the other classification/ }), 'Unincorporated club');
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.type(await screen.findByRole('textbox', { name: /Line 5 · Street address/ }), '1 Example St');
    await user.type(screen.getByRole('textbox', { name: /Line 6 · City or town/ }), 'Hagatna');
    await user.type(screen.getByRole('textbox', { name: /ZIP code/ }), '96910');
    await user.click(screen.getByRole('button', { name: 'Continue' }));
    await user.click(await screen.findByRole('radio', { name: 'Employer identification number (EIN)' }));
    await user.type(screen.getByLabelText('EIN'), '99-1234567');
    await user.keyboard('{Enter}');
    expect(await screen.findByRole('heading', { level: 1, name: 'The statements you sign' })).toBeTruthy();
    await certifyToSign(user);
    expect(screen.getByTestId('w9-review').textContent).toContain('Other: Unincorporated club');
  });
});
