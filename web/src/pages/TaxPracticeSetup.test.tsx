// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PortalHostStatus, TaxPracticeSwitch, TaxSwitchStatus } from '@/services/tax-practice-admin';
import { TaxPracticeSetup } from './TaxPracticeSetup';

const mocks = vi.hoisted(() => ({
  admin: {
    switches: vi.fn(), turnOff: vi.fn(), sendSwitchWithToken: vi.fn(),
    grants: vi.fn(), sendGrantCreateWithToken: vi.fn(), sendGrantUpdateWithToken: vi.fn(), sendGrantRevokeWithToken: vi.fn(),
    clearances: vi.fn(), sendClearanceCreateWithToken: vi.fn(), sendClearanceRevokeWithToken: vi.fn(),
    portalHost: vi.fn(), updatePortalHost: vi.fn(),
  },
  users: { list: vi.fn() },
  role: 'org_admin',
  refreshUser: vi.fn(),
}));

const ApiError = vi.hoisted(() => class ApiError extends Error {
  status: number;
  data?: unknown;
  constructor(message: string, status = 422, _details?: unknown, data?: unknown) {
    super(message);
    this.status = status;
    this.data = data;
  }
});

vi.mock('@/services/tax-practice-admin', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/tax-practice-admin')>()),
  taxPracticeAdminApi: mocks.admin,
}));
vi.mock('@/services/api', () => ({ usersApi: mocks.users, ApiError }));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 3, role: mocks.role, organization_id: 1, tax_staff: true, tax_workspace_active: false }, isSuperAdmin: mocks.role === 'super_admin', refreshUser: mocks.refreshUser }),
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeOrganizationId: 1 }) }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));
vi.mock('@/support/grant', () => ({ supportToken: null }));

const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

function taxSwitch(key: string, label: string, overrides: Partial<TaxPracticeSwitch> = {}): TaxPracticeSwitch {
  return {
    key, label, on: false, expected_id: null, turned_on_at: null, turned_on_by: null, entitled: true, permitted: true,
    second_factor_required: true, ready: true, activation_blocker: null, history: [],
    readiness_checks: [
      { key: 'tax_isolation_ready', label: 'Tax data isolation is ready', status: 'passed', detail: 'Tax data isolation is ready.' },
      { key: 'org_admin_mfa_enrolled', label: 'An organization admin has two-step sign-in', status: 'passed', detail: 'An active organization admin has two-step sign-in set up.' },
      { key: 'tax_practice_counsel_clearance', label: 'Counsel clearance is recorded', status: 'passed', detail: 'Demo organizations don’t need counsel clearance.' },
    ],
    ...overrides,
  };
}

function status(switches: TaxPracticeSwitch[]): TaxSwitchStatus {
  return { organization_id: 1, organization_name: 'Example Firm', module_switches: switches };
}

const grant = {
  id: 81, organization_id: 1, user_id: 7, user_email: 'staff@example.test', user_name: 'Sample Staff', user_role: 'manager' as const,
  user_active: true, tax_role: 'employee' as const, tax_user_id: null, status: 'active' as const, granted_by_id: 3,
  granted_at: '2026-12-01T00:00:00Z', revoked_by_id: null, revoked_at: null, revocation_reason: null, metadata: {},
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00.123456Z',
};

function renderSetup(path = '/settings/tax-practice') {
  return render(<MemoryRouter initialEntries={[path]}><TaxPracticeSetup /></MemoryRouter>);
}

