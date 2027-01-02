// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { DemoAccessSummary } from '@/services/demo-access-api';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { DemoAccess } from './DemoAccess';

const api = vi.hoisted(() => ({
  companies: vi.fn(), show: vi.fn(), setOnlyListed: vi.fn(), addEmail: vi.fn(), removeEmail: vi.fn(),
}));

const auth = vi.hoisted(() => ({ isSuperAdmin: false }));

vi.mock('@/services/demo-access-api', () => ({ demoAccessApi: api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));
vi.mock('@/support/PracticeAs', () => ({ PracticeAs: ({ companyName }: { companyName: string }) => <p>Practice as at {companyName}</p> }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, description }: { title: string; description?: ReactNode }) => <header><h1>{title}</h1><p>{description}</p></header>,
}));

const summary = (overrides: Partial<DemoAccessSummary> = {}): DemoAccessSummary => ({
  company: { id: 14, name: 'Harbor Finch Kitchen' },
  only_listed_addresses: false,
  switch_updated_at: null,
  server_entry_count: 1,
  server_entries: [{ email: 'reviewer+manager@demo-mail.example', has_login: true }],
  app_entries: [{
    id: 5, email: 'tester+one@example.org', source: 'client_invite', added_at: '2026-12-08T09:30:00Z',
    added_by_name: 'Avery Admin', has_login: true, also_on_server: false,
  }],
  ...overrides,
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  setClerkImpersonating(false);
  auth.isSuperAdmin = false;
});

beforeEach(() => {
  vi.resetAllMocks();
  api.companies.mockResolvedValue({ data: { companies: [{ id: 14, name: 'Harbor Finch Kitchen', organization_name: 'Cornerstone' }] } });
  api.show.mockResolvedValue({ data: summary() });
});

