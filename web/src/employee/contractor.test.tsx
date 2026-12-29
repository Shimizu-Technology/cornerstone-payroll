// @vitest-environment jsdom
// A 1099 contractor in the employee app (Leon, Dec 22 2026): set up like an
// employee, but the app says they're a contractor, that nothing is withheld,
// and that their 1099-NEC (not a W-2GU) will come later. Fictional people only.
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterAll, afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.hoisted(() => {
  vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', '');
});

import EmployeeApp from '../EmployeeApp';
import { HIDE_AMOUNTS_KEY } from './preferences';

// pdf.js doesn't run in jsdom: the phone's PDF screen gets a stand-in that names the PDF it was given.
vi.mock('@/components/documents/PdfPreview', () => ({
  PdfDocumentView: ({ blob }: { blob: Blob | null }) => <div data-testid="pdf-pages">{blob ? `PDF of ${blob.size} bytes` : 'no PDF'}</div>,
}));

const STATEMENT = {
  id: 701,
  pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
  check_date: '2026-11-20',
  gross_pay: '500.00',
  net_pay: '500.00',
  total_hours: null,
  payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-11-20', check_number_last4: null },
  pdf_available: true,
  corrected: false,
};

// What PayStubGenerator gives a contractor: a Contract Fee line and no tax rows.
const DETAIL = {
  ...STATEMENT,
  earnings: [{ label: 'Contract Fee', hours: null, rate: '500.00', amount: '500.00', ytd: '6000.00', kind: 'regular' }],
  taxes: [],
  deductions: [],
  other_pay: [],
  ytd: { gross: '6000.00', net: '6000.00' },
  note: null,
  earlier_versions: [],
};

function routes(workerType: 'w2' | '1099', overrides: Record<string, () => Response> = {}): ReturnType<typeof vi.fn<typeof fetch>> {
  const table: Record<string, () => Response> = {
    '/employee/links': () => Response.json({ links: [{ id: 42, company_name: 'Harbor Finch Kitchen', status: 'active' }] }),
    '/employee/context': () => Response.json({
      first_name: 'Casey', status: 'active', worker_type: workerType, w2_delivery: 'mailed',
      features: { stubs: true, tax_forms: true, profile_requests: false, delivery_consent: true },
    }),
    '/employee/statements': () => Response.json({ statements: [STATEMENT], years: [2026], next_page: null }),
    '/employee/statements/701': () => Response.json(DETAIL),
    '/employee/tax_forms': () => Response.json({ tax_forms: [] }),
    '/employee/delivery_consents': () => Response.json({ items: [] }),
    '/employee/job': () => Response.json({
      job: { employer_name: 'Harbor Finch Kitchen', role: 'Graphic design', department: null, worker_type: workerType,
        pay_frequency: 'biweekly', start_date: '2026-01-05', payment_method: 'direct_deposit', pay: null },
    }),
    ...overrides,
  };
  return vi.fn<typeof fetch>(async (input) => {
    const path = new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, '');
    const handler = table[path];
    return handler ? handler() : new Response(null, { status: 404 });
  });
}

function calledPaths(fetchMock: ReturnType<typeof vi.fn<typeof fetch>>): string[] {
  return fetchMock.mock.calls.map(([input]) => new URL(String(input), 'http://localhost').pathname.replace(/^\/api\/v1/, ''));
}

beforeEach(() => {
  sessionStorage.setItem('employee-dev-preview-signed-in', 'true');
});

afterEach(() => {
  cleanup();
  sessionStorage.clear();
  localStorage.clear();
  vi.unstubAllGlobals();
});

afterAll(() => {
  vi.unstubAllEnvs();
});

