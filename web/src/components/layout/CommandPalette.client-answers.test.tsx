// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { MemoryRouter, Route, Routes } from 'react-router';
import { CommandPalette } from './CommandPalette';

// What clients typed in the wave 6 retest and found nothing for.
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => false }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { role: 'client' }, isAdmin: false, isSuperAdmin: false, isAccountant: false, isClient: true, hasCapability: () => false,
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  companies: [], activeCompany: { id: 1 }, activeCompanyId: 1, activeOrganizationId: 1, canViewClientManagement: false, canSwitchCompany: false, switchCompany: vi.fn(),
}) }));
beforeEach(() => { Element.prototype.scrollIntoView = vi.fn(); });
afterEach(cleanup);

function renderPalette() {
  return render(
    <MemoryRouter>
      <Routes>
        <Route path="/" element={<CommandPalette open onOpenChange={vi.fn()} />} />
        <Route path="/payroll-files" element={<p>Pay period files page</p>} />
      </Routes>
    </MemoryRouter>,
  );
}

it.each(['deadline', 'due', 'schedule', 'when'])('sends a client searching "%s" to Pay period files first', async (query) => {
  const user = userEvent.setup();
  renderPalette();
  await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), query);
  const first = screen.getAllByRole('button').find((button) => button.closest('.space-y-1'));
  expect(first?.textContent).toContain('Pay period files');
  await user.click(first!);
  expect(screen.getByText('Pay period files page')).toBeTruthy();
});
