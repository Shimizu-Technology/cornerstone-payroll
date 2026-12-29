// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { CommandPalette } from './CommandPalette';

const access = vi.hoisted(() => ({ configuration: false, fields: false, viewAs: false }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => access.configuration }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { role: 'accountant' },
  isAdmin: false, isSuperAdmin: false, isAccountant: true, isClient: false,
  hasCapability: (capability: string) =>
    (capability === 'manage_payroll_fields' && access.fields)
    || (capability === 'start_view_as' && access.viewAs),
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  companies: [], activeCompany: { id: 1 }, activeCompanyId: 1, activeOrganizationId: 1, canViewClientManagement: false, canSwitchCompany: false, switchCompany: vi.fn(),
}) }));
beforeEach(() => { access.configuration = false; access.fields = false; access.viewAs = false; Element.prototype.scrollIntoView = vi.fn(); });
afterEach(cleanup);

describe('Payroll Fields command permission', () => {
  it.each([
    { configuration: false, fields: true },
    { configuration: true, fields: false },
    { configuration: false, fields: false },
  ])('matches the route permission for %j', async ({ configuration, fields }) => {
    access.configuration = configuration;
    access.fields = fields;
    const user = userEvent.setup();
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'Pay items & deductions');
    expect(screen.queryByRole('button', { name: /^Pay items & deductions/ }) !== null).toBe(fields);
  });
});

describe('View as this client (was Sign in as) command discoverability', () => {
  it('surfaces View as this client when searching "view as" if the user has start_view_as capability', async () => {
    access.viewAs = true;
    const user = userEvent.setup();
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'view as');
    expect(screen.getByRole('button', { name: /View as this client/i })).toBeTruthy();
  });

  it('hides View as this client without start_view_as capability', async () => {
    access.viewAs = false;
    const user = userEvent.setup();
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'view as');
    expect(screen.queryByRole('button', { name: /View as this client/i })).toBeNull();
  });
});

describe('typing right after it opens', () => {
  it('keeps what was typed before the focus timer runs, and starts empty when opened again', async () => {
    vi.useFakeTimers();
    try {
      const { rerender } = render(<MemoryRouter><CommandPalette open={false} onOpenChange={vi.fn()} /></MemoryRouter>);
      rerender(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
      const box = screen.getByRole('textbox', { name: 'Find a page or client' }) as HTMLInputElement;
      fireEvent.change(box, { target: { value: 'files due' } });
      await act(async () => { vi.runAllTimers(); });
      expect(box.value).toBe('files due');
      expect(document.activeElement).toBe(box);

      rerender(<MemoryRouter><CommandPalette open={false} onOpenChange={vi.fn()} /></MemoryRouter>);
      rerender(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
      expect((screen.getByRole('textbox', { name: 'Find a page or client' }) as HTMLInputElement).value).toBe('');
    } finally {
      vi.useRealTimers();
    }
  });
});
