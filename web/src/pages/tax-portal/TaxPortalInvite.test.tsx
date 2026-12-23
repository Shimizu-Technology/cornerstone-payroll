// @vitest-environment jsdom

import type { ReactNode } from 'react';
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { INVITE_TOKEN_KEY } from '@/lib/tax-portal-invite';
import { TaxPortalInvite } from './TaxPortalInvite';

// The client's invitation page: what a dead invitation link says.

const mocks = vi.hoisted(() => ({ redeemInvite: vi.fn() }));
vi.mock('@/services/tax-portal', () => ({ taxPortalApi: { redeemInvite: mocks.redeemInvite } }));
vi.mock('@/support/grant', () => ({ supportToken: null }));
vi.mock('@/components/tax-portal/TaxPortalSession', () => ({
  useTaxPortalSession: () => ({ branding: { name: 'Sample Tax Firm' }, auth: { loaded: true, signedIn: true, signOut: vi.fn() } }),
}));
vi.mock('@/components/tax-portal/TaxPortalSignIn', () => ({ TaxPortalSignIn: () => null, TaxPortalTwoStep: () => null }));
vi.mock('./TaxPortalShell', () => ({ TaxPortalFrame: ({ children }: { children?: ReactNode }) => <main>{children}</main> }));

const TOKEN = 'a'.repeat(64);

function renderInvite() {
  return render(<MemoryRouter initialEntries={['/invite']}><TaxPortalInvite /></MemoryRouter>);
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.setItem(INVITE_TOKEN_KEY, TOKEN);
});
afterEach(() => { cleanup(); sessionStorage.clear(); });

describe('Accepting a portal invitation', () => {
  it('tells the client a replaced link was replaced, and to use the newest email', async () => {
    mocks.redeemInvite.mockRejectedValue(new ApiError('This invitation was replaced by a newer one', 404, undefined,
      { code: 'portal_invite_replaced', error: 'This invitation was replaced by a newer one' }));
    renderInvite();
    await userEvent.click(screen.getByRole('button', { name: 'Accept invitation' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('replaced by a newer invitation');
    expect(alert.textContent).toContain('Check your email for the latest invitation');
    expect(mocks.redeemInvite).toHaveBeenCalledWith(TOKEN);
    // The dead token is no longer kept in the tab.
    expect(sessionStorage.getItem(INVITE_TOKEN_KEY)).toBeNull();
    // Accepting again can't work, so the button goes.
    expect(screen.queryByRole('button', { name: 'Accept invitation' })).toBeNull();
  });

  it('keeps the general message for a link that expired, was used or was cancelled', async () => {
    mocks.redeemInvite.mockRejectedValue(new ApiError('Not found', 404, undefined, { error: 'Not found' }));
    renderInvite();
    await userEvent.click(screen.getByRole('button', { name: 'Accept invitation' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('has expired, was already used, or was cancelled');
    expect(alert.textContent).not.toContain('replaced');
  });
});
