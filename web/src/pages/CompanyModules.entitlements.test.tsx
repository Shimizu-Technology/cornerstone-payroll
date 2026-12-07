// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { moduleSwitchesApi, type CompanyModule, type ModuleSwitchStatus } from '@/services/module-switches';
import { CompanyModules } from './CompanyModules';

vi.mock('@/services/module-switches', () => ({
  moduleSwitchesApi: { get: vi.fn(), update: vi.fn(), previewCatchUp: vi.fn(), sendWithToken: vi.fn() },
}));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({ useOptionalStepUpRequest: () => vi.fn() }));

const module = (overrides: Partial<CompanyModule>): CompanyModule => ({
  key: 'hr.checklists', label: 'Staff checklists', on: false, latest_id: null, parent_label: null, parent_on: true,
  required_checks: {}, activation_blocker: null, missed_notifications: 0, history: [],
  owning_module: 'company.portals_and_hr', also_entitled_by: [], entitled: true, enforcement_mode: 'enforced',
  enforcement_scope: 'company', advisory: false, combined_status: 'entitled_ready',
  ...overrides,
});
const status = (modules: CompanyModule[]): ModuleSwitchStatus => ({ guam_today: '2026-12-07', practice_copy: false, modules });
const row = (label: string) => screen.getByRole('heading', { name: label }).closest('li') as HTMLElement;

beforeEach(() => vi.resetAllMocks());
afterEach(cleanup);

describe('CompanyModules plan and readiness states', () => {
  it('shows the four combined states with their own badge and only offers turn-on when ready', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue(status([
      module({ key: 'hr.policies', label: 'Policies', entitled: false, combined_status: 'not_in_plan' }),
      module({ key: 'hr.i9_dates', label: 'Paper I-9 dates', combined_status: 'entitled_off_readiness_pending', activation_blocker: 'Add at least one approved I-9 reviewer.' }),
      module({ key: 'hr.checklists', label: 'Staff checklists', combined_status: 'entitled_ready' }),
      module({ key: 'hr.w9_digital', label: 'Digital W-9', on: true, latest_id: 9, combined_status: 'active',
        history: [{ id: 9, on: true, at: '2026-12-01T18:00:00Z', by: 'Example Administrator' }] }),
    ]));
    render(<CompanyModules companyId={7} canManage />);
    await screen.findByRole('heading', { name: 'Policies' });

    const notInPlan = within(row('Policies'));
    expect(notInPlan.getByText('Not in plan')).toBeTruthy();
    expect(notInPlan.getByText(/Not in this client’s plan, so it can’t be turned on\. It needs Portals & HR\./)).toBeTruthy();
    expect(notInPlan.getByRole('link', { name: 'See company package' }).getAttribute('href')).toBe('/companies/7/package');
    expect(notInPlan.queryByRole('button', { name: /Turn on/ })).toBeNull();

    const pending = within(row('Paper I-9 dates'));
    expect(pending.getByText('Off · checks pending')).toBeTruthy();
    expect(pending.getByText('Add at least one approved I-9 reviewer.')).toBeTruthy();
    expect(pending.queryByText(/Not in this client’s plan/)).toBeNull();
    expect(pending.queryByRole('button', { name: /Turn on/ })).toBeNull();

    const ready = within(row('Staff checklists'));
    expect(ready.getByText('Ready to turn on')).toBeTruthy();
    expect(ready.getByRole('button', { name: 'Turn on Staff checklists' })).toBeTruthy();

    const active = within(row('Digital W-9'));
    expect(within(screen.getByRole('heading', { name: 'Digital W-9' }).parentElement as HTMLElement).getByText('On')).toBeTruthy();
    expect(active.getByRole('button', { name: 'Turn off Digital W-9' })).toBeTruthy();
    expect(active.getByText('Change history')).toBeTruthy();
  });

  it('notes a module outside an advisory plan without blocking it', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue(status([
      module({ entitled: false, advisory: true, enforcement_mode: 'advisory', combined_status: 'entitled_ready' }),
    ]));
    render(<CompanyModules companyId={7} canManage />);
    const ready = within(await screen.findByRole('heading', { name: 'Staff checklists' }).then(() => row('Staff checklists')));
    expect(ready.getByText(/Not in this client’s plan \(Portals & HR\)\. It can still be turned on because the plan isn’t enforced yet\./)).toBeTruthy();
    expect(ready.getByRole('button', { name: 'Turn on Staff checklists' })).toBeTruthy();
  });

  it('links to Company package from the card, and is the anchor Company package links back to', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue(status([module({})]));
    const view = render(<CompanyModules companyId={7} canManage={false} />);
    await screen.findByRole('heading', { name: 'Staff checklists' });
    expect(screen.getByRole('link', { name: /^Company package/ }).getAttribute('href')).toBe('/companies/7/package');
    expect(view.container.querySelector('#company-modules')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Turn on/ })).toBeNull();
  });

  it('keeps the plain On and Off badges for a practice copy', async () => {
    vi.mocked(moduleSwitchesApi.get).mockResolvedValue({ ...status([module({ combined_status: 'entitled_off_readiness_pending' })]), practice_copy: true });
    render(<CompanyModules companyId={7} canManage />);
    expect(await screen.findByText('Off')).toBeTruthy();
    expect(screen.queryByText('Off · checks pending')).toBeNull();
  });
});
