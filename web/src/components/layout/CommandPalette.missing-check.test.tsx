// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { MemoryRouter, Route, Routes } from 'react-router';
import { CommandPalette } from './CommandPalette';

const auth = vi.hoisted(() => ({ isClient: true }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => false }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { role: auth.isClient ? 'client' : 'accountant' },
  isAdmin: false, isSuperAdmin: false, isAccountant: !auth.isClient, isClient: auth.isClient,
  hasCapability: () => false,
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  companies: [], activeCompany: { id: 1 }, activeCompanyId: 1, activeOrganizationId: 1, canViewClientManagement: false, canSwitchCompany: false, switchCompany: vi.fn(),
}) }));
beforeEach(() => { auth.isClient = true; Element.prototype.scrollIntoView = vi.fn(); });
afterEach(cleanup);

function renderPalette() {
  return render(
    <MemoryRouter>
      <Routes>
        <Route path="/" element={<CommandPalette open onOpenChange={vi.fn()} />} />
        <Route path="/missing-check" element={<p>Missing check page</p>} />
      </Routes>
    </MemoryRouter>,
  );
}

it.each(['check', 'lost paycheck', 'deposit'])('finds "A check didn\'t arrive?" for a client searching %s, and opens it', async (query) => {
  const user = userEvent.setup();
  renderPalette();
  await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), query);
  await user.click(screen.getByRole('button', { name: /A check didn't arrive\?/ }));
  expect(screen.getByText('Missing check page')).toBeTruthy();
});

it('is not offered to staff', async () => {
  auth.isClient = false;
  const user = userEvent.setup();
  renderPalette();
  await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'check');
  expect(screen.queryByRole('button', { name: /A check didn't arrive\?/ })).toBeNull();
});
