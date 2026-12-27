// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { parseContext, type DeliveryConsentsState, type EmployeeContextInfo } from './contracts';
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
function data({ consents }: { consents?: DeliveryConsentsState } = {}): void {
  useEmployeeData.mockImplementation((key: string | null) => {
    if (key === 'help-contacts') return { state: { status: 'ready', data: [{ name: 'Ana Example', role: null, phone: '6715550123', email: null, textOk: false }] }, reload: vi.fn() };
    if (key === 'delivery-consents' && consents) return { state: { status: 'ready', data: consents }, reload: vi.fn(), update: vi.fn() };
    if (key === 'tax-forms') return { state: { status: 'ready', data: [] }, reload: vi.fn() };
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

describe('how the paper W-2GU comes', () => {
  it.each([
    { w2Delivery: 'mailed' as const, text: 'Your paper copy is mailed to your home address.' },
    { w2Delivery: 'handed_out' as const, text: 'Your paper copy is handed out at work.' },
    { w2Delivery: null, text: 'A paper copy comes too. To find out how it reaches you, ask Ana Example.' },
  ])('follows the company\'s setting ($w2Delivery)', ({ w2Delivery, text }) => {
    session({ w2Delivery });
    data();
    render(<MemoryRouter><W2PaperLine /></MemoryRouter>);
    expect(screen.getByTestId('w2-paper-line').textContent).toContain(text);
  });

  it('stops promising paper only when the worker\'s paperless choice is in effect', () => {
    session({ w2Delivery: 'mailed', features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true } });
    data({ consents: consent(false) });
    render(<MemoryRouter><W2PaperLine /></MemoryRouter>);
    expect(screen.getByTestId('w2-paper-line').textContent).toBe('You chose to get your W-2GU in this app, so no paper copy is sent.');
  });

  it('says paper still comes while a paperless choice isn\'t in effect yet', () => {
    session({ w2Delivery: 'handed_out', features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: true } });
    data({ consents: consent(true) });
    render(<MemoryRouter><W2PaperLine /></MemoryRouter>);
    const line = screen.getByTestId('w2-paper-line').textContent;
    expect(line).toContain('You chose to get your W-2GU in this app. A paper copy still comes for now:');
    expect(line).toContain('Your paper copy is handed out at work.');
  });
});

describe('the W-4 card on Tax forms', () => {
  it.each([
    { name: 'online signing on', features: { withholding: true, w4Drafts: true }, readOnly: false, button: 'Change your W-4', paper: false },
    { name: 'history only', features: { withholding: true }, readOnly: false, button: 'See your W-4', paper: true },
    { name: 'all off', features: {}, readOnly: false, button: null, paper: true },
    { name: 'view only', features: { withholding: true, w4Drafts: true }, readOnly: true, button: 'See your W-4', paper: false },
  ])('$name', ({ features, readOnly, button, paper }) => {
    session({ features: { stubs: true, taxForms: false, profileRequests: true, deliveryConsent: false, ...features } }, { readOnly });
    data();
    render(<MemoryRouter><TaxesTab /></MemoryRouter>);
    expect(screen.queryByRole('link', { name: 'View withholding and W-4 copies' })).toBeNull();
    if (button) expect(screen.getByRole('link', { name: button })).toBeTruthy();
    else expect(screen.queryByRole('link', { name: /your W-4/ })).toBeNull();
    expect(Boolean(screen.queryByTestId('paper-w4'))).toBe(paper);
    if (paper) {
      expect(screen.getByRole('link', { name: /Blank Form W-4/ }).getAttribute('href')).toBe('https://www.irs.gov/pub/irs-pdf/fw4.pdf');
      expect(screen.getByTestId('paper-w4').textContent).toContain('give it to Ana Example');
    }
  });
});