beforeEach(() => {
  vi.resetAllMocks();
  mocks.role = 'org_admin';
  mocks.refreshUser.mockResolvedValue(undefined);
  mocks.admin.switches.mockResolvedValue(status([
    taxSwitch('org.tax_practice.workspace', 'Tax Practice workspace'),
    taxSwitch('org.tax_practice.client_portal', 'Tax Client Portal', {
      ready: false,
      readiness_checks: [{ key: 'tax_practice_counsel_clearance', label: 'Counsel clearance is recorded', status: 'failed', detail: 'A platform admin must record counsel clearance before turning on Tax Client Portal.' }],
    }),
    taxSwitch('org.tax_practice.public_intake', 'Tax public intake', { on: true, expected_id: 44, turned_on_at: '2026-12-02T00:00:00Z', turned_on_by: 'Sample Admin' }),
  ]));
  mocks.admin.grants.mockResolvedValue([grant]);
  mocks.users.list.mockResolvedValue({ data: [
    { id: 3, name: 'Example Admin', role: 'org_admin', organization_id: 1, active: true },
    { id: 7, name: 'Sample Staff', role: 'manager', organization_id: 1, active: true },
    { id: 8, name: 'Second Staff', role: 'accountant', organization_id: 1, active: true },
    { id: 9, name: 'Portal Client', role: 'client', organization_id: 1, active: true },
    { id: 10, name: 'Other Firm Staff', role: 'manager', organization_id: 2, active: true },
  ] });
  mocks.admin.clearances.mockResolvedValue({ organization_id: 1, organization_name: 'Example Firm', demo: false, data: [] });
  mocks.admin.portalHost.mockResolvedValue(portalHost());
});
afterEach(cleanup);

function portalHost(overrides: Partial<PortalHostStatus> = {}): PortalHostStatus {
  return {
    organization_id: 1, organization_name: 'Example Firm', portal_host_label: null, portal_base_domain: 'portal-base.example.test',
    portal_host: null, portal_origin: null, locked: false, client_portal_active: false, ...overrides,
  };
}

async function portalCard(): Promise<HTMLElement> {
  return (await screen.findByRole('heading', { name: /Tax Client Portal/ })).closest('article') as HTMLElement;
}

describe('Tax Client Portal address', () => {
  it('asks for an address before the portal turns on, previews it and saves it', async () => {
    mocks.admin.updatePortalHost.mockResolvedValue(portalHost({
      portal_host_label: 'sample-firm', portal_host: 'sample-firm.portal.portal-base.example.test',
    }));
    renderSetup();
    const card = await portalCard();
    expect(await within(card).findByText('Choose a portal address before turning on the tax portal. Your clients sign in there.')).toBeTruthy();

    const input = within(card).getByLabelText('Web address name');
    await userEvent.type(input, 'Sample-Firm');
    expect((input as HTMLInputElement).value).toBe('sample-firm');
    expect(within(card).getByText('sample-firm.portal.portal-base.example.test')).toBeTruthy();

    await userEvent.click(within(card).getByRole('button', { name: 'Save address' }));
    await waitFor(() => expect(mocks.admin.updatePortalHost).toHaveBeenCalledWith(1, 'sample-firm'));
    expect(await screen.findByText('Portal address saved: sample-firm.portal.portal-base.example.test.')).toBeTruthy();
    // Saving reloads the switches so the readiness check catches up.
    await waitFor(() => expect(mocks.admin.switches).toHaveBeenCalledTimes(2));
  });

  it('explains a name it can’t use without calling the server', async () => {
    renderSetup();
    const card = await portalCard();
    const input = await within(card).findByLabelText('Web address name');
    await userEvent.type(input, 'portal');
    await userEvent.click(within(card).getByRole('button', { name: 'Save address' }));
    expect(within(card).getByText('That name is reserved. Choose another.')).toBeTruthy();
    expect(mocks.admin.updatePortalHost).not.toHaveBeenCalled();
  });

  it('shows a locked, read-only address once the portal has been turned on', async () => {
    mocks.admin.portalHost.mockResolvedValue(portalHost({
      portal_host_label: 'sample-firm', portal_host: 'sample-firm.portal.portal-base.example.test', locked: true, client_portal_active: true,
    }));
    renderSetup();
    const card = await portalCard();
    expect(await within(card).findByText('sample-firm.portal.portal-base.example.test')).toBeTruthy();
    expect(within(card).getByText(/This address is permanent because the tax portal has been turned on/)).toBeTruthy();
    expect(within(card).queryByLabelText('Web address name')).toBeNull();
    expect(within(card).queryByRole('button', { name: 'Save address' })).toBeNull();
  });

  it('locks the address as soon as the tax portal is turned on, without a reload', async () => {
    const saved = { portal_host_label: 'sample-firm', portal_host: 'sample-firm.portal.portal-base.example.test' };
    mocks.admin.switches.mockResolvedValue(status([taxSwitch('org.tax_practice.client_portal', 'Tax Client Portal')]));
    mocks.admin.portalHost
      .mockResolvedValueOnce(portalHost(saved))
      .mockResolvedValue(portalHost({ ...saved, locked: true, client_portal_active: true }));
    mocks.admin.sendSwitchWithToken.mockResolvedValue(json(200, status([
      taxSwitch('org.tax_practice.client_portal', 'Tax Client Portal', { on: true, expected_id: 61 }),
    ])));
    renderSetup();
    const card = await portalCard();
    expect(await within(card).findByLabelText('Web address name')).toBeTruthy();

    await userEvent.click(within(card).getByRole('button', { name: /Turn on/ }));
    expect(await within(card).findByText(/This address is permanent because the tax portal has been turned on/)).toBeTruthy();
    expect(within(card).queryByLabelText('Web address name')).toBeNull();
    expect(mocks.admin.portalHost).toHaveBeenCalledTimes(2);
  });

  it('says so when the platform’s portal domain isn’t set up', async () => {
    mocks.admin.portalHost.mockResolvedValue(portalHost({ portal_base_domain: null }));
    renderSetup();
    const card = await portalCard();
    expect(await within(card).findByText(/The platform’s portal web address isn’t set up yet/)).toBeTruthy();
    expect(within(card).queryByLabelText('Web address name')).toBeNull();
  });
});

