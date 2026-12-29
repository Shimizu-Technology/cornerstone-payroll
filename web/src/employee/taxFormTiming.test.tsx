// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { parseContext, type DeliveryConsentsState, type EmployeeContextInfo, type TaxForm } from './contracts';
import { taxFormDueText } from './taxFormDue';
import { W2PaperLine } from './taxFormTiming';
import { TaxesTab } from './taxes';

const { useReadySession, useEmployeeData } = vi.hoisted(() => ({ useReadySession: vi.fn(), useEmployeeData: vi.fn() }));
vi.mock('./contexts', async (importOriginal) => ({
  ...await importOriginal<typeof import('./contexts')>(),
  useReadySession,
  useHideAmounts: () => ({ hidden: false }),
}));
vi.mock('./useEmployeeData', async (importOriginal) => ({ ...await importOriginal<typeof import('./useEmployeeData')>(), useEmployeeData }));

afterEach(() => { cleanup(); vi.clearAllMocks(); });

const DUE = { taxYear: 2026, dueOn: '2027-02-01' };

function session(info: Partial<EmployeeContextInfo>, extra: Record<string, unknown> = {}): void {
  useReadySession.mockReturnValue({
    state: { link: { id: 'link-1', companyName: 'Harbor Finch Kitchen' }, info: {
      workerType: 'w2', w2Delivery: null, taxFormsDue: DUE,
      features: { stubs: true, taxForms: false, profileRequests: true, deliveryConsent: false }, ...info,
    } },
    // Tax forms reads a contractor's W-9 from the context (w9Request.ts); nothing is waiting here.
    readOnly: false, isFormer: false, memory: new Map(), api: { context: vi.fn(() => new Promise(() => {})) }, reportError: vi.fn(), ...extra,
  });
}

/** Each loader by key: Help contacts, delivery consents, tax forms. */
function data({ consents, forms = [] }: { consents?: DeliveryConsentsState; forms?: TaxForm[] } = {}): void {
  useEmployeeData.mockImplementation((key: string | null) => {
    if (key === 'help-contacts') return { state: { status: 'ready', data: [{ name: 'Ana Example', role: null, phone: '6715550123', email: null, textOk: false }] }, reload: vi.fn() };
    if (key === 'delivery-consents' && consents) return { state: { status: 'ready', data: consents }, reload: vi.fn(), update: vi.fn() };
    if (key === 'tax-forms') return { state: { status: 'ready', data: forms }, reload: vi.fn() };
    return { state: { status: 'loading' }, reload: vi.fn(), update: vi.fn() };
  });
}

function consent(paperContinues: boolean): DeliveryConsentsState {
  return { paperDeliveryContinues: paperContinues, consents: [{
    kind: 'w2gu', status: 'consented', answer: 'paperless', paperChosenAt: null, activeConsent: null, lastWithdrawnAt: null, withdrawalConfirmation: null,
    disclosure: null, requiresAccessProof: true, emailNoticeLockedOn: true, paperContinues, electronicOnlyReady: !paperContinues,
  }] };
}

describe('when the W-2GU and 1099-NEC come', () => {
  it('moves Sunday, January 31, 2027 to Monday, February 1 and says why', () => {
    expect(taxFormDueText('w2gu', DUE)).toBe('Your 2026 W-2GU is due to you by Mon, Feb 1, 2027. Jan 31 is a Sunday this time, so it moves to the next weekday.');
    expect(taxFormDueText('form_1099_nec', DUE)).toMatch(/^Your 2026 1099-NEC is due to you by Mon, Feb 1, 2027\./);
  });

  it('keeps a weekday January 31 as it is', () => {
    expect(taxFormDueText('w2gu', { taxYear: 2027, dueOn: '2028-01-31' })).toBe('Your 2027 W-2GU is due to you by Mon, Jan 31, 2028.');
  });

  it('reads the server\'s date and ignores a malformed one', () => {
    expect(parseContext({ tax_forms_due: { tax_year: 2026, due_on: '2027-02-01' } }).taxFormsDue).toEqual(DUE);
    expect(parseContext({ tax_forms_due: { tax_year: '2026', due_on: 'soon' } }).taxFormsDue).toBeUndefined();
  });

  it('an employee sees the W-2GU date; a contractor sees only the 1099-NEC', () => {
    session({});
    data();
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.getByTestId('tax-form-due-w2gu').textContent).toContain('Your 2026 W-2GU is due to you by Mon, Feb 1, 2027.');
    cleanup();
    session({ workerType: '1099' });
    data();
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.getByTestId('tax-form-due-form_1099_nec').textContent).toContain('1099-NEC');
    expect(document.body.textContent).not.toMatch(/W-2GU|W-4/);
  });
});

