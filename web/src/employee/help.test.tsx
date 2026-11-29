// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext } from './contexts';
import { HelpTab } from './help';

const stableSession = vi.hoisted(() => ({
  api: { helpContacts: vi.fn().mockResolvedValue([]) },
  state: { status: 'ready' as const, link: { id: 'link-1' } },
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
  });
});
