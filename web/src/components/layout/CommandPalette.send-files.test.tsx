// @vitest-environment jsdom
// Dec 29 blind test: a firm owner couldn't find what lets a client send payroll files.
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { CommandPalette } from './CommandPalette';

vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => false }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { role: 'admin' }, isAdmin: true, isSuperAdmin: false, isAccountant: false, isClient: false,
  hasCapability: (capability: string) => capability === 'payroll_operations',
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  companies: [], activeCompany: { id: 4 }, activeCompanyId: 4, activeOrganizationId: 1, canViewClientManagement: false, canSwitchCompany: false, switchCompany: vi.fn(),
}) }));
beforeEach(() => { Element.prototype.scrollIntoView = vi.fn(); });
afterEach(cleanup);

it.each(['send files', 'payroll files'])('finds the setting that lets a client send payroll files for "%s"', async (query) => {
  const navigate = vi.fn();
  const user = userEvent.setup();
  render(<MemoryRouter><CommandPalette open onOpenChange={navigate} /></MemoryRouter>);
  await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), query);
  expect(screen.getByRole('button', { name: /Let this client send payroll files/ })).toBeTruthy();
});
