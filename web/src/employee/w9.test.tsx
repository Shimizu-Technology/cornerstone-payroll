// @vitest-environment jsdom
// Piece 3b: a contractor sees a waiting W-9 on Home and in Tax forms, and signs
// it in the app with the tax number on its own step. Fictional people only.
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { parseContext } from './contracts';
import { W9_CLASSIFICATIONS, w9Line3bApplies, w9TinTypesFor, type W9Answers } from './w9-contracts';

const terms = {
  version: '2026-12-11.terms-v2.privacy-static', title: 'Employee App Terms',
  terms_url: '/legal/terms/2', privacy_url: '/privacy', accepted: true,
};
const NUMBER = '899-43-1010';
const CERTIFICATION = 'Under penalties of perjury, I certify that:\n1. The number shown on this form is my correct taxpayer identification number; and\n2. I am not subject to backup withholding; and\n3. I am a U.S. citizen or other U.S. person (defined below); and\n4. The FATCA code(s) entered on this form (if any) indicating that I am exempt from FATCA reporting is correct.';
const NOTICE = 'When you select Sign Form W-9, you are making the Part II certification above under penalties of perjury.';

interface Call { request: string; body: unknown }

function api(context: Record<string, unknown>, options: { checkTin?: (body: Record<string, unknown>) => Response; preview?: () => Response } = {}) {
  const calls: Call[] = [];
  vi.stubGlobal('fetch', vi.fn<typeof fetch>(async (input, init) => {
    const url = new URL(String(input), 'http://localhost');
    const request = `${init?.method ?? 'GET'} ${url.pathname.replace(/^\/api\/v1/, '')}`;
    const body: unknown = init?.body ? JSON.parse(String(init.body)) : null;
    calls.push({ request, body });
    if (request === 'GET /employee/links') return Response.json({ links: [{ id: 42, company_name: 'Coral Kitchen', status: 'active' }] });
    if (request === 'GET /employee/context') {
      return Response.json({ first_name: 'Elliot', worker_type: '1099', features: { stubs: true, tax_forms: true }, terms, ...context });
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
      return Response.json({ data: { submission_id: 1, received_on: '2026-12-29', tin_type: 'ssn', masked_tin: '***-**-1010',
        backup_withholding_item2_struck: false, applied_for: false, status: 'pending' } }, { status: 201 });
    }
    if (request.startsWith('GET /employee/')) return Response.json({});
    return new Response(null, { status: 404 });
  }));
  return calls;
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

function everythingStored(): string {
  return JSON.stringify({ local: { ...localStorage }, session: { ...sessionStorage }, url: window.location.href, history: window.history.state });
}

describe('signing the W-9 in the app', () => {
  const openOnline = { w9_request: { state: 'open', requested_on: '2026-12-28', can_sign_online: true } };

  it('explains line 2 and FATCA in plain words, and never picks a tax classification', async () => {
    api(openOnline);
    window.history.pushState({}, '', '/taxes/w9');
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Your name and tax classification' })).toBeTruthy();
    expect(screen.getByTestId('w9-disregarded-help').textContent).toContain('a business with one owner, such as a one-owner LLC, that isn\'t a corporation');
    expect(screen.getByText(/Most people leave it blank\.$/, { selector: '#w9-line2-hint' })).toBeTruthy();
    expect(screen.getByTestId('w9-fatca-help').textContent).toContain('If this form isn\'t for an account outside the United States, you can leave it blank.');
    expect(screen.getByText("Choose one. This app can't tell you which one is yours.", { exact: false })).toBeTruthy();
    for (const option of W9_CLASSIFICATIONS) expect((screen.getByRole('radio', { name: option.label }) as HTMLInputElement).checked).toBe(false);
  });

  it('checks the number on its own step with the server, shows its plain reason, and finishes by keyboard', async () => {
    const reason = 'The 4th and 5th digits of a Social Security number are never 00. Check them.';
    const calls = api(openOnline, {
      checkTin: (body) => (String(body.tin).includes('-00-')
        ? Response.json({ error: reason, code: 'w9_ssn_group_zero', details: { tin: [reason] } }, { status: 422 })
        : Response.json({ data: { ok: true } })),
    });
    const user = userEvent.setup();
    render(<EmployeeApp />);
    await user.click(await screen.findByRole('link', { name: 'Fill out your W-9' }));
    await fillToNumberStep(user);

    await user.click(screen.getByRole('radio', { name: 'Social Security number (SSN)' }));
    const number = screen.getByLabelText('Social Security number') as HTMLInputElement;
    expect(number.type).toBe('password');
    expect(number.autocomplete).toBe('off');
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
});
