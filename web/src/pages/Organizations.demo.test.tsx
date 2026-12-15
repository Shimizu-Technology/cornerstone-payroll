// @vitest-environment jsdom

import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { Organizations } from './Organizations';

const api = vi.hoisted(() => ({ list: vi.fn(), create: vi.fn(), createWithToken: vi.fn() }));

vi.mock('@/services/api', () => ({
  ApiError: class ApiError extends Error {},
  organizationsApi: api,
  usersApi: {},
}));
vi.mock('@/components/layout/Header', () => ({ Header: ({ actions }: { actions?: ReactNode }) => <header>{actions}</header> }));

const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

const organization = {
  id: 4, name: 'Example Demo Firm', slug: 'example-demo', status: 'active', active: true, client_limit: 3, unlimited_clients: false,
  demo: true, companies_count: 1, active_companies_count: 1, users_count: 2, org_admins: [], created_at: '', updated_at: '',
};

beforeEach(() => {
  vi.clearAllMocks();
  api.list.mockResolvedValue({ data: [organization], meta: { current_page: 1, total_pages: 1, total_count: 1, per_page: 25 } });
});
afterEach(cleanup);

async function fillNewOrganization() {
  const user = userEvent.setup();
  render(<MemoryRouter><Organizations /></MemoryRouter>);
  await user.click(await screen.findByRole('button', { name: /New Organization/ }));
  await user.type(screen.getByPlaceholderText('Organization name *'), 'Example Training Firm');
  await user.type(screen.getByPlaceholderText('Primary company name *'), 'Example Training Company');
  return user;
}

describe('Demo organizations', () => {
  it('creates a live organization by default without the demo flag', async () => {
    api.create.mockResolvedValue({ data: { id: 5 }, invitation_delivery_status: null });
    const user = await fillNewOrganization();
    expect((screen.getByRole('checkbox', { name: /Demo organization/ }) as HTMLInputElement).checked).toBe(false);
    await user.click(screen.getByRole('button', { name: 'Create Organization' }));
    expect(api.create).toHaveBeenCalledWith(expect.not.objectContaining({ demo: true }));
    expect(api.createWithToken).not.toHaveBeenCalled();
  });

  it('warns that demo can’t be changed later and sends it through the second-factor request', async () => {
    api.createWithToken.mockResolvedValue(json(201, { data: { id: 6 }, invitation_delivery_status: null }));
    const user = await fillNewOrganization();
    await user.click(screen.getByRole('checkbox', { name: /Demo organization/ }));
    expect(screen.getByRole('note').textContent).toContain('This can’t be changed later');
    await user.click(screen.getByRole('button', { name: 'Create Organization' }));
    expect(api.createWithToken).toHaveBeenCalledWith('', expect.objectContaining({ name: 'Example Training Firm', demo: true }));
    expect(api.create).not.toHaveBeenCalled();
  });

  it('shows the server’s refusal when the second factor is missing', async () => {
    api.createWithToken.mockResolvedValue(json(403, { code: 'mfa_enrollment_required', error: 'Set up two-step sign-in on your own account before creating a demo organization.' }));
    const user = await fillNewOrganization();
    await user.click(screen.getByRole('checkbox', { name: /Demo organization/ }));
    await user.click(screen.getByRole('button', { name: 'Create Organization' }));
    expect((await screen.findAllByText('Set up two-step sign-in on your own account before creating a demo organization.')).length).toBeGreaterThan(0);
  });

  it('marks demo organizations and links each organization to its Tax Practice setup', async () => {
    render(<MemoryRouter><Organizations /></MemoryRouter>);
    const links = await screen.findAllByRole('link', { name: /Tax setup/ });
    expect(links[0].getAttribute('href')).toBe('/settings/tax-practice?organization=4');
    expect(within(links[0].closest('div')?.parentElement?.parentElement as HTMLElement).getAllByText('Demo').length).toBeGreaterThan(0);
  });
});