describe('a contractor in the employee app', () => {
  it('says on Home that they are a contractor and that no taxes are withheld', async () => {
    window.history.pushState({}, '', '/');
    vi.stubGlobal('fetch', routes('1099'));
    render(<EmployeeApp />);
    expect(await screen.findByText('Graphic design · Contractor (1099)')).toBeTruthy();
    const latest = await screen.findByRole('region', { name: 'Latest pay' });
    expect(await within(latest).findByText('No taxes are withheld from contractor payments.')).toBeTruthy();
    // One year total, named as the PDF names it (round 1, I1 and I2).
    expect(await screen.findByText('Paid this year')).toBeTruthy();
    expect(screen.queryByText(/Pay before taxes/)).toBeNull();
  });

  it('shows a pay stub with the contract fee, no tax table and the no-tax note', async () => {
    window.history.pushState({}, '', '/pay/701');
    vi.stubGlobal('fetch', routes('1099'));
    render(<EmployeeApp />);
    const stub = await screen.findByRole('article');
    expect(await within(stub).findByText('Contract Fee')).toBeTruthy();
    expect(within(stub).getByText('No taxes are withheld from contractor payments.')).toBeTruthy();
    // The earnings table says Total pay; This year so far has one "Paid this year".
    expect(within(stub).getAllByText('Total pay')).toHaveLength(1);
    expect(within(stub).getByText('Paid this year')).toBeTruthy();
    expect(within(stub).queryByText('Taxes')).toBeNull();
    expect(within(stub).queryByText(/Pay before taxes/)).toBeNull();
  });

  it('shows no "0 hours" on a flat-fee payment, on Home, the list or the stub', async () => {
    const flat = { ...STATEMENT, total_hours: '0.00' };
    const overrides = {
      '/employee/statements': () => Response.json({ statements: [flat], years: [2026], next_page: null }),
      '/employee/statements/701': () => Response.json({ ...DETAIL, total_hours: '0.00' }),
    };
    window.history.pushState({}, '', '/');
    vi.stubGlobal('fetch', routes('1099', overrides));
    render(<EmployeeApp />);
    const latest = await screen.findByRole('region', { name: 'Latest pay' });
    expect(await within(latest).findByText('No taxes are withheld from contractor payments.')).toBeTruthy();
    expect(screen.queryByText(/\b0 hours\b/)).toBeNull();
    cleanup();

    window.history.pushState({}, '', '/pay/701');
    vi.stubGlobal('fetch', routes('1099', overrides));
    render(<EmployeeApp />);
    const stub = await screen.findByRole('article');
    expect(await within(stub).findByText('Contract Fee')).toBeTruthy();
    expect(screen.queryByText(/\b0 hours\b/)).toBeNull();
  });

  it('keeps the hours on a contractor payment that has hours', async () => {
    const hourly = { ...STATEMENT, total_hours: '12.50' };
    window.history.pushState({}, '', '/pay/701');
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/statements': () => Response.json({ statements: [hourly], years: [2026], next_page: null }),
      '/employee/statements/701': () => Response.json({ ...DETAIL, total_hours: '12.50' }),
    }));
    render(<EmployeeApp />);
    const stub = await screen.findByRole('article');
    expect(await within(stub).findByText('12.5 hours')).toBeTruthy();
  });

  it('shows where a 1099-NEC goes in Tax forms without promising one, with no W-2GU, W-4 or W-2GU paperless choice', async () => {
    window.history.pushState({}, '', '/taxes');
    const fetchMock = routes('1099');
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { level: 1, name: 'Tax forms' })).toBeTruthy();
    expect(await screen.findByText('No tax forms here yet')).toBeTruthy();
    expect(screen.getByText(/Not every contractor gets a 1099-NEC\./)).toBeTruthy();
    expect(screen.queryByText(/W-2GU/)).toBeNull();
    expect(screen.queryByText(/W-4/)).toBeNull();
    // The list is read, so a posted 1099-NEC shows once it's issued.
    expect(calledPaths(fetchMock)).toContain('/employee/tax_forms');
  });

  it('lists a posted 1099-NEC in place of the placeholder, and a withdrawn one as being corrected', async () => {
    window.history.pushState({}, '', '/taxes');
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/tax_forms': () => Response.json({ tax_forms: [
        { id: '91', tax_year: 2026, kind: 'form_1099_nec', status: 'posted', corrected: false, pdf_available: true, amounts: { box1: '3000.00' } },
        { id: '90', tax_year: 2025, kind: 'form_1099_nec', status: 'withdrawn', corrected: false, pdf_available: false },
      ] }),
    }));
    render(<EmployeeApp />);
    expect(await screen.findByRole('heading', { name: '2026 1099-NEC' })).toBeTruthy();
    // The posted copy's Box 1, beside Download; nothing withheld, so no Box 4.
    const amounts = screen.getByLabelText('Amounts on your 2026 1099-NEC');
    expect([...amounts.querySelectorAll('dt')].map((term) => term.textContent)).toEqual(['What you were paid (Box 1)']);
    expect(screen.queryByLabelText('Amounts on your 2025 1099-NEC')).toBeNull();
    expect(screen.getByRole('button', { name: /Download 1099-NEC/ })).toBeTruthy();
    expect(screen.getByText('Your 2026 Form 1099-NEC. It shows what you were paid as a contractor.')).toBeTruthy();
    expect(screen.getByRole('heading', { name: '2025 1099-NEC' })).toBeTruthy();
    expect(screen.getByText('A corrected form is being prepared')).toBeTruthy();
    // A withdrawn 1099-NEC isn't reposted in the app; the corrected one comes on paper.
    expect(screen.getByText('Your corrected 1099-NEC will be sent to you on paper. It replaces the earlier one.')).toBeTruthy();
    expect(screen.queryByText(/post it here/)).toBeNull();
    expect(screen.queryByText(/will be posted here|No tax forms here yet/)).toBeNull();
    expect(screen.queryByText(/W-2GU/)).toBeNull();
  });

  it('reads the list again on each visit, so a copy withdrawn since the last one shows as being corrected', async () => {
    window.history.pushState({}, '', '/taxes');
    let status = 'posted';
    const fetchMock = routes('1099', {
      '/employee/tax_forms': () => Response.json({ tax_forms: [
        { id: '91', tax_year: 2026, kind: 'form_1099_nec', status, corrected: false, pdf_available: status === 'posted' },
      ] }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    expect(await screen.findByRole('button', { name: /Download 1099-NEC/ })).toBeTruthy();

    // Staff withdraw the copy while the contractor is elsewhere in the app.
    status = 'withdrawn';
    const nav = screen.getByRole('navigation', { name: 'Main' });
    await userEvent.click(within(nav).getByRole('link', { name: 'Home' }));
    await userEvent.click(within(nav).getByRole('link', { name: 'Tax forms' }));
    expect(await screen.findByText('A corrected form is being prepared')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Download 1099-NEC/ })).toBeNull();
    expect(calledPaths(fetchMock).filter((path) => path === '/employee/tax_forms')).toHaveLength(2);
  });

  it('shows the placeholder without asking for forms while the app\'s tax forms are off', async () => {
    window.history.pushState({}, '', '/taxes');
    const fetchMock = routes('1099', {
      '/employee/context': () => Response.json({
        first_name: 'Casey', status: 'active', worker_type: '1099', w2_delivery: 'mailed',
        features: { stubs: true, tax_forms: false, profile_requests: false, delivery_consent: false },
      }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    // No form is promised: the server sent no year for one (paid under the threshold, or not at all).
    expect(await screen.findByText('A 1099-NEC comes on paper')).toBeTruthy();
    expect(screen.getByText(/Not every contractor gets one\./)).toBeTruthy();
    expect(screen.queryByText(/comes too/)).toBeNull();
    expect(screen.getByTestId('nec-paper-line').textContent).toMatch(/^To find out how it reaches you, ask /);
    expect(screen.queryByText(/No taxes are withheld/)).toBeNull();
    expect(calledPaths(fetchMock)).not.toContain('/employee/tax_forms');
  });

  it('says My info uses the address for a 1099-NEC, not a W-2', async () => {
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/context': () => Response.json({
        first_name: 'Casey', status: 'active', worker_type: '1099', w2_delivery: 'mailed',
        features: { stubs: true, tax_forms: true, profile_requests: true, delivery_consent: true },
      }),
      '/employee/profile': () => Response.json({
        legal_name: 'Casey Synthetic', email: 'casey@example.net', email_verified: true, phone: null, phone_confirmed: false,
        address: { address_line1: '100 Example Rd', address_line2: null, city: 'Tamuning', state: 'GU', zip: '96913' },
        payment_method: 'direct_deposit', emergency_contacts: [], address_request: null, other_request_pending: false,
      }),
    }));
    render(<EmployeeApp />);
    expect(await screen.findByText('Used for payments, your 1099-NEC and other tax and work documents.')).toBeTruthy();
    expect(screen.queryByText(/W-2/)).toBeNull();
  });

  // A W-2GU consent from months as an employee (StatusPresenter.kinds_for
  // lists it only then): its status and Withdraw show, never a consent or
  // keep-paper form, which the API would refuse.
  function consentItem(kind: 'pay_statements' | 'w2gu', status: 'not_consented' | 'consented' | 'withdrawn') {
    const title = kind === 'w2gu' ? 'Electronic Form W-2GU Delivery Consent' : 'Electronic Pay Statement Delivery Consent';
    return {
      kind, status,
      active_consent: status === 'consented'
        ? { id: 12, disclosure_version: 'v1', disclosure_digest: 'b'.repeat(64), given_at: '2026-05-01T10:00:00Z',
          method: 'employee_portal_pdf_verified', matches_current_disclosure: true }
        : null,
      last_withdrawn_at: status === 'withdrawn' ? '2026-11-25T11:15:00Z' : null,
      disclosure: { version: 'v1', title, text: 'Paper copy unless you consent.', digest: 'b'.repeat(64),
        published_at: '2026-01-01T00:00:00Z', draft_marker: false },
      requires_access_proof: kind === 'w2gu', email_notice_locked_on: false, paper_continues: true, electronic_only_ready: false,
    };
  }

  async function myInfoWithConsents(consents: unknown[]): Promise<void> {
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/delivery_consents': () => Response.json({ paper_delivery_continues: true, consents }),
    }));
    render(<EmployeeApp />);
    await screen.findByRole('region', { name: 'Electronic pay statements' });
  }

  it('shows a leftover W-2GU consent with Withdraw, but no consent form', async () => {
    await myInfoWithConsents([consentItem('pay_statements', 'not_consented'), consentItem('w2gu', 'consented')]);
    const card = screen.getByRole('region', { name: 'Electronic Form W-2GU' });
    expect(within(card).getByRole('button', { name: 'Switch back to paper (withdraw consent)' })).toBeTruthy();
    expect(within(card).queryByRole('button', { name: 'Consent to electronic Form W-2GU' })).toBeNull();
    expect(within(card).queryByRole('button', { name: /Keep paper/ })).toBeNull();
    // Pay statements still offer the form, as for anyone.
    expect(within(screen.getByRole('region', { name: 'Electronic pay statements' })).getByRole('button', { name: /Keep paper/ })).toBeTruthy();
  });

  it('shows a withdrawn leftover W-2GU consent as withdrawn, with no form to consent again', async () => {
    await myInfoWithConsents([consentItem('pay_statements', 'not_consented'), consentItem('w2gu', 'withdrawn')]);
    const card = screen.getByRole('region', { name: 'Electronic Form W-2GU' });
    expect(within(card).getByText(/You withdrew electronic consent on/)).toBeTruthy();
    expect(within(card).queryByRole('button', { name: 'Consent to electronic Form W-2GU' })).toBeNull();
    expect(within(card).queryByRole('button', { name: /Keep paper/ })).toBeNull();
    expect(within(card).queryByRole('button', { name: 'Switch back to paper (withdraw consent)' })).toBeNull();
  });

  it('shows no W-2GU card to a contractor with no W-2GU record', async () => {
    await myInfoWithConsents([consentItem('pay_statements', 'not_consented')]);
    expect(screen.queryByRole('region', { name: 'Electronic Form W-2GU' })).toBeNull();
  });

  it('keeps the W-2 wording for an employee', async () => {
    window.history.pushState({}, '', '/pay/701');
    vi.stubGlobal('fetch', routes('w2', {
      '/employee/statements/701': () => Response.json({ ...DETAIL, earnings: [{ label: 'Regular', hours: '40.00', rate: '12.50', amount: '500.00', ytd: '6000.00', kind: 'regular' }] }),
    }));
    render(<EmployeeApp />);
    const stub = await screen.findByRole('article');
    expect(await within(stub).findByText('Regular')).toBeTruthy();
    expect(within(stub).queryByText('No taxes are withheld from contractor payments.')).toBeNull();
    expect(within(stub).getAllByText(/Pay before taxes/).length).toBeGreaterThan(0);
  });
});

