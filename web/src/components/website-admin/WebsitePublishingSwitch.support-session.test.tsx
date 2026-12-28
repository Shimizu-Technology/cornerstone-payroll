// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { organizationModuleSwitchesApi, type OrganizationModuleSwitch } from '@/services/organization-module-switches';
import { WebsitePublishingSwitch } from './WebsitePublishingSwitch';

vi.mock('@/services/organization-module-switches', () => ({
  ORGANIZATION_SWITCH_REASON_MAX_LENGTH: 500,
  organizationModuleSwitchesApi: { get: vi.fn(), update: vi.fn() },
}));
vi.mock('@/services/module-switches', () => ({ moduleSwitchesApi: { get: vi.fn(), update: vi.fn() } }));

const publishing = {
  key: 'org.website.publishing', label: 'Website publishing', on: true, open_switch_id: 8, expected_id: 8, latest_id: 8,
  turned_on_at: '2026-12-01T00:00:00Z', turned_on_by: null, owning_module: 'org.website', entitled: true, permitted: true,
  enforcement_mode: 'enforced', second_factor_required: false, checks: {}, readiness_checks: [], ready: true,
  activation_blocker: null, history: [],
} as OrganizationModuleSwitch;

function open() {
  render(<MemoryRouter><WebsitePublishingSwitch scope={{ kind: 'organization', organizationId: 1 }} publishingOn canManage
    domains={[]} domainsHref="/settings/website/domains" onChanged={vi.fn()} /></MemoryRouter>);
}

describe('Website publishing switch during Sign in as', () => {
  beforeEach(() => {
    vi.mocked(organizationModuleSwitchesApi.get).mockResolvedValue({
      organization_id: 1, organization_name: 'Sample Tax Firm', enforcement_mode: 'enforced', module_switches: [publishing],
    } as Awaited<ReturnType<typeof organizationModuleSwitchesApi.get>>);
  });
  afterEach(() => { cleanup(); setClerkImpersonating(false); });

  it('shows publishing is on but offers no Turn off, and says why once', async () => {
    setClerkImpersonating(true);
    open();
    expect(await screen.findByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /Turn (on|off)/ })).toBeNull();
  });

  it('offers Turn off in a normal session', async () => {
    open();
    expect(await screen.findByRole('button', { name: 'Turn off' })).toBeTruthy();
  });
});
