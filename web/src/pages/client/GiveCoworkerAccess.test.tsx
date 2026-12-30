// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { clearAllDrafts, readDraft } from '@/components/client-portal/messageDrafts';
import { GiveCoworkerAccess } from './GiveCoworkerAccess';

const auth = vi.hoisted(() => ({ user: { id: 5 }, isClientViewer: false }));
const company = vi.hoisted(() => ({ current: { id: 2 } as Record<string, unknown> }));
const support = vi.hoisted(() => ({ on: false }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => auth, useAuth: () => auth }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 2, activeOrganizationName: 'Example Bookkeeping', activeCompany: company.current }) }));
const portals = vi.hoisted(() => ({ on: true }));
vi.mock('@/hooks/useEntitlements', () => {
  const useEntitlements = () => ({ permitsCompanyModule: (moduleKey: string) => portals.on || moduleKey !== 'company.portals_and_hr' });
  return { useEntitlements, useOptionalEntitlements: useEntitlements };
});
vi.mock('@/lib/support-session', async (importOriginal) => ({ ...(await importOriginal<object>()), useSupportSession: () => support.on }));

function Where() { const location = useLocation(); return <p data-testid="where">{location.pathname}{location.search}</p>; }
const view = () => render(<MemoryRouter initialEntries={['/give-coworker-access']}><Routes>
  <Route path="/give-coworker-access" element={<GiveCoworkerAccess />} />
  <Route path="/messages" element={<Where />} />
</Routes></MemoryRouter>);

beforeEach(() => { clearAllDrafts(); });
afterEach(() => { cleanup(); auth.isClientViewer = false; support.on = false; portals.on = true; company.current = { id: 2 }; });

it('writes a message to the firm with the name, email and what they can do, and opens it unsent', () => {
  view();
  expect(screen.getByText(/Only Example Bookkeeping can set up a login/)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Write the message' }));
  expect(screen.getByRole('alert').textContent).toBe('Enter your coworker’s name.');
  fireEvent.change(screen.getByLabelText('Coworker’s name'), { target: { value: 'Noah Example' } });
  fireEvent.change(screen.getByLabelText('Their email'), { target: { value: 'noah@example.test' } });
  fireEvent.click(screen.getByRole('radio', { name: 'Look and send messages (no sending files or approving)' }));
  fireEvent.click(screen.getByRole('button', { name: 'Write the message' }));
  expect(screen.getByTestId('where').textContent).toBe('/messages?compose=1');
  const draft = readDraft('5:2:new');
  expect(draft.subject).toBe('Give Noah Example access');
  expect(draft.body).toContain('Name: Noah Example\nEmail: noah@example.test\nWhat they should be able to do: Look and send messages (no sending files or approving)');
});

it('gives a view-only login no form, and a message to the firm instead', () => {
  auth.isClientViewer = true;
  view();
  expect(screen.queryByRole('button', { name: 'Write the message' })).toBeNull();
  expect(screen.getByRole('button', { name: /Example Bookkeeping/ })).toBeTruthy();
  expect(screen.queryByLabelText('Coworker’s name')).toBeNull();
});

it('in a Sign in as or View As session, says so and offers no form', () => {
  support.on = true;
  view();
  expect(screen.getByRole('note').textContent).toMatch(/You’re using Sign in as/);
  expect(screen.queryByRole('button')).toBeNull();
  expect(screen.queryByLabelText('Coworker’s name')).toBeNull();
});

it.each([
  [{ id: 2, practice_portal: true }, /This is your practice copy, so a message from here doesn't reach Example Bookkeeping/],
  [{ id: 2, test_workspace_read_only: true }, /This payroll site can't send messages right now\. To add a coworker, contact Example Bookkeeping\./],
  [{ id: 2, active: false }, /can't send messages right now/],
])('offers no form where it is blocked (%j), and says who to contact', (where, said) => {
  company.current = where;
  view();
  expect(screen.getByText(said)).toBeTruthy();
  expect(screen.queryByRole('button', { name: 'Write the message' })).toBeNull();
  expect(screen.queryByLabelText('Coworker’s name')).toBeNull();
});

it('offers no form where the plan has no client portal messages, and says who to contact', () => {
  portals.on = false;
  view();
  expect(screen.queryByRole('button', { name: /Write the message/ })).toBeNull();
  expect(screen.queryByLabelText('Coworker’s name')).toBeNull();
  expect(screen.getByText(/Messages to Example Bookkeeping aren't part of your plan, so this page can't send them the request\. To add a coworker, contact Example Bookkeeping\./)).toBeTruthy();
});