describe('a contractor reads one year total and no manager (round 1, I1, I2 and I4)', () => {
  it('shows one "Paid this year" on Home and on the stub, with the same amount', async () => {
    localStorage.setItem(HIDE_AMOUNTS_KEY, 'false');
    window.history.pushState({}, '', '/');
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/statements/701': () => Response.json({ ...DETAIL, ytd: { gross: '6000.00', net: '5900.00' } }),
    }));
    render(<EmployeeApp />);
    const home = await screen.findByTestId('paid-this-year');
    expect(home.textContent).toBe('Paid this year$6,000.00');
    expect(screen.getByRole('region', { name: 'This year so far' }).textContent).not.toMatch(/Take-home pay|\$5,900/);
    cleanup();

    window.history.pushState({}, '', '/pay/701');
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/statements/701': () => Response.json({ ...DETAIL, ytd: { gross: '6000.00', net: '5900.00' } }),
    }));
    render(<EmployeeApp />);
    const stub = await screen.findByRole('article');
    expect((await within(stub).findByTestId('paid-this-year')).textContent).toBe('Paid this year$6,000.00');
  });

  it('shows one "Paid this year" row when the newest stub is a QuickBooks import with no year totals (review 1, point 6)', async () => {
    localStorage.setItem(HIDE_AMOUNTS_KEY, 'false');
    window.history.pushState({}, '', '/');
    const qb = { ...STATEMENT, id: 'qb-9', source: 'quickbooks', pdf_available: false, original_pdf: true };
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/statements': () => Response.json({ statements: [qb], years: [2026], next_page: null }),
      '/employee/statements/qb-9': () => Response.json({ ...DETAIL, ...qb, ytd: { gross: null, net: null } }),
    }));
    render(<EmployeeApp />);
    const rows = await screen.findByTestId('paid-this-year');
    expect(rows.children).toHaveLength(1);
    expect(rows.textContent).toBe('Paid this year—');
    expect(screen.getByRole('region', { name: 'This year so far' }).textContent).not.toMatch(/Take-home pay|Pay before taxes/);
  });

  it('keeps take-home and pay before taxes for an employee', async () => {
    localStorage.setItem(HIDE_AMOUNTS_KEY, 'false');
    window.history.pushState({}, '', '/');
    vi.stubGlobal('fetch', routes('w2'));
    render(<EmployeeApp />);
    const year = await screen.findByRole('region', { name: 'This year so far' });
    expect(await within(year).findByText('Take-home pay')).toBeTruthy();
    expect(within(year).getByText(/Pay before taxes/)).toBeTruthy();
    expect(screen.queryByTestId('paid-this-year')).toBeNull();
  });

  it('never says "manager" or "Employee" on Home or Help for a contractor', async () => {
    window.history.pushState({}, '', '/');
    vi.stubGlobal('fetch', routes('1099', { '/employee/help_contacts': () => Response.json({ contacts: [] }) }));
    render(<EmployeeApp />);
    await screen.findByRole('region', { name: 'Latest pay' });
    expect(document.querySelector('main')?.textContent).not.toMatch(/manager|Employee\b/);
    cleanup();

    window.history.pushState({}, '', '/help');
    vi.stubGlobal('fetch', routes('1099', { '/employee/help_contacts': () => Response.json({ contacts: [] }) }));
    render(<EmployeeApp />);
    expect(await screen.findByText('Ask Harbor Finch Kitchen.')).toBeTruthy();
    const user = userEvent.setup();
    await user.click(screen.getByText('Something on my pay stub looks wrong'));
    await user.click(screen.getByText('Why is my pay different this time?'));
    const main = document.querySelector('main')?.textContent ?? '';
    expect(main).toContain('Under Something looks wrong? it shows who to call, text or email, and what to have ready.');
    expect(main).not.toMatch(/manager|hours/i);
  });
});

