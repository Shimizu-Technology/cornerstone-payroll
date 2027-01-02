// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { StrictMode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { NotificationSettings } from './NotificationSettings';
import type { NotificationSettings as Settings } from '@/services/portal-notifications-api';

const mocks = vi.hoisted(() => ({ get: vi.fn(), update: vi.fn(), navigate: vi.fn(), switchCompany: vi.fn(), isClient: false, isClientViewer: false }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ isClient: mocks.isClient, isClientViewer: mocks.isClientViewer, user: { id: 5 } }) }));
vi.mock('@/services/portal-notifications-api', () => ({ notificationSettingsApi: { get: mocks.get, update: mocks.update } }));
vi.mock('react-router', async (importOriginal) => ({ ...(await importOriginal<typeof import('react-router')>()), useNavigate: () => mocks.navigate }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ switchCompany: mocks.switchCompany, activeCompany: null, activeCompanyId: 7, activeOrganizationName: 'Tasa Bookkeeping' }) }));

const settings: Settings = {
  email_delivery_enabled: false,
  digest_time_label: '7:00 AM Chamorro Time',
  categories: [
    { key: 'client_messages', label: 'Client messages', description: 'A client sends a message.', delivery_mode: 'immediate', default_mode: 'immediate' },
    { key: 'employee_changes', label: 'Employee change requests', description: 'A client submits a change.', delivery_mode: 'digest', default_mode: 'digest' },
  ],
  recent_alerts: [
    { id: 1, category: 'client_messages', label: 'Client messages', company_name: 'Synthetic Client', status: 'skipped', delivery_mode: 'immediate',
      skip_reason: 'email_delivery_disabled', occurred_at: '2026-11-12T00:00:00Z', deliver_after: '2026-11-12T00:02:00Z', sent_at: null, attempts: 0 },
    { id: 2, category: 'employee_changes', label: 'Employee change requests', company_name: 'Synthetic Client', status: 'pending', delivery_mode: 'digest',
      skip_reason: null, occurred_at: '2026-11-12T00:00:00Z', deliver_after: '2026-11-12T21:00:00Z', sent_at: null, attempts: 0 },
  ],
};

