// @vitest-environment jsdom
// Round 3 testers: an accountant typed "hours", "time", "unlock" and "locked" and found nothing.
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { CommandPalette } from './CommandPalette';

const who = vi.hoisted(() => ({ reviewsShifts: false, canLock: false, usesTime: true }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({
  useSelectedCompanyCapability: (name: string) => name === 'manage_client_configuration' && who.reviewsShifts,
}));
vi.mock('@/hooks/useW2cCorrectionsAvailability', () => ({ useW2cCorrectionsAvailability: () => false }));
vi.mock('@/hooks/useAccountingHandoffAvailability', () => ({ useAccountingHandoffAvailability: () => false }));
vi.mock('@/hooks/useRemittanceQueueAvailability', () => ({ useRemittanceQueueAvailability: () => false }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { id: 3, role: 'accountant', organization_id: 1 }, isAdmin: false, isSuperAdmin: false, isAccountant: true, isClient: false, hasCapability: () => false, entitlements: undefined,
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  companies: [], activeCompany: { id: 7, name: 'Harbor Finch Kitchen', active: true, timekeeping_used: who.usesTime, phone_clock_on: who.usesTime, can_lock_time: who.canLock },
  activeCompanyId: 7, activeOrganizationId: 1, activeOrganizationName: 'Tasa Bookkeeping', canViewClientManagement: false, canSwitchCompany: false, switchCompany: vi.fn(),
}) }));
beforeEach(() => { Object.assign(who, { reviewsShifts: false, canLock: false, usesTime: true }); Element.prototype.scrollIntoView = vi.fn(); });
afterEach(cleanup);

const ANSWER = 'Only people with time-lock rights can open locked hours. Ask an organization admin.';

function Where() {
  const { pathname, hash } = useLocation();
  return <p>{pathname}{hash}</p>;
}

async function search(words: string): Promise<ReturnType<typeof userEvent.setup>> {
  const user = userEvent.setup();
  render(
    <MemoryRouter>
      <Routes>
        <Route path="/" element={<CommandPalette open onOpenChange={vi.fn()} />} />
        <Route path="*" element={<Where />} />
      </Routes>
    </MemoryRouter>,
  );
  await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), words);
  return user;
}

const WORDS = ['hours', 'time', 'unlock', 'locked', 'locked hours', 'reopen hours'];

it.each(WORDS)('says who can open locked hours to someone without the right typing "%s"', async (words) => {
  await search(words);
  expect(screen.getByText(ANSWER)).toBeTruthy();
  expect(screen.queryByText('Nothing matches')).toBeNull();
  expect(screen.queryByRole('button', { name: /Open locked hours|^Time lock/ })).toBeNull();
});

it.each(WORDS)('takes someone with only time-lock rights typing "%s" to Time lock', async (words) => {
  who.canLock = true;
  const user = await search(words);
  expect(screen.queryByText(ANSWER)).toBeNull();
  await user.click(screen.getByRole('button', { name: /^Time lock/ }));
  expect(screen.getByText('/companies/7/timekeeping-lock')).toBeTruthy();
});

it.each(WORDS)('takes someone who reviews shifts and can lock time typing "%s" to the Time lock card', async (words) => {
  Object.assign(who, { canLock: true, reviewsShifts: true });
  const user = await search(words);
  expect(screen.queryByText(ANSWER)).toBeNull();
  await user.click(screen.getByRole('button', { name: /^Open locked hours/ }));
  expect(screen.getByText('/companies/7/timekeeping-review#time-lock')).toBeTruthy();
});

it('doesn’t send someone who reviews shifts but can’t lock time to a button they don’t have', async () => {
  who.reviewsShifts = true;
  await search('unlock');
  expect(screen.getByText(ANSWER)).toBeTruthy();
  expect(screen.queryByRole('button', { name: /^Open locked hours/ })).toBeNull();
});

it.each(['clock', 'printer'])('says nothing about locked hours to someone typing "%s"', async (words) => {
  await search(words);
  expect(screen.queryByText(ANSWER)).toBeNull();
});

it('says nothing about locked hours for a client that doesn’t track time in Payroll', async () => {
  who.usesTime = false;
  await search('locked');
  expect(screen.queryByText(ANSWER)).toBeNull();
});