describe('a contractor reads the company, not an employer (review 1, point 5)', () => {
  const job = (workerType: 'w2' | '1099') => () => Response.json({
    job: { employer_name: 'Harbor Finch Kitchen', role: 'Graphic design', department: null, worker_type: workerType,
      pay_frequency: 'biweekly', start_date: '2026-01-05', payment_method: 'direct_deposit', pay: null, employee_id: 'HF-0417' },
  });
  const profile = () => Response.json({
    legal_name: 'Casey Synthetic', email: 'casey@example.net', email_verified: true, phone: null, phone_confirmed: false,
    address: null, payment_method: 'direct_deposit', emergency_contacts: [], address_request: null, other_request_pending: false,
  });

  it('says Contractor pay in the header and Company and Contractor ID on My info', async () => {
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', routes('1099', { '/employee/job': job('1099'), '/employee/profile': profile }));
    render(<EmployeeApp />);
    // The loading card is replaced once the job loads: find the loaded one.
    const card = (await screen.findByText('Contractor ID')).closest('section') ?? document.body;
    expect(within(card as HTMLElement).getByText('Company')).toBeTruthy();
    expect(within(card as HTMLElement).getByText('Contractor ID')).toBeTruthy();
    expect(within(card as HTMLElement).getByText('HF-0417')).toBeTruthy();
    expect(card.textContent).not.toMatch(/Employer|Employee ID/);
    // The header line under the company name, shown from 600 px.
    expect(document.querySelector('.emp-brand-sub')?.textContent).toBe('Contractor pay');
    expect(document.querySelector('header')?.textContent).not.toMatch(/Employee/);
    // Sign-in & security opens before the session: the link tells it a contractor is asking (review 2, point 7).
    await userEvent.setup().click(within(await screen.findByRole('main')).getByRole('link', { name: 'Sign-in & security' }));
    expect(window.location.pathname).toBe('/security');
    expect((window.history.state as { usr?: unknown } | null)?.usr).toEqual({ contractor: true });
  });

  it('keeps Employer, Employee ID and Employee pay for an employee', async () => {
    window.history.pushState({}, '', '/my-info');
    vi.stubGlobal('fetch', routes('w2', { '/employee/job': job('w2'), '/employee/profile': profile }));
    render(<EmployeeApp />);
    expect(await screen.findByText('Employer')).toBeTruthy();
    expect(screen.getByText('Employee ID')).toBeTruthy();
    expect(document.querySelector('.emp-brand-sub')?.textContent).toBe('Employee pay');
  });
});

