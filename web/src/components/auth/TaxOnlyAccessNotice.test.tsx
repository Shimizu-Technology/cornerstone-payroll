// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { TaxOnlyAccessNotice } from './TaxOnlyAccessNotice';

const mocks = vi.hoisted(() => ({
  signOut: vi.fn(),
  user: {
    id: 1,
    email: 'tax@example.test',
    name: 'Tax Staff',
    role: 'tax_only',
    tax_staff_entrance_url: 'https://tax.example.test/staff/login' as string | null,
  },
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: mocks.user, signOut: mocks.signOut }),
}));

afterEach(cleanup);

beforeEach(() => {
  vi.resetAllMocks();
  mocks.user.tax_staff_entrance_url = 'https://tax.example.test/staff/login';
});

describe('TaxOnlyAccessNotice', () => {
  it('directs tax_only users to the Cornerstone Tax staff entrance and allows signing out', async () => {
    mocks.signOut.mockResolvedValue(undefined);
    const user = userEvent.setup();

    render(
      <MemoryRouter>
        <TaxOnlyAccessNotice />
      </MemoryRouter>
    );

    expect(screen.getByText('This sign-in is for Cornerstone Tax staff access.')).toBeTruthy();
    const link = screen.getByRole('link', { name: 'Go to the Cornerstone Tax staff entrance' });
    expect(link.getAttribute('href')).toBe('https://tax.example.test/staff/login');

    await user.click(screen.getByRole('button', { name: 'Sign out' }));
    expect(mocks.signOut).toHaveBeenCalledWith({ redirectUrl: '/login', showSigningOut: true });
  });

  it('shows actionable admin guidance when tax_staff_entrance_url is absent', () => {
    mocks.user.tax_staff_entrance_url = null;

    render(
      <MemoryRouter>
        <TaxOnlyAccessNotice />
      </MemoryRouter>
    );

    expect(screen.queryByRole('link')).toBeNull();
    expect(screen.getByText('Ask your administrator for the Cornerstone Tax staff entrance URL.')).toBeTruthy();
  });
});
