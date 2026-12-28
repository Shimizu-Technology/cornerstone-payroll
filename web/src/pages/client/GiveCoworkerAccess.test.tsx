// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { clearAllDrafts, readDraft } from '@/components/client-portal/messageDrafts';
import { GiveCoworkerAccess } from './GiveCoworkerAccess';

const auth = vi.hoisted(() => ({ user: { id: 5 }, isClientViewer: false }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => auth, useAuth: () => auth }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 2, activeOrganizationName: 'Example Bookkeeping', activeCompany: { id: 2 } }) }));

function Where() { const location = useLocation(); return <p data-testid="where">{location.pathname}{location.search}</p>; }
const view = () => render(<MemoryRouter initialEntries={['/give-coworker-access']}><Routes>
  <Route path="/give-coworker-access" element={<GiveCoworkerAccess />} />
  <Route path="/messages" element={<Where />} />
</Routes></MemoryRouter>);

beforeEach(() => { clearAllDrafts(); });
afterEach(() => { cleanup(); auth.isClientViewer = false; });

it('writes a message to the firm with the name, email and what they can do, and opens it unsent', () => {
  view();
  expect(screen.getByText(/Only Example Bookkeeping can set up a login/)).toBeTruthy();
  fireEvent.click(screen.getByRole('button', { name: 'Write the message' }));
  expect(screen.getByRole('alert').textContent).toBe('Enter your coworker’s name.');
  fireEvent.change(screen.getByLabelText('Coworker’s name'), { target: { value: 'Noah Example' } });
  fireEvent.change(screen.getByLabelText('Their email'), { target: { value: 'noah@example.test' } });
  fireEvent.click(screen.getByRole('radio', { name: 'Only look (no sending or approving)' }));
  fireEvent.click(screen.getByRole('button', { name: 'Write the message' }));
  expect(screen.getByTestId('where').textContent).toBe('/messages?compose=1');
  const draft = readDraft('5:2:new');
  expect(draft.subject).toBe('Give Noah Example access');
  expect(draft.body).toContain('Name: Noah Example\nEmail: noah@example.test\nWhat they should be able to do: Only look (no sending or approving)');
});

it('gives a view-only login no form or button', () => {
  auth.isClientViewer = true;
  view();
  expect(screen.queryByRole('button')).toBeNull();
  expect(screen.queryByLabelText('Coworker’s name')).toBeNull();
});