describe('a phone stub lists this year line by line (review 1, point 7)', () => {
  const EMPLOYEE_DETAIL = {
    ...DETAIL,
    gross_pay: '2000.00', net_pay: '1700.00',
    earnings: [
      { label: 'Salary', hours: null, rate: '52000.00', pay_basis: 'salary', amount: '2000.00', ytd: '44000.00', kind: 'salary' },
      { label: 'Bonus', hours: null, rate: null, amount: '0.00', ytd: '300.00', kind: 'bonus' },
    ],
    taxes: [{ label: 'Social Security', amount: '124.00', ytd: '2728.00', kind: 'social_security' }],
    deductions: [{ label: 'Health insurance', amount: '176.00', ytd: '3872.00' }],
    employer_contributions: [{ label: '401(k) Match', amount: '40.00', ytd: '880.00' }],
    ytd: { gross: '44300.00', net: '37400.00' },
  };

  // jsdom has no matchMedia: these are 390 px phones, where the This year column is hidden.
  beforeEach(() => {
    window.matchMedia = ((query: string) => ({
      matches: query.includes('max-width'), media: query,
      addEventListener: () => undefined, removeEventListener: () => undefined,
    })) as unknown as typeof window.matchMedia;
  });
  afterEach(() => {
    Reflect.deleteProperty(window, 'matchMedia');
  });
  const openSection = async () => {
    const section = await screen.findByTestId('ytd-by-line');
    // Closed, it holds only its summary, so no line label shows twice on the page.
    expect((section as HTMLDetailsElement).open).toBe(false);
    expect(section.querySelectorAll('section')).toHaveLength(0);
    await userEvent.setup().click(within(section).getByText('This year, line by line'));
    return section;
  };

  it('keeps it closed under the current amounts, with each line\'s year total and the salary rate', async () => {
    localStorage.setItem(HIDE_AMOUNTS_KEY, 'false');
    window.history.pushState({}, '', '/pay/701');
    vi.stubGlobal('fetch', routes('w2', { '/employee/statements/701': () => Response.json(EMPLOYEE_DETAIL) }));
    render(<EmployeeApp />);
    const section = await openSection();
    const group = (name: string) => within(section).getByRole('region', { name: `${name} this year` }).textContent;
    expect(group('Pay before taxes')).toBe('Pay before taxesSalary$44,000.00Bonus$300.00');
    expect(group('Taxes')).toBe('TaxesSocial Security$2,728.00');
    expect(group('Deductions')).toBe('DeductionsHealth insurance$3,872.00');
    expect(group('Paid by your employer')).toBe('Paid by your employer401(k) Match$880.00');
    // It comes after the current amounts, before the year's totals.
    const tables = document.querySelectorAll('.emp-stub-table');
    expect(tables[tables.length - 1].compareDocumentPosition(section) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    // The salary line names its rate, as the PDF's Rate column does.
    expect(screen.getByTestId('stub-line-rate').textContent).toBe('$52,000.00 a year');
  });

  it('shows a flat-fee contractor\'s rate, and hides every amount when amounts are hidden', async () => {
    window.history.pushState({}, '', '/pay/701');
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/statements/701': () => Response.json({ ...DETAIL, earnings: [{ ...DETAIL.earnings[0], pay_basis: 'contractor' }] }),
    }));
    render(<EmployeeApp />);
    const section = await openSection();
    expect(within(section).getByRole('region', { name: 'Total pay this year' }).textContent).toBe('Total payContract Fee$•••Amount hidden');
    expect(section.textContent).not.toContain('6,000');
    expect(screen.getByTestId('stub-line-rate').textContent).toBe('Rate $•••Amount hidden');
  });

  it('starts closed again on the next stub (review 2, point 5)', async () => {
    localStorage.setItem(HIDE_AMOUNTS_KEY, 'false');
    window.history.pushState({}, '', '/pay/701');
    const older = { ...STATEMENT, id: 702, pay_period: { ...STATEMENT.pay_period, start_date: '2026-10-18', end_date: '2026-10-31', pay_date: '2026-11-06' }, check_date: '2026-11-06' };
    vi.stubGlobal('fetch', routes('w2', {
      '/employee/statements': () => Response.json({ statements: [STATEMENT, older], years: [2026], next_page: null }),
      '/employee/statements/701': () => Response.json(EMPLOYEE_DETAIL),
      '/employee/statements/702': () => Response.json({ ...EMPLOYEE_DETAIL, ...older }),
    }));
    render(<EmployeeApp />);
    const section = await openSection();
    expect((section as HTMLDetailsElement).open).toBe(true);
    await userEvent.setup().click((await screen.findAllByRole('link', { name: /^Older:/ }))[0]);
    await screen.findAllByRole('link', { name: /^Newer:/ });
    const next = await screen.findByTestId('ytd-by-line');
    expect((next as HTMLDetailsElement).open).toBe(false);
    expect(next.querySelectorAll('section')).toHaveLength(0);
  });

  it('is left out on a wider screen, where the table has the This year column', async () => {
    Reflect.deleteProperty(window, 'matchMedia');
    window.history.pushState({}, '', '/pay/701');
    vi.stubGlobal('fetch', routes('w2'));
    render(<EmployeeApp />);
    await screen.findByRole('article');
    expect(screen.queryByTestId('ytd-by-line')).toBeNull();
  });
});

