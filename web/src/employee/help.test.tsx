// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext } from './contexts';
import { HelpTab } from './help';

const stableSession = vi.hoisted(() => ({
  api: { helpContacts: vi.fn().mockResolvedValue([]) },
  state: { status: 'ready' as const, link: { id: 'link-1' }, info: {
    workerType: 'w2' as 'w2' | '1099', features: { stubs: true, taxForms: true, profileRequests: true, deliveryConsent: false },
  } },
  reportError: vi.fn(),
  memory: new Map<string, unknown>(),
  readOnly: false,
}));

vi.mock('./terms', () => ({ useEmployeeTerms: () => ({ terms: null }) }));
vi.mock('./contexts', async (importOriginal) => {
  const actual = await importOriginal<typeof import('./contexts')>();
  return {
    ...actual,
    useReadySession: () => stableSession,
  };
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('HelpTab', () => {
  it('explains how to add the employee app to the Home Screen on iPhone and Android', async () => {
    const brand = brandFrom({
      name: 'Harbor Finch Kitchen',
      app_name: 'Harbor Pay',
      logo_url: null,
      primary_color: '#214f44',
      accent_color: null,
    });

    render(
      <MemoryRouter>
        <BrandContext.Provider value={brand}>
          <HelpTab />
        </BrandContext.Provider>
      </MemoryRouter>,
    );

    expect(screen.getByText('Add this app to your Home Screen')).toBeTruthy();
    expect(screen.getByText(/iPhone \(Safari\):/)).toBeTruthy();
    expect(screen.getByText(/Add to Home Screen/)).toBeTruthy();
    expect(screen.getByText(/Android \(Chrome\):/)).toBeTruthy();
    expect(screen.getByText(/Install app/)).toBeTruthy();
    expect(screen.getByText('When do I get my W-2GU?')).toBeTruthy();
  });

  it('reads the contacts once, fresh, and names the same person in the card and the answers', async () => {
    const ana = { name: 'Ana Example', role: null, phone: '6715550123', email: null, textOk: false };
    const ben = { ...ana, name: 'Ben Example' };
    stableSession.memory.set('link-1:help-contacts', [ana]);
    stableSession.api.helpContacts = vi.fn().mockResolvedValue([ben]);
    try {
      render(<MemoryRouter><HelpTab /></MemoryRouter>);
      expect(await screen.findByText('Ben Example')).toBeTruthy();
      expect(stableSession.api.helpContacts).toHaveBeenCalledTimes(1);
      expect(document.body.textContent).toContain('give it to Ben Example');
      expect(document.body.textContent).not.toContain('Ana Example');
    } finally {
      stableSession.memory.clear();
    }
  });

  it('leaves the W-2GU question out for a 1099 contractor', () => {
    stableSession.state.info.workerType = '1099';
    try {
      render(<MemoryRouter><HelpTab /></MemoryRouter>);
      expect(screen.queryByText('When do I get my W-2GU?')).toBeNull();
      expect(screen.getByText('Add this app to your Home Screen')).toBeTruthy();
    } finally {
      stableSession.state.info.workerType = 'w2';
    }
  });

  it('links a help contact’s email as exactly one encoded address', async () => {
    stableSession.api.helpContacts.mockResolvedValueOnce([
      { name: 'Example Office', role: null, phone: null, email: 'first.last+payroll@harbor-books.example', textOk: false },
    ]);
    render(<MemoryRouter><HelpTab /></MemoryRouter>);
    const link = await screen.findByRole('link', { name: 'Email Example Office, first.last+payroll@harbor-books.example' });
    expect(link.getAttribute('href')).toBe('mailto:first.last%2Bpayroll@harbor-books.example');
  });

  describe('a button to call under an answer that says to ask someone', () => {
    const contact = { name: 'Ana Example', role: null, phone: '6715550123', email: null, textOk: false };
    const withPhone = brandFrom({ name: 'Harbor Finch Kitchen', app_name: null, logo_url: null, primary_color: null, accent_color: null, main_phone: '671-555-0100' });
    const noPhone = brandFrom({ name: 'Harbor Finch Kitchen', app_name: null, logo_url: null, primary_color: null, accent_color: null, main_phone: null });

    async function openAnswer(id: string, contacts: unknown[], brand = withPhone): Promise<HTMLElement> {
      stableSession.api.helpContacts = vi.fn().mockResolvedValue(contacts);
      render(<MemoryRouter><BrandContext.Provider value={brand}><HelpTab /></BrandContext.Provider></MemoryRouter>);
      await waitFor(() => expect(screen.queryByLabelText('Loading Help contacts')).toBeNull());
      const answer = document.querySelector<HTMLDetailsElement>(`details[data-question="${id}"]`)!;
      answer.open = true;
      fireEvent(answer, new Event('toggle'));
      return answer;
    }

    it('calls the first contact with a phone', async () => {
      const answer = await openAnswer('bank', [{ ...contact, name: 'Office', phone: null, email: 'office@example.com' }, contact]);
      const call = await within(answer).findByRole('link', { name: 'Call Ana Example, (671) 555-0123' });
      expect(call.getAttribute('href')).toBe('tel:6715550123');
      expect(within(answer).queryByText(/0100/)).toBeNull();
    });

    it('calls the company when no contacts are set and it shows its main phone', async () => {
      const answer = await openAnswer('bank', []);
      const call = await within(answer).findByRole('link', { name: 'Call Harbor Finch Kitchen, (671) 555-0100' });
      expect(call.getAttribute('href')).toBe('tel:6715550100');
    });

    it('keeps today\'s words with no phone, and never shows the main phone beside contacts the company chose', async () => {
      const answer = await openAnswer('bank', [], noPhone);
      expect(answer.textContent).toContain('Ask your manager at Harbor Finch Kitchen how to update');
      expect(within(answer).queryByTestId('call-who')).toBeNull();
      cleanup();
      expect(within(await openAnswer('bank', [{ ...contact, phone: null, email: 'ana@example.com' }])).queryByTestId('call-who')).toBeNull();
    });

    it('adds no button to an answer that leads to a screen instead', async () => {
      expect(within(await openAnswer('stub-wrong', [contact])).queryByTestId('call-who')).toBeNull();
    });
  });
});
