// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { claimOfferedDraft, clearAllDrafts, clearDraft, hasDraft, readDraft } from '@/components/client-portal/messageDrafts';
import { NotificationSettings } from './NotificationSettings';

// "Ask" on Notifications goes to Messages: with choices not saved yet, it asks first.
const mocks = vi.hoisted(() => ({ get: vi.fn() }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ isClient: true, isClientViewer: false, user: { id: 5 } }) }));
vi.mock('@/services/portal-notifications-api', () => ({ notificationSettingsApi: { get: mocks.get, update: vi.fn() } }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ switchCompany: vi.fn(), activeCompany: null, activeCompanyId: 7, activeOrganizationName: 'Tasa Bookkeeping' }) }));

beforeEach(() => {
  mocks.get.mockResolvedValue({ data: {
    email_delivery_enabled: true, digest_time_label: '7:00 AM Chamorro Time', recent_alerts: [],
    categories: [{ key: 'payroll_finalized', label: 'Payroll finalized', description: 'A payroll you can see is final.', delivery_mode: 'immediate', default_mode: 'immediate' }],
  } });
});
afterEach(() => { cleanup(); clearAllDrafts(); vi.restoreAllMocks(); });

function renderAt(): ReturnType<typeof createMemoryRouter> {
  const router = createMemoryRouter([
    { path: '/notifications', element: <NotificationSettings /> },
    { path: '/messages', element: <p>Messages</p> },
  ], { initialEntries: ['/notifications'] });
  render(<RouterProvider router={router} />);
  return router;
}

it('asks before "Ask" leaves unsaved choices, and stays when told to', async () => {
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  const router = renderAt();
  fireEvent.change(await screen.findByLabelText('Payroll finalized'), { target: { value: 'off' } });
  fireEvent.click(screen.getByRole('button', { name: 'Ask Tasa Bookkeeping' }));
  expect(confirm).toHaveBeenCalledWith('You haven’t saved your notification choices. Leave without saving them?');
  expect(router.state.location.pathname).toBe('/notifications');
  expect((screen.getByLabelText('Payroll finalized') as HTMLSelectElement).value).toBe('off');
  // Staying leaves no half-written message behind in Messages.
  expect(hasDraft('5:7:new')).toBe(false);
});

it('goes straight to Messages when nothing is unsaved', async () => {
  const confirm = vi.spyOn(window, 'confirm');
  const router = renderAt();
  await screen.findByLabelText('Payroll finalized');
  fireEvent.click(screen.getByRole('button', { name: 'Ask Tasa Bookkeeping' }));
  expect(confirm).not.toHaveBeenCalled();
  await vi.waitFor(() => expect(router.state.location.pathname).toBe('/messages'));
  // Messages writes it once, on arrival; the same visit reloaded adds nothing.
  expect(hasDraft('5:7:new')).toBe(false);
  claimOfferedDraft(router.state.location.state);
  expect(readDraft('5:7:new').subject).toBe('Reminder before payroll files are due');
  clearDraft('5:7:new');
  claimOfferedDraft(router.state.location.state);
  expect(hasDraft('5:7:new')).toBe(false);
});