describe('the pay stub PDF on a phone (round 1, I2 and R1)', () => {
  afterEach(() => {
    Reflect.deleteProperty(window, 'matchMedia');
  });

  it('opens in the app as wide as the screen, with Back to pay stub and Download', async () => {
    // jsdom has no matchMedia: this one is a 390 px phone.
    window.matchMedia = ((query: string) => ({
      matches: query.includes('max-width: 1023.98px'), media: query,
      addEventListener: () => undefined, removeEventListener: () => undefined,
    })) as unknown as typeof window.matchMedia;
    window.history.pushState({}, '', '/pay/701?year=2026');
    vi.stubGlobal('fetch', routes('1099', {
      '/employee/statements/701/pdf': () => new Response('%PDF-1.4 stub', { headers: { 'Content-Type': 'application/pdf' } }),
    }));
    render(<EmployeeApp />);
    const user = userEvent.setup();
    const open = await screen.findByRole('link', { name: /Open PDF/ });
    expect(open.getAttribute('href')).toBe('/pay/701?year=2026&pdf=own');
    await user.click(open);
    expect(await screen.findByRole('heading', { level: 1, name: 'Pay stub PDF' })).toBeTruthy();
    expect((await screen.findByTestId('pdf-pages')).textContent).toBe('PDF of 13 bytes');
    expect(screen.getByTestId('stub-pdf-view').className).toContain('emp-pdf-bleed');
    expect(screen.getByRole('button', { name: /Download PDF/ })).toBeTruthy();
    await user.click(screen.getByRole('link', { name: 'Back to pay stub' }));
    expect(await screen.findByRole('article')).toBeTruthy();
    expect(window.location.search).toBe('?year=2026');
  });

  it('opens an earlier version in the app too, says Open, and saves it under its own name (review 1, point 8)', async () => {
    window.matchMedia = ((query: string) => ({
      matches: query.includes('max-width: 1023.98px'), media: query,
      addEventListener: () => undefined, removeEventListener: () => undefined,
    })) as unknown as typeof window.matchMedia;
    const saved: string[] = [];
    // jsdom has no object URLs.
    Object.assign(URL, { createObjectURL: () => 'blob:stub', revokeObjectURL: () => undefined });
    const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(function (this: HTMLAnchorElement) { saved.push(this.download); });
    window.history.pushState({}, '', '/pay/701');
    const fetchMock = routes('1099', {
      '/employee/statements/701': () => Response.json({ ...DETAIL, corrected: true,
        earlier_versions: [{ id: '1', status: 'replaced', posted_at: '2026-11-19T08:00:00Z', payment_line: null }] }),
      '/employee/statements/1/pdf': () => new Response('%PDF-1.4 orig', { headers: { 'Content-Type': 'application/pdf' } }),
    });
    vi.stubGlobal('fetch', fetchMock);
    render(<EmployeeApp />);
    const user = userEvent.setup();
    // Amounts are hidden by default: the warning stays on the Open link.
    const open = await screen.findByRole('link', { name: 'Open original PDF (shows amounts)' });
    expect(open.getAttribute('href')).toBe('/pay/701?pdf=1');
    expect(screen.queryByText(/Download original PDF/)).toBeNull();
    await user.click(open);
    expect((await screen.findByTestId('pdf-pages')).textContent).toBe('PDF of 13 bytes');
    expect(calledPaths(fetchMock)).toContain('/employee/statements/1/pdf');
    await user.click(screen.getByRole('button', { name: /Download PDF/ }));
    expect(saved).toEqual(['original-pay-stub-2026-11-20.pdf']);
    await user.click(screen.getByRole('link', { name: 'Back to pay stub' }));
    expect(await screen.findByRole('article')).toBeTruthy();
    expect(window.location.pathname).toBe('/pay/701');
    click.mockRestore();
    Reflect.deleteProperty(URL, 'createObjectURL');
    Reflect.deleteProperty(URL, 'revokeObjectURL');
  });
});
