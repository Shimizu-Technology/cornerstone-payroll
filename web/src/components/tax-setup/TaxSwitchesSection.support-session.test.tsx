// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { taxPracticeAdminApi, type TaxPracticeSwitch } from '@/services/tax-practice-admin';
import { TaxSwitchesSection } from './TaxSwitchesSection';

vi.mock('@/services/tax-practice-admin', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/tax-practice-admin')>(),
  taxPracticeAdminApi: { switches: vi.fn(), turnOff: vi.fn(), sendSwitchWithToken: vi.fn() },
}));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({ useOptionalStepUpRequest: () => vi.fn() }));

function taxSwitch(overrides: Partial<TaxPracticeSwitch>): TaxPracticeSwitch {
  return {
    key: 'org.tax_practice.workspace', label: 'Tax Practice workspace', on: false, expected_id: null, turned_on_at: null,
    turned_on_by: null, entitled: true, permitted: true, second_factor_required: true, readiness_checks: [], ready: true,
    activation_blocker: null, history: [], ...overrides,
  };
}

describe('Tax Practice switches during Sign in as', () => {
  beforeEach(() => {
    vi.mocked(taxPracticeAdminApi.switches).mockResolvedValue({
      organization_id: 1, organization_name: 'Sample Tax Firm',
      module_switches: [
        taxSwitch({ on: true, expected_id: 5 }),
        taxSwitch({ key: 'org.tax_practice.staff_access', label: 'Tax staff access' }),
      ],
    });
  });
  afterEach(() => { cleanup(); setClerkImpersonating(false); });

  it('lists each switch but turns none on or off, and says why once', async () => {
    setClerkImpersonating(true);
    render(<TaxSwitchesSection organizationId={1} />);
    expect(await screen.findByText('Tax staff access')).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /Turn (on|off)/ })).toBeNull();
  });

  it('offers Turn on and Turn off in a normal session', async () => {
    render(<TaxSwitchesSection organizationId={1} />);
    expect(await screen.findByRole('button', { name: 'Turn off' })).toBeTruthy();
    expect(screen.getByRole('button', { name: /Turn on/ })).toBeTruthy();
    expect(screen.queryByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeNull();
  });
});