describe('Demo access page', () => {
  it('offers Practice as to super admins only, and never during Sign in as', async () => {
    const { unmount } = render(<DemoAccess />);
    await screen.findByText('tester+one@example.org');
    expect(screen.queryByText(/Practice as at/)).toBeNull();
    unmount();

    auth.isSuperAdmin = true;
    const own = render(<DemoAccess />);
    expect(await screen.findByText('Practice as at Harbor Finch Kitchen')).toBeTruthy();
    own.unmount();

    setClerkImpersonating(true);
    render(<DemoAccess />);
    await screen.findByText('tester+one@example.org');
    expect(screen.queryByText(/Practice as at/)).toBeNull();
  });

  it('lists the addresses during Sign in as but offers no add or remove, and says why once', async () => {
    setClerkImpersonating(true);
    render(<DemoAccess />);

    expect(await screen.findByText('tester+one@example.org')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /Add email|Remove/ })).toBeNull();
    expect(screen.queryByLabelText('Email address')).toBeNull();
  });

  it('lists server and app addresses, who added each and when', async () => {
    render(<DemoAccess />);

    expect(await screen.findByText('tester+one@example.org')).toBeTruthy();
    expect(screen.getByText(/Client portal invite by Avery Admin on/)).toBeTruthy();
    const server = screen.getByRole('region', { name: 'Set on the server' });
    expect(within(server).getByText('reviewer+manager@demo-mail.example')).toBeTruthy();
    expect(within(server).queryByRole('button')).toBeNull();
    expect(screen.getAllByText('Has a login')).toHaveLength(2);
    expect(api.show).toHaveBeenCalledWith(14);
  });

  it('shows only how many server emails there are to an admin who is not a platform admin', async () => {
    api.show.mockResolvedValue({ data: summary({ server_entries: [], server_entry_count: 2 }) });
    render(<DemoAccess />);

    const server = await screen.findByRole('region', { name: 'Set on the server' });
    expect(server.textContent).toContain('2 more emails work for every demo.');
    expect(screen.queryByText('reviewer+manager@demo-mail.example')).toBeNull();
  });

  it('keeps the demo picker still while a change is saving', async () => {
    api.companies.mockResolvedValue({ data: { companies: [
      { id: 14, name: 'Harbor Finch Kitchen', organization_name: 'Cornerstone' },
      { id: 16, name: 'Harbor Finch Catering', organization_name: 'Cornerstone' },
    ] } });
    let finish: (value: { data: DemoAccessSummary }) => void = () => {};
    api.addEmail.mockReturnValue(new Promise((resolve) => { finish = resolve; }));
    const user = userEvent.setup();
    render(<DemoAccess />);

    await user.type(await screen.findByLabelText('Email address'), 'busy+check@example.org');
    await user.click(screen.getByRole('button', { name: 'Add email' }));
    expect((screen.getByRole('combobox', { name: 'Demo company' }) as HTMLSelectElement).disabled).toBe(true);
    finish({ data: summary() });
    await waitFor(() => expect((screen.getByRole('combobox', { name: 'Demo company' }) as HTMLSelectElement).disabled).toBe(false));
  });

  it('explains that staff invites auto-approve while automatic emails stay blocked', async () => {
    render(<DemoAccess />);

    expect(await screen.findByRole('heading', { name: 'Staff invites are approved automatically' })).toBeTruthy();
    expect(screen.queryByRole('switch', { name: 'Only allow listed addresses' })).toBeNull();
  });

  it('adds a pasted address as the address alone, and checks the format first', async () => {
    api.addEmail.mockResolvedValue({ data: summary() });
    const user = userEvent.setup();
    render(<DemoAccess />);
    const email = await screen.findByLabelText('Email address');

    await user.type(email, 'not-an-email');
    await user.click(screen.getByRole('button', { name: 'Add email' }));
    expect(screen.getByText('Enter a full email address, like name@example.com.')).toBeTruthy();
    expect(api.addEmail).not.toHaveBeenCalled();

    await user.clear(email);
    await user.click(email);
    await user.paste('mailto:new+login@example.org?subject=Hi');
    await waitFor(() => expect((email as HTMLInputElement).value).toBe('new+login@example.org'));
    await user.click(screen.getByRole('button', { name: 'Add email' }));

    expect(api.addEmail).toHaveBeenCalledExactlyOnceWith(14, 'new+login@example.org');
    await waitFor(() => expect((email as HTMLInputElement).value).toBe(''));
    expect(screen.getByRole('status').textContent).toBe('new+login@example.org can now be invited to this demo.');
    expect(screen.getByRole('button', { name: 'Add email' }).className).toContain('min-h-11');
  });

  it('shows a refusal from the server under the field', async () => {
    api.addEmail.mockRejectedValue(new Error('Email is already approved on the server'));
    const user = userEvent.setup();
    render(<DemoAccess />);
    await user.type(await screen.findByLabelText('Email address'), 'reviewer+manager@demo-mail.example');
    await user.click(screen.getByRole('button', { name: 'Add email' }));

    expect(await screen.findByText('Email is already approved on the server')).toBeTruthy();
  });

  it('warns before removing an address that has a login', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValueOnce(true);
    api.removeEmail.mockResolvedValue({ data: summary({ app_entries: [] }) });
    const user = userEvent.setup();
    render(<DemoAccess />);
    const remove = await screen.findByRole('button', { name: 'Remove tester+one@example.org' });
    expect(remove.className).toContain('min-h-11');

    await user.click(remove);
    expect(confirm).toHaveBeenLastCalledWith(
      'Remove tester+one@example.org? Their login to this demo stops working and they stop getting its emails.',
    );
    expect(api.removeEmail).not.toHaveBeenCalled();

    await user.click(remove);
    expect(api.removeEmail).toHaveBeenCalledExactlyOnceWith(14, 5);
    expect(await screen.findByText(/No emails added here yet/)).toBeTruthy();
  });

  it('says removing an address also set on the server changes nothing for it', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    api.show.mockResolvedValue({ data: summary({ app_entries: [{ ...summary().app_entries[0], also_on_server: true }] }) });
    const user = userEvent.setup();
    render(<DemoAccess />);

    await user.click(await screen.findByRole('button', { name: 'Remove tester+one@example.org' }));
    expect(confirm).toHaveBeenCalledWith(
      "Remove tester+one@example.org from this list? It's also set on the server, so nothing changes for them until it's removed there too.",
    );
    expect(api.removeEmail).not.toHaveBeenCalled();
  });

  it('ignores a save response for a demo that is no longer selected', async () => {
    api.addEmail.mockResolvedValue({ data: summary({ company: { id: 16, name: 'Harbor Finch Catering' } }) });
    const user = userEvent.setup();
    render(<DemoAccess />);

    await user.type(await screen.findByLabelText('Email address'), 'late+check@example.org');
    await user.click(screen.getByRole('button', { name: 'Add email' }));
    await waitFor(() => expect(api.addEmail).toHaveBeenCalledOnce());
    expect(screen.queryByText('Harbor Finch Catering')).toBeNull();
    expect(screen.getByRole('status').textContent).toBe('');
  });

  it('says so when the organization has no demo company', async () => {
    api.companies.mockResolvedValue({ data: { companies: [] } });
    render(<DemoAccess />);

    expect(await screen.findByRole('heading', { name: 'Your firm doesn’t have a demo company yet' })).toBeTruthy();
    expect(screen.getByText(/A demo company is a practice client with made-up workers and pay/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Ask for a demo company' }).getAttribute('href')).toMatch(/^mailto:support@shimizu-technology\.com\?subject=/);
    expect(api.show).not.toHaveBeenCalled();
  });

  it('offers a retry when the list fails to load', async () => {
    api.show.mockRejectedValueOnce(new Error('The server could not be reached.'));
    const user = userEvent.setup();
    render(<DemoAccess />);

    expect((await screen.findByRole('alert')).textContent).toContain('The server could not be reached.');
    await user.click(screen.getByRole('button', { name: 'Try again' }));
    expect(await screen.findByText('tester+one@example.org')).toBeTruthy();
  });
});
