// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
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
});