describe('Tax Practice switches', () => {
  it('shows each switch with its readiness reasons and blocks turning on until checks pass', async () => {
    renderSetup();
    const portal = (await screen.findByRole('heading', { name: /Tax Client Portal/ })).closest('article') as HTMLElement;
    expect(within(portal).getByText('Off · checks pending')).toBeTruthy();
    expect(within(portal).getByText(/must record counsel clearance/)).toBeTruthy();
    expect(within(portal).getByRole('button', { name: /Turn on/ }).hasAttribute('disabled')).toBe(true);
    const workspace = screen.getByRole('heading', { name: /Tax Practice workspace/ }).closest('article') as HTMLElement;
    expect(within(workspace).getByText('Ready to turn on')).toBeTruthy();
    expect(within(workspace).getByText('An organization admin has two-step sign-in')).toBeTruthy();
  });

  it('turns a ready switch on through the second-factor request with the current switch ID', async () => {
    mocks.admin.sendSwitchWithToken.mockResolvedValue(json(200, status([taxSwitch('org.tax_practice.workspace', 'Tax Practice workspace', { on: true, expected_id: 50 })])));
    renderSetup();
    const workspace = (await screen.findByRole('heading', { name: /Tax Practice workspace/ })).closest('article') as HTMLElement;
    await userEvent.click(within(workspace).getByRole('button', { name: /Turn on/ }));
    expect(mocks.admin.sendSwitchWithToken).toHaveBeenCalledWith('', 1, 'org.tax_practice.workspace', { on: true, expected_id: null, checks: {} });
    expect(await screen.findByText('Tax Practice workspace is on.')).toBeTruthy();
    expect(mocks.refreshUser).toHaveBeenCalled();
  });

  it('explains a missing second factor and changes nothing', async () => {
    mocks.admin.sendSwitchWithToken.mockResolvedValue(json(403, { code: 'mfa_enrollment_required', error: 'Set up two-step sign-in on your own account before turning on Tax Practice workspace.' }));
    renderSetup();
    const workspace = (await screen.findByRole('heading', { name: /Tax Practice workspace/ })).closest('article') as HTMLElement;
    await userEvent.click(within(workspace).getByRole('button', { name: /Turn on/ }));
    expect(await within(workspace).findByText('Set up two-step sign-in on your own account before turning on Tax Practice workspace. Nothing was changed.')).toBeTruthy();
  });

  it('requires a reason to turn a switch off', async () => {
    mocks.admin.turnOff.mockResolvedValue(status([taxSwitch('org.tax_practice.public_intake', 'Tax public intake')]));
    renderSetup();
    const intake = (await screen.findByRole('heading', { name: /Tax public intake/ })).closest('article') as HTMLElement;
    await userEvent.click(within(intake).getByRole('button', { name: 'Turn off' }));
    await userEvent.click(within(intake).getByRole('button', { name: 'Turn off Tax public intake' }));
    expect(within(intake).getByText(/Enter why you’re turning it off/)).toBeTruthy();
    expect(mocks.admin.turnOff).not.toHaveBeenCalled();
    await userEvent.type(within(intake).getByLabelText('Reason for turning off'), 'Pausing the intake form');
    await userEvent.click(within(intake).getByRole('button', { name: 'Turn off Tax public intake' }));
    expect(mocks.admin.turnOff).toHaveBeenCalledWith(1, 'org.tax_practice.public_intake', 44, 'Pausing the intake form');
    expect(await screen.findByText('Tax public intake is off.')).toBeTruthy();
  });

  it('leaves an organization without Tax Practice untouched, with no grants or counsel controls', async () => {
    mocks.role = 'super_admin';
    mocks.admin.switches.mockResolvedValue(status([]));
    renderSetup();
    expect(await screen.findByText(/isn’t part of this organization’s package/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Turn on/ })).toBeNull();
    expect(screen.queryByRole('heading', { name: 'Who has Tax access' })).toBeNull();
    expect(screen.queryByRole('heading', { name: /Counsel clearance/ })).toBeNull();
    expect(mocks.admin.grants).not.toHaveBeenCalled();
    expect(mocks.admin.clearances).not.toHaveBeenCalled();
  });
});

