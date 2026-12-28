// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { OrganizationModuleSwitch } from '@/services/organization-module-switches';
import { organizationAccess, type OrganizationRole } from './access';
import { OrganizationSwitchesPanel } from './OrganizationSwitchesPanel';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';

const mocks = vi.hoisted(() => ({ get: vi.fn() }));
vi.mock('@/services/organization-module-switches', () => ({
  ORGANIZATION_SWITCH_REASON_MAX_LENGTH: 500,
  organizationModuleSwitchesApi: { get: mocks.get, update: vi.fn(), sendWithToken: vi.fn() },
}));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({ useOptionalStepUpRequest: () => vi.fn() }));
vi.mock('@/services/api', () => ({ ApiError: class extends Error { status = 500; } }));

function websiteSwitch(overrides: Partial<OrganizationModuleSwitch>): OrganizationModuleSwitch {
  return {
    key: 'org.website.publishing', label: 'Website publishing', on: false, open_switch_id: null, expected_id: null, latest_id: null,
    turned_on_at: null, turned_on_by: null, owning_module: 'org.website', entitled: true, permitted: true, enforcement_mode: 'enforced',
    second_factor_required: false, checks: {}, readiness_checks: [], ready: true, activation_blocker: null, history: [], ...overrides,
  };
}

function renderPanel(role: OrganizationRole, item: OrganizationModuleSwitch, lock: Parameters<typeof organizationAccess>[0]['lock'] = null) {
  mocks.get.mockResolvedValue({ organization_id: 1, organization_name: 'Sample Tax Firm', enforcement_mode: item.enforcement_mode, module_switches: [item] });
  const access = organizationAccess({ organizationId: 1, organizationName: 'Sample Tax Firm', role, userId: 3, lock });
  return render(<MemoryRouter><OrganizationSwitchesPanel access={access} /></MemoryRouter>);
}

describe('Website publishing card on the organization switches', () => {
  beforeEach(() => mocks.get.mockReset());
  afterEach(() => { cleanup(); setClerkImpersonating(false); });

  it('shows the shared Tax login switch during Sign in as but offers no turn off, and says why once', async () => {
    setClerkImpersonating(true);
    renderPanel('org_admin', websiteSwitch({ key: 'org.tax_staff_shared_login', label: 'Shared Tax login', on: true, open_switch_id: 4, expected_id: 4 }));
    expect(await screen.findByText('Shared Tax login')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /Turn (off|on)/ })).toBeNull();
  });

  it('offers turning the shared Tax login off in a normal session', async () => {
    renderPanel('org_admin', websiteSwitch({ key: 'org.tax_staff_shared_login', label: 'Shared Tax login', on: true, open_switch_id: 4, expected_id: 4 }));
    expect(await screen.findByRole('button', { name: 'Turn off Shared Tax login' })).toBeTruthy();
    expect(screen.queryByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeNull();
  });

  it('links to Firm website for someone who manages the switches when Website is in the plan', async () => {
    renderPanel('org_admin', websiteSwitch({}));
    expect((await screen.findByRole('link', { name: 'Open Firm website' })).getAttribute('href')).toBe('/settings/website');
  });

  it('shows no link when Website is only permitted by an advisory plan', async () => {
    renderPanel('super_admin', websiteSwitch({ entitled: false, permitted: true, enforcement_mode: 'advisory' }));
    expect(await screen.findByText('Website publishing')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Open Firm website' })).toBeNull();
  });

  it('shows no link while organization changes are locked (a demo client selected)', async () => {
    renderPanel('org_admin', websiteSwitch({}), { kind: 'contained', companyName: 'Demo Diner', liveCompany: null });
    expect(await screen.findByText('Website publishing')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Open Firm website' })).toBeNull();
  });
});