describe('a returning worker with an earlier year posted', () => {
  const posted = (kind: TaxForm['kind'], taxYear: number): TaxForm => ({ id: `${kind}-${taxYear}`, taxYear, kind, status: 'posted', corrected: false } as TaxForm);
  const withForms = { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: false };

  it.each([
    { workerType: 'w2' as const, kind: 'w2gu' as const, name: 'W-2GU' },
    { workerType: '1099' as const, kind: 'form_1099_nec' as const, name: '1099-NEC' },
  ])('still sees when the 2026 $name comes, until it is posted', ({ workerType, kind, name }) => {
    session({ workerType, features: withForms });
    data({ forms: [posted(kind, 2025)] });
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.getByRole('heading', { name: `2026 ${name}` })).toBeTruthy();
    expect(screen.getByTestId(`tax-form-due-${kind}`).textContent).toContain(`Your 2026 ${name} is due to you by Mon, Feb 1, 2027.`);
    expect(screen.getByRole('heading', { name: `2025 ${name}` })).toBeTruthy();
    cleanup();

    data({ forms: [posted(kind, 2026), posted(kind, 2025)] });
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.queryByTestId(`tax-form-due-${kind}`)).toBeNull();
    expect(screen.getAllByRole('heading', { name: `2026 ${name}` })).toHaveLength(1);
  });

  it.each([
    [DUE, 'Your W-2GU comes on paper'], [undefined, 'A W-2GU comes on paper'],
  ])('with forms on paper only (date %o), promises one only when the server sends its date', (taxFormsDue, title) => {
    session({ taxFormsDue });
    data();
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.getByText(title)).toBeTruthy();
    expect(screen.getByTestId('w2-paper-line').textContent).toBe('To find out how it reaches you, ask Ana Example.');
    if (!taxFormsDue) expect(document.body.textContent).not.toMatch(/Your W-2GU|Your paper copy|comes too|due to you/);
  });

  it('promises no new form when the server sends no date, as for someone who left the year before', () => {
    session({ taxFormsDue: undefined, features: withForms }, { isFormer: true });
    data({ forms: [posted('w2gu', 2025)] });
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.getByRole('heading', { name: '2025 W-2GU' })).toBeTruthy();
    expect(screen.queryByText(/will be posted here/)).toBeNull();
  });
});

describe('nothing is promised without the server naming a year', () => {
  const posted = (kind: TaxForm['kind'], taxYear: number): TaxForm => ({ id: `${kind}-${taxYear}`, taxYear, kind, status: 'posted', corrected: false } as TaxForm);
  const withForms = { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: false };

  it.each([
    { name: 'a contractor under the threshold who used to be an employee', workerType: '1099' as const, isFormer: false, forms: [posted('w2gu', 2025)], empty: false },
    { name: 'an employee not paid this year who used to be a contractor', workerType: 'w2' as const, isFormer: false, forms: [posted('form_1099_nec', 2025)], empty: false },
    { name: 'a former worker with no forms', workerType: 'w2' as const, isFormer: true, forms: [], empty: true },
    { name: 'a contractor with no forms', workerType: '1099' as const, isFormer: false, forms: [], empty: true },
  ])('$name', ({ workerType, isFormer, forms, empty }) => {
    session({ workerType, taxFormsDue: undefined, features: withForms }, { isFormer });
    data({ forms });
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.queryByText(/will be posted here|is due to you/)).toBeNull();
    expect(Boolean(screen.queryByTestId('no-tax-forms'))).toBe(empty);
  });

  it('names the Help contact on an old 1099-NEC even when nothing else on the page needs one', () => {
    session({ w2Delivery: 'handed_out', features: { ...withForms, w4Drafts: true } });
    data({ forms: [posted('form_1099_nec', 2025)] });
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.getByTestId('nec-paper-line').textContent).toContain('ask Ana Example.');
    expect(useEmployeeData.mock.calls.filter(([key]) => key === 'help-contacts').length).toBeGreaterThan(0);
  });

  it('asks for no contact or paperless answer a page doesn\'t use', () => {
    session({ w2Delivery: 'handed_out', features: { ...withForms, w4Drafts: true } });
    data({ forms: [posted('w2gu', 2025)] });
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(useEmployeeData.mock.calls.map(([key]) => key)).not.toContain('help-contacts');
    cleanup();
    useEmployeeData.mockClear();
    session({ workerType: '1099', features: { ...withForms, deliveryConsent: true } });
    data({ forms: [posted('form_1099_nec', 2025)] });
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(useEmployeeData.mock.calls.map(([key]) => key)).not.toContain('delivery-consents');
  });
});

