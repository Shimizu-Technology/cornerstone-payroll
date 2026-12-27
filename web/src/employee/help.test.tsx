// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext } from './contexts';
import { HelpTab } from './help';

const stableSession = vi.hoisted(() => ({
  api: { helpContacts: vi.fn().mockResolvedValue([]) },
  state: { status: 'ready' as const, link: { id: 'link-1' }, info: { workerType: 'w2' as 'w2' | '1099' } },
  reportError: vi.fn(),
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
      <BrandContext.Provider value={brand}>
        <HelpTab />
      </BrandContext.Provider>,
    );

    expect(screen.getByText('Add this app to your Home Screen')).toBeTruthy();
    expect(screen.getByText(/iPhone \(Safari\):/)).toBeTruthy();
    expect(screen.getByText(/Add to Home Screen/)).toBeTruthy();
    expect(screen.getByText(/Android \(Chrome\):/)).toBeTruthy();
    expect(screen.getByText(/Install app/)).toBeTruthy();
    expect(screen.getByText('Where is my W-2GU?')).toBeTruthy();
  });

  it('leaves the W-2GU question out for a 1099 contractor', () => {
    stableSession.state.info.workerType = '1099';
    try {
      render(<HelpTab />);
      expect(screen.queryByText('Where is my W-2GU?')).toBeNull();
      expect(screen.getByText('Add this app to your Home Screen')).toBeTruthy();
    } finally {
      stableSession.state.info.workerType = 'w2';
    }
  });

  it('links a help contact’s email as exactly one encoded address', async () => {
    stableSession.api.helpContacts.mockResolvedValueOnce([
      { name: 'Example Office', role: null, phone: null, email: 'first.last+payroll@harbor-books.example', textOk: false },
    ]);
    render(<HelpTab />);
    const link = await screen.findByRole('link', { name: 'Email Example Office, first.last+payroll@harbor-books.example' });
    expect(link.getAttribute('href')).toBe('mailto:first.last%2Bpayroll@harbor-books.example');
  });
});