describe('NotificationSettings', () => {
  afterEach(cleanup);
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.isClient = false;
    mocks.isClientViewer = false;
    mocks.get.mockResolvedValue({ data: settings });
    mocks.update.mockImplementation(async (modes: Record<string, string>) => ({
      data: { ...settings, categories: settings.categories.map((category) => ({ ...category, delivery_mode: modes[category.key] })) },
    }));
  });

  it('shows defaults, the delivery-off notice and what happened to recent alerts', async () => {
    render(<NotificationSettings />);
    expect(await screen.findByText(/Emails are off right now, so none of these are being sent/)).toBeTruthy();
    expect((screen.getByLabelText('Client messages') as HTMLSelectElement).value).toBe('immediate');
    expect((screen.getByLabelText('Employee change requests') as HTMLSelectElement).value).toBe('digest');
    expect(screen.getByText(/The morning email comes at\s+7:00 AM Guam time/)).toBeTruthy();
    expect(screen.getByText('Emails were off.')).toBeTruthy();
    expect(screen.getByText(/In the next morning email/)).toBeTruthy();
    expect(screen.queryByText('Clients with no account team')).toBeNull();
  });

  it('tells a client only the firm sets a reminder before files are due, with a way to ask; staff don’t see it', async () => {
    mocks.isClient = true;
    render(<NotificationSettings />);
    expect(await screen.findByText('Reminder before files are due')).toBeTruthy();
    expect(screen.getByText(/Only Tasa Bookkeeping can set up a reminder email before your payroll files are due\. This page can’t show whether one is on for you/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Ask Tasa Bookkeeping' }));
    expect(mocks.navigate).toHaveBeenCalledWith('/messages?compose=1', { state: { offeredDraft: expect.any(String) } });
    cleanup();
    mocks.isClient = false;
    render(<NotificationSettings />);
    await screen.findByText('When to email you');
    expect(screen.queryByText('Reminder before files are due')).toBeNull();
  });

  it('shows a view-only client no reminder advice', async () => {
    mocks.isClient = true;
    mocks.isClientViewer = true;
    render(<NotificationSettings />);
    await screen.findByText('When to email you');
    expect(screen.queryByText('Reminder before files are due')).toBeNull();
  });

  it('saves only after a change and confirms', async () => {
    render(<NotificationSettings />);
    await screen.findByLabelText('Employee change requests');
    // Nothing to save yet, so no bar sits over the page.
    expect(screen.queryByRole('button', { name: 'Save changes' })).toBeNull();
    fireEvent.change(screen.getByLabelText('Employee change requests'), { target: { value: 'off' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(mocks.update).toHaveBeenCalledWith({ client_messages: 'immediate', employee_changes: 'off' }));
    expect(await screen.findByText('Email choices saved.')).toBeTruthy();
  });

  it('lets administrators open a client that has nobody to notify', async () => {
    mocks.switchCompany.mockReturnValue(true);
    mocks.get.mockResolvedValue({ data: { ...settings, administration: { clients_without_recipients: [
      { company_id: 7, company_name: 'Quiet Client', event_count: 3, last_occurred_at: '2026-11-12T00:00:00Z' },
    ] } } });
    render(<NotificationSettings />);
    expect(await screen.findByText('Quiet Client')).toBeTruthy();
    expect(screen.getByText(/3 items with nobody notified/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Assign account team' }));
    expect(mocks.switchCompany).toHaveBeenCalledWith(7);
    expect(mocks.navigate).toHaveBeenCalledWith('/settings/clients?edit=7#portal-alert-recipients');
  });

  it('shows a retry when settings cannot load', async () => {
    mocks.get.mockRejectedValueOnce(new Error('Offline')).mockResolvedValueOnce({ data: settings });
    render(<NotificationSettings />);
    fireEvent.click(await screen.findByRole('button', { name: 'Retry' }));
    expect(await screen.findByLabelText('Client messages')).toBeTruthy();
  });

  it('shows a loading state until settings arrive', async () => {
    let resolveLoad!: (value: { data: Settings }) => void;
    mocks.get.mockImplementationOnce(() => new Promise((resolve) => { resolveLoad = resolve; }));
    render(<NotificationSettings />);
    expect(screen.getByText('Loading your email choices…')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save changes' })).toBeNull();
    resolveLoad({ data: settings });
    expect(await screen.findByLabelText('Client messages')).toBeTruthy();
    expect(screen.queryByText('Loading your email choices…')).toBeNull();
  });

  it('shows empty recent alerts and an empty administrator list', async () => {
    mocks.get.mockResolvedValue({ data: { ...settings, email_delivery_enabled: true, recent_alerts: [],
      administration: { clients_without_recipients: [] } } });
    render(<NotificationSettings />);
    expect(await screen.findByText('No alerts yet.')).toBeTruthy();
    expect(screen.getByText('Every client with recent activity has an account team.')).toBeTruthy();
    expect(screen.queryByText(/Emails are off right now/)).toBeNull();
  });

  it('keeps choices after a failed save and saves them on retry', async () => {
    mocks.update.mockRejectedValueOnce(new Error('Could not reach the server'));
    render(<NotificationSettings />);
    fireEvent.change(await screen.findByLabelText('Client messages'), { target: { value: 'digest' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(await screen.findByText('Could not reach the server')).toBeTruthy();
    expect((screen.getByLabelText('Client messages') as HTMLSelectElement).value).toBe('digest');
    expect(screen.getByRole('button', { name: 'Save changes' }).hasAttribute('disabled')).toBe(false);

    fireEvent.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(await screen.findByText('Email choices saved.')).toBeTruthy();
    expect(mocks.update).toHaveBeenLastCalledWith({ client_messages: 'digest', employee_changes: 'digest' });
    expect(screen.queryByText('Could not reach the server')).toBeNull();
  });

  it('keeps a successful save when an older load finishes afterwards', async () => {
    let resolveFirst!: (value: { data: Settings }) => void;
    mocks.get.mockImplementationOnce(() => new Promise((resolve) => { resolveFirst = resolve; }))
      .mockResolvedValueOnce({ data: settings });
    // StrictMode starts the load twice, as in development.
    render(<StrictMode><NotificationSettings /></StrictMode>);
    fireEvent.change(await screen.findByLabelText('Employee change requests'), { target: { value: 'off' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(await screen.findByText('Email choices saved.')).toBeTruthy();

    resolveFirst({ data: settings }); // started before the save, finishes after it
    await new Promise((resolve) => setTimeout(resolve, 0));

    expect((screen.getByLabelText('Employee change requests') as HTMLSelectElement).value).toBe('off');
    expect(screen.queryByRole('button', { name: 'Save changes' })).toBeNull();
  });

  it('tells a client who can turn emails on, above everything else', async () => {
    mocks.isClient = true;
    render(<NotificationSettings />);
    const off = await screen.findByText(/Only Tasa Bookkeeping can get them turned on/);
    expect(off.compareDocumentPosition(screen.getByText('When to email you')) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(screen.getByText('When to email you').compareDocumentPosition(screen.getByText('Reminder before files are due')) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });
});