describe('Tax staff access', () => {
  it('gives access only to eligible people in this organization, through the second-factor request', async () => {
    mocks.admin.sendGrantCreateWithToken.mockResolvedValue(json(201, { data: { ...grant, id: 82, user_id: 8 } }));
    renderSetup();
    await userEvent.click(await screen.findByRole('button', { name: /Give Tax access/ }));
    const dialog = screen.getByRole('dialog', { name: 'Give Tax access' });
    const person = within(dialog).getByLabelText('Person');
    expect(within(person).queryByText(/Sample Staff/)).toBeNull();
    expect(within(person).queryByText(/Portal Client/)).toBeNull();
    expect(within(person).queryByText(/Other Firm Staff/)).toBeNull();
    await userEvent.selectOptions(person, '8');
    await userEvent.click(within(dialog).getByRole('radio', { name: /Tax admin/ }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Give access' }));
    expect(mocks.admin.sendGrantCreateWithToken).toHaveBeenCalledWith('', 1, { user_id: 8, tax_role: 'admin' });
    expect(await screen.findByText('Second Staff now has Tax access.')).toBeTruthy();
    expect(mocks.refreshUser).not.toHaveBeenCalled();
  });

  it('refreshes the admin’s own navigation after giving themselves Tax access', async () => {
    mocks.admin.sendGrantCreateWithToken.mockResolvedValue(json(201, { data: { ...grant, id: 83, user_id: 3 } }));
    renderSetup();
    await userEvent.click(await screen.findByRole('button', { name: /Give Tax access/ }));
    const dialog = screen.getByRole('dialog', { name: 'Give Tax access' });
    await userEvent.selectOptions(within(dialog).getByLabelText('Person'), '3');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Give access' }));
    expect(await screen.findByText('Example Admin now has Tax access.')).toBeTruthy();
    expect(mocks.refreshUser).toHaveBeenCalled();
  });

  it('changes a role with the grant’s version and explains a stale grant', async () => {
    mocks.admin.sendGrantUpdateWithToken.mockResolvedValue(json(409, { code: 'stale_tax_staff_access_grant', error: 'stale' }));
    renderSetup();
    await userEvent.click(await screen.findByRole('button', { name: 'Change role' }));
    const dialog = screen.getByRole('dialog', { name: /Change Sample Staff’s Tax role/ });
    await userEvent.click(within(dialog).getByRole('radio', { name: /Tax admin/ }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save role' }));
    expect(mocks.admin.sendGrantUpdateWithToken).toHaveBeenCalledWith('', 1, 81, { tax_role: 'admin', expected_updated_at: '2026-12-01T00:00:00.123456Z' });
    expect(await within(dialog).findByText(/Someone changed this person’s Tax access/)).toBeTruthy();
  });

  it('removes access with an optional reason', async () => {
    mocks.admin.sendGrantRevokeWithToken.mockResolvedValue(json(200, { data: { ...grant, status: 'revoked' } }));
    renderSetup();
    await userEvent.click(await screen.findByRole('button', { name: /Remove access/ }));
    const dialog = screen.getByRole('dialog', { name: /Remove Sample Staff’s Tax access/ });
    await userEvent.type(within(dialog).getByLabelText('Reason (optional)'), 'Left the tax team');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Remove access' }));
    expect(mocks.admin.sendGrantRevokeWithToken).toHaveBeenCalledWith('', 1, 81, 'Left the tax team');
    expect(await screen.findByText('Sample Staff no longer has Tax access.')).toBeTruthy();
  });
});

describe('Counsel clearance', () => {
  it('is only for platform admins', async () => {
    renderSetup();
    await screen.findByRole('heading', { name: 'Who has Tax access' });
    expect(screen.queryByRole('heading', { name: /Counsel clearance/ })).toBeNull();
    expect(mocks.admin.clearances).not.toHaveBeenCalled();
  });

  it('lets a platform admin record clearance for another organization with a reason', async () => {
    mocks.role = 'super_admin';
    mocks.admin.sendClearanceCreateWithToken.mockResolvedValue(json(201, { data: { id: 1 } }));
    renderSetup('/settings/tax-practice?organization=5');
    await userEvent.click(await screen.findByRole('button', { name: 'Record clearance' }));
    expect(mocks.admin.switches).toHaveBeenCalledWith(5, expect.any(AbortSignal));
    const dialog = screen.getByRole('dialog', { name: 'Record counsel clearance' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record clearance' }));
    expect(within(dialog).getByText(/Describe what counsel cleared/)).toBeTruthy();
    await userEvent.type(within(dialog).getByLabelText('What counsel cleared'), 'Counsel cleared live Tax Practice use');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Record clearance' }));
    expect(mocks.admin.sendClearanceCreateWithToken).toHaveBeenCalledWith('', 5, { reason: 'Counsel cleared live Tax Practice use' });
    expect(await screen.findByText('Counsel clearance is recorded.')).toBeTruthy();
    await waitFor(() => expect(mocks.admin.switches).toHaveBeenCalledTimes(2));
  });

  it('tells a platform admin a demo organization needs no clearance', async () => {
    mocks.role = 'super_admin';
    mocks.admin.clearances.mockResolvedValue({ organization_id: 1, organization_name: 'Example Demo Firm', demo: true, data: [] });
    renderSetup();
    expect(await screen.findByText('Example Demo Firm is a demo organization, so it doesn’t need counsel clearance.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Record clearance' })).toBeNull();
  });
});
