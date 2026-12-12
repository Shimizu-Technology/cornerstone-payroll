// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';

// The Payroll side of the dual Payroll and tax workspace switch (#990).

const mocks = vi.hoisted(() => ({ me: vi.fn(), supportToken: null as string | null }));
vi.mock('@/services/api', () => ({
  authApi: { me: mocks.me }, setAuthToken: vi.fn(), setAuthTokenProvider: vi.fn(), ApiError: class extends Error { status = 500; },
}));
vi.mock('@/support/grant', () => ({ get supportToken() { return mocks.supportToken; } }));

import { AuthProvider, useAuth } from './AuthContext';

const user = { id: 9, role: 'client', name: 'Sample Owner', email: 'owner@example.test', company_id: 1, capabilities: [] };
const workspaces = [
  { organization_id: 1, organization_name: 'Sample Tax Firm', portal_host_label: 'sample-firm', portal_url: 'https://sample-firm.portal.portal-base.example.test', links_count: 2 },
  { organization_id: 2, organization_name: 'Unsafe Firm', portal_host_label: 'unsafe', portal_url: 'javascript:alert(1)', links_count: 1 },
];

function Probe() {
  const { user: signedIn } = useAuth();
  return <output>{signedIn ? JSON.stringify(signedIn.tax_portal_workspaces) : 'loading'}</output>;
}
afterEach(() => { cleanup(); mocks.me.mockReset(); mocks.supportToken = null; });

it('keeps each firm’s safe portal address for the workspace switch', async () => {
  mocks.me.mockResolvedValueOnce({ user, tax_portal_workspaces: workspaces });
  render(<AuthProvider><Probe /></AuthProvider>);
  expect(await screen.findByText(JSON.stringify([
    { organization_id: 1, organization_name: 'Sample Tax Firm', portal_url: 'https://sample-firm.portal.portal-base.example.test' },
  ]))).toBeTruthy();
});

it('offers no tax portal in a support (View-As) session', async () => {
  mocks.supportToken = 'x'.repeat(43);
  mocks.me.mockResolvedValueOnce({ user, tax_portal_workspaces: workspaces });
  render(<AuthProvider><Probe /></AuthProvider>);
  expect(await screen.findByText('[]')).toBeTruthy();
});
