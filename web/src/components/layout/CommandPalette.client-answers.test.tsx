// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { claimOfferedDraft, readDraft } from '@/components/client-portal/messageDrafts';
import { CommandPalette } from './CommandPalette';

const mocks = vi.hoisted(() => ({ access: 'manager', sendsFiles: true, entitlements: undefined as unknown }));

// What clients typed in the wave 6 retest and found nothing for.
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => false }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { role: 'client', client_access_level: mocks.access }, isAdmin: false, isSuperAdmin: false, isAccountant: false, isClient: true, hasCapability: () => false, entitlements: mocks.entitlements,
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  companies: [], activeCompany: { id: 1, portal_payroll_files_enabled: mocks.sendsFiles }, activeCompanyId: 1, activeOrganizationId: 1, canViewClientManagement: false, canSwitchCompany: false, switchCompany: vi.fn(),
}) }));
beforeEach(() => { mocks.access = 'manager'; mocks.sendsFiles = true; mocks.entitlements = undefined; Element.prototype.scrollIntoView = vi.fn(); });
afterEach(cleanup);

function renderPalette(): ReturnType<typeof render> {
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
  await user.type(screen.getByRole('textbox', { name: 'Find a page' }), query);
  const first = screen.getAllByRole('button').find((button) => button.closest('.space-y-1'));
  expect(first?.textContent).toContain('Pay period files');
  await user.click(first!);
  expect(screen.getByText('Pay period files page')).toBeTruthy();
});

it.each(['W-2', 'w2', 'W-2GU'])('answers "%s" with where the staff W-2s are, in Reports', async (query) => {
  const user = userEvent.setup();
  render(
    <MemoryRouter>
      <Routes>
        <Route path="/" element={<CommandPalette open onOpenChange={vi.fn()} />} />
        <Route path="/reports" element={<p>Reports page</p>} />
      </Routes>
    </MemoryRouter>,
  );
  await user.type(screen.getByRole('textbox', { name: 'Find a page' }), query);
  expect(screen.queryByText('Nothing matches')).toBeNull();
  await user.click(screen.getByRole('button', { name: /Where are my staff's W-2s\?/ }));
  expect(screen.getByText('Reports page')).toBeTruthy();
});

it.each([
  ['bookkeeper', 'Messages'], ['accountant', 'Messages'], ['phone number', 'Employee contact details'],
  ['owner pay', 'Owner pay and other changes'], ['recurring', 'Owner pay and other changes'], ['same every payday', 'Same every payday?'],
  ['reminder', 'Do we get a reminder email?'], ['reminder email', 'Do we get a reminder email?'], ['email me', 'Do we get a reminder email?'], ['day before', 'Do we get a reminder email?'],
])('answers a client typing "%s" with %s first', async (query, page) => {
  const user = userEvent.setup();
  renderPalette();
  await user.type(screen.getByRole('textbox', { name: 'Find a page' }), query);
  const first = screen.getAllByRole('button').find((button) => button.closest('.space-y-1'));
  expect(first?.textContent).toContain(page);
});

it.each([
  ['a view-only login', 'viewer', true, undefined],
  ['a client that sends no payroll files', 'manager', false, undefined],
  ['a client whose plan has no portal', 'manager', true, { enforcement_mode: 'enforced', company_modules: ['core.payroll'] }],
])('never sends %s to a change form it can’t use', async (_who, access, sendsFiles, entitlements) => {
  mocks.entitlements = entitlements;
  mocks.access = access;
  mocks.sendsFiles = sendsFiles;
  const user = userEvent.setup();
  renderPalette();
  await user.type(screen.getByRole('textbox', { name: 'Find a page' }), 'owner pay');
  expect(screen.queryByText(/Owner pay and other changes/)).toBeNull();
});

it('suggests words that find something for a client', async () => {
  const user = userEvent.setup();
  renderPalette();
  await user.type(screen.getByRole('textbox', { name: 'Find a page' }), 'zzqx');
  expect(screen.getByText('Try another word, like payroll, W-2, or deadline.')).toBeTruthy();
});

it('opens a ready message, unsent, for pay that is the same every payday', async () => {
  const user = userEvent.setup();
  const Messages = () => { claimOfferedDraft(useLocation().state); return <p>{readDraft('anonymous:1:new').body}</p>; };
  render(
    <MemoryRouter>
      <Routes>
        <Route path="/" element={<CommandPalette open onOpenChange={vi.fn()} />} />
        <Route path="/messages" element={<Messages />} />
      </Routes>
    </MemoryRouter>,
  );
  await user.type(screen.getByRole('textbox', { name: 'Find a page' }), 'every payday');
  await user.click(screen.getByRole('button', { name: /^Same every payday\?/ }));
  expect(screen.getByText(/Please set this up so it repeats every payday/)).toBeTruthy();
});

it('offers no message where this person can’t send one', async () => {
  mocks.entitlements = { enforcement_mode: 'enforced', company_modules: ['core.payroll'] };
  const user = userEvent.setup();
  renderPalette();
  await user.type(screen.getByRole('textbox', { name: 'Find a page' }), 'every payday');
  expect(screen.queryByText(/^Same every payday/)).toBeNull();
});