describe('how the paper W-2GU comes', () => {
  it('says nothing about paper while the worker\'s own answer is still loading', () => {
    session({ w2Delivery: 'mailed', features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true } });
    render(<MemoryRouter><W2PaperLine who="Ana Example" consents={{ state: { status: 'loading' }, reload: vi.fn(), update: vi.fn() }} /></MemoryRouter>);
    expect(screen.queryByTestId('w2-paper-line')).toBeNull();
  });

  const renderPaperLine = (consents: DeliveryConsentsState): void => {
    render(<MemoryRouter><W2PaperLine who="Ana Example" consents={{ state: { status: 'ready', data: consents }, reload: vi.fn(), update: vi.fn() }} /></MemoryRouter>);
  };

  it.each([true, false])('links to the address only when My info shows it (contact updates on: %s)', (profileRequests) => {
    session({ w2Delivery: 'mailed', features: { stubs: true, taxForms: false, profileRequests, deliveryConsent: false } });
    data();
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(Boolean(screen.queryByRole('link', { name: 'Check your address' }))).toBe(profileRequests);
    expect(screen.getByTestId('w2-paper-line').textContent!.includes('If you moved, tell Ana Example.')).toBe(!profileRequests);
  });

  it.each([
    { w2Delivery: 'mailed' as const, too: 'Your paper copy is mailed to your home address.', only: 'It is mailed to your home address.' },
    { w2Delivery: 'handed_out' as const, too: 'Your paper copy is handed out at work.', only: 'It is handed out at work.' },
    { w2Delivery: null, too: 'A paper copy comes too. To find out how it reaches you, ask Ana Example.', only: 'To find out how it reaches you, ask Ana Example.' },
  ])('follows the company\'s setting ($w2Delivery), and says "comes too" only beside a copy in the app', ({ w2Delivery, too, only }) => {
    for (const taxForms of [true, false]) {
      session({ w2Delivery, features: { stubs: true, taxForms, profileRequests: false, deliveryConsent: false } });
      data();
      render(<MemoryRouter><TaxesTab /></MemoryRouter>);
      expect(screen.getByTestId('w2-paper-line').textContent!.startsWith(taxForms ? too : only)).toBe(true);
      cleanup();
    }
  });

  it('stops promising paper only when the worker\'s paperless choice is in effect', () => {
    session({ w2Delivery: 'mailed', features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true } });
    renderPaperLine(consent(false));
    expect(screen.getByTestId('w2-paper-line').textContent).toBe('You chose to get your W-2GU in this app, so no paper copy is sent.');
  });

  it.each([true, false])('leaves a paperless answer out where forms come on paper only (paper continues: %s)', (paperContinues) => {
    session({ taxFormsDue: undefined, features: { stubs: true, taxForms: false, profileRequests: true, deliveryConsent: true } });
    render(<W2PaperLine only consents={{ state: { status: 'ready', data: consent(paperContinues) }, reload: vi.fn(), update: vi.fn() }} who="Ana Example" />);
    expect(screen.getByTestId('w2-paper-line').textContent).toBe('To find out how it reaches you, ask Ana Example.');
  });

  it('says paper still comes while a paperless choice isn\'t in effect yet', () => {
    session({ w2Delivery: 'handed_out', features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true } });
    renderPaperLine(consent(true));
    const line = screen.getByTestId('w2-paper-line').textContent;
    expect(line).toContain('You chose to get your W-2GU in this app. A paper copy still comes for now:');
    expect(line).toContain('Your paper copy is handed out at work.');
  });
});

describe('the W-4 card on Tax forms', () => {
  it.each([
    { name: 'online signing on', features: { withholding: true, w4Drafts: true }, readOnly: false, button: 'Change your W-4', paper: false },
    { name: 'history only', features: { withholding: true }, readOnly: false, button: null, paper: true },
    { name: 'all off', features: {}, readOnly: false, button: null, paper: true },
    { name: 'view only', features: { withholding: true, w4Drafts: true }, readOnly: true, button: null, paper: false },
  ])('$name', ({ features, readOnly, button, paper }) => {
    session({ features: { stubs: true, taxForms: false, profileRequests: true, deliveryConsent: false, ...features } }, { readOnly });
    data();
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.queryByRole('link', { name: 'View withholding and W-4 copies' })).toBeNull();
    // Looking at the W-4 on file is its own way in, apart from changing it.
    const look = screen.queryByRole('link', { name: 'See what your W-4 says now' });
    expect(Boolean(look)).toBe('withholding' in features);
    if (look) expect(look.getAttribute('href')).toBe('/taxes/withholding');
    // Change goes straight to the form, as Home does.
    if (button) expect(screen.getByRole('link', { name: button }).getAttribute('href')).toBe('/taxes/withholding/form');
    else expect(screen.queryByRole('link', { name: 'Change your W-4' })).toBeNull();
    expect(Boolean(screen.queryByTestId('paper-w4'))).toBe(paper);
    if (paper) {
      expect(screen.getByRole('link', { name: /Blank Form W-4/ }).getAttribute('href')).toBe('https://www.irs.gov/pub/irs-pdf/fw4.pdf');
      expect(screen.getByTestId('paper-w4').textContent).toContain('give it to Ana Example');
    }
  });
});
