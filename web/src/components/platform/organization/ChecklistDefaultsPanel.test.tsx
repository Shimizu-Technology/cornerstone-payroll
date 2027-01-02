// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { closeoutChecklistsApi, type OrganizationChecklistDefaults } from '@/services/closeout-checklists';
import { organizationAccess, type OrganizationLock, type OrganizationRole } from './access';
import { ChecklistDefaultsPanel } from './ChecklistDefaultsPanel';

vi.mock('@/services/closeout-checklists', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/closeout-checklists')>(),
  closeoutChecklistsApi: { getOrganization: vi.fn(), updateOrganization: vi.fn() },
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeCompany: { id: 7, name: 'Example Client', organization_id: 1, active: true, payroll_environment: 'live' },
}) }));

const platform = {
  prep_tax_checks: { enabled: true, due_offset_days_from_payday: 0, proof_required: false },
  drop_tax_checks: { enabled: true, due_offset_days_from_payday: 1, proof_required: true },
  prep_payroll_checks: { enabled: true, due_offset_days_from_payday: 0, proof_required: false },
  deliver_payroll_checks: { enabled: true, due_offset_days_from_payday: 0, proof_required: true },
};
const status = (overrides: Partial<OrganizationChecklistDefaults> = {}): OrganizationChecklistDefaults => ({
  organization_id: 1, organization_name: 'Example Firm',
  generation: { firm_ops_permitted: true, firm_ops_switch_on: true, active: true },
  core_step_defaults: {},
  resolved_core_steps: Object.entries(platform).map(([step_key, settings]) => ({ step_key: step_key as keyof typeof platform, ...settings })),
  platform_core_step_defaults: platform,
  custom_item_templates: [
    { item_key: 'confirm_eftps_deposit', label: 'Confirm EFTPS deposit', category: 'tax_remittance', default_enabled: true, auto_check_signal: 'eftps_recorded', proof_required: true },
    { item_key: 'send_client_summary', label: 'Send client summary', category: 'client_communication', default_enabled: true, auto_check_signal: 'none', proof_required: false },
  ],
  updated_at: '2026-12-01T00:00:00Z', updated_by_name: 'Example Org Admin',
  catalog: {
    core_step_keys: ['prep_tax_checks', 'drop_tax_checks', 'prep_payroll_checks', 'deliver_payroll_checks'],
    auto_check_signals: ['none', 'eftps_recorded', 'guam_withholding_recorded'],
    categories: ['tax_remittance', 'benefits_remittance', 'garnishment_remittance', 'filing', 'client_communication', 'other'],
    due_offset_range: [-7, 14], company_item_key_prefix: 'company_',
  },
  ...overrides,
});

function panel({ role = 'org_admin', lock = null }: { role?: OrganizationRole; lock?: OrganizationLock | null } = {}) {
  const access = organizationAccess({ organizationId: 1, organizationName: 'Example Firm', role, userId: 2, lock });
  return <MemoryRouter><ChecklistDefaultsPanel access={access} /></MemoryRouter>;
}
const open = (options: Parameters<typeof panel>[0] = {}) => render(panel(options));

beforeEach(() => {
  vi.resetAllMocks();
  window.sessionStorage.clear();
  vi.mocked(closeoutChecklistsApi.getOrganization).mockResolvedValue(status());
});
afterEach(cleanup);

describe('Firm close-out checklist defaults', () => {
  it('saves core step changes as differences from the platform, and adds, edits, reorders and archives firm items', async () => {
    vi.mocked(closeoutChecklistsApi.updateOrganization).mockImplementation(async (_id, change) => status({
      updated_at: '2026-12-07T01:00:00Z', custom_item_templates: change.custom_item_templates ?? [], core_step_defaults: change.core_step_defaults ?? {},
    }));
    open();
    const user = userEvent.setup();
    const [core, items] = await screen.findAllByRole('table');
    const drop = within(core).getByRole('row', { name: /Drop off tax checks/ });
    expect(within(drop).getByText('Standard setting')).toBeTruthy();
    await user.selectOptions(within(drop).getByRole('combobox', { name: 'Due days from payday for Drop off tax checks' }), '2');
    expect(within(drop).getByText('Set by your firm')).toBeTruthy();
    await user.click(within(core).getByRole('checkbox', { name: 'Include Prepare payroll checks' }));

    fireEvent.change(within(items).getByRole('textbox', { name: 'Name of firm item 2' }), { target: { value: 'Email client the payroll summary' } });
    await user.click(within(items).getByRole('button', { name: 'Move Email client the payroll summary up' }));
    const add = screen.getByRole('group', { name: 'Add a firm item' });
    fireEvent.change(within(add).getByLabelText('Item name'), { target: { value: 'Remit garnishments' } });
    await user.selectOptions(within(add).getByLabelText('Category'), 'garnishment_remittance');
    await user.click(within(add).getByRole('button', { name: 'Add item' }));
    await user.click(screen.getByRole('button', { name: 'Archive Confirm EFTPS deposit' }));
    expect(screen.getByText(/Archived when you save/)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Save checklist defaults' }));

    expect(closeoutChecklistsApi.updateOrganization).toHaveBeenCalledWith(1, {
      core_step_defaults: { drop_tax_checks: { due_offset_days_from_payday: 2 }, prep_payroll_checks: { enabled: false } },
      custom_item_templates: [
        { item_key: 'send_client_summary', label: 'Email client the payroll summary', category: 'client_communication', default_enabled: true, auto_check_signal: 'none', proof_required: false },
        { item_key: expect.stringMatching(/^remit_garnishments_[a-z0-9]{6}$/), label: 'Remit garnishments', category: 'garnishment_remittance', default_enabled: true, auto_check_signal: 'none', proof_required: false },
      ],
    });
    const saved = await screen.findByText(/Payday checklist saved/);
    // The saved message shows below the Save button, where the person is, not at the top of the page.
    expect(screen.getByRole('button', { name: 'Save checklist defaults' }).compareDocumentPosition(saved) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  }, 15_000);

  it('never gives a firm item a key in the company namespace', async () => {
    vi.mocked(closeoutChecklistsApi.getOrganization).mockResolvedValue(status({ custom_item_templates: [] }));
    open();
    const user = userEvent.setup();
    expect(await screen.findByText(/No firm items yet/)).toBeTruthy();
    const add = screen.getByRole('group', { name: 'Add a firm item' });
    await user.type(within(add).getByLabelText('Item name'), 'Company 401k check');
    expect((within(add).getByLabelText('Category') as HTMLSelectElement).value).toBe('');
    expect(within(add).getByRole('button', { name: 'Add item' })).toHaveProperty('disabled', true);
    await user.selectOptions(within(add).getByLabelText('Category'), 'benefits_remittance');
    await user.click(within(add).getByRole('button', { name: 'Add item' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist defaults' }));
    const sent = vi.mocked(closeoutChecklistsApi.updateOrganization).mock.calls[0][1];
    expect(sent.core_step_defaults).toBeUndefined();
    expect(sent.custom_item_templates?.[0].item_key).toMatch(/^firm_company_401k_check_[a-z0-9]{6}$/);
  });

  it('explains when new pay runs do not get the checklist yet, with a way to the switch', async () => {
    vi.mocked(closeoutChecklistsApi.getOrganization).mockResolvedValue(status({ generation: { firm_ops_permitted: true, firm_ops_switch_on: false, active: false } }));
    open();
    expect(await screen.findByText('Payday checklists are off. Turn on Firm Operations to add this checklist to the next payroll you finish.')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Go to the switch' }).getAttribute('href')).toContain('tab=switches');
  });

  it('blocks a blank item name and shows a server refusal without losing the draft', async () => {
    vi.mocked(closeoutChecklistsApi.updateOrganization).mockRejectedValue(new ApiError('Custom item templates item 1 has an unknown category', 422));
    open();
    const user = userEvent.setup();
    const [, items] = await screen.findAllByRole('table');
    await user.clear(within(items).getByRole('textbox', { name: 'Name of firm item 1' }));
    expect(screen.getByRole('alert').textContent).toContain('Give this item a name');
    expect(screen.getByRole('button', { name: 'Save checklist defaults' })).toHaveProperty('disabled', true);
    await user.type(within(items).getByRole('textbox', { name: 'Name of firm item 1' }), 'Confirm EFTPS');
    await user.click(screen.getByRole('button', { name: 'Save checklist defaults' }));
    expect((await screen.findByRole('alert')).textContent).toBe('Custom item templates item 1 has an unknown category Nothing was saved.');
    expect(within(items).getByRole('textbox', { name: 'Name of firm item 1' })).toHaveProperty('value', 'Confirm EFTPS');
    expect(window.sessionStorage.getItem('firm-checklist-draft:2:1')).toContain('Confirm EFTPS');
  });

  it('keeps pending archives, with their Undo buttons, across a reload of the draft', async () => {
    const first = open();
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Archive Confirm EFTPS deposit' }));
    first.unmount();
    open();
    expect(await screen.findByText('We kept your unsaved changes from before.')).toBeTruthy();
    expect(screen.getByText(/Archived when you save/)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Undo archiving Confirm EFTPS deposit' }));
    expect(screen.queryByText(/Archived when you save/)).toBeNull();
    expect(screen.getByRole('textbox', { name: 'Name of firm item 2' })).toHaveProperty('value', 'Confirm EFTPS deposit');
  });

  it('hides a saved draft while changes are locked and brings it back when they unlock', async () => {
    const view = open();
    const [, items] = await screen.findAllByRole('table');
    fireEvent.change(within(items).getByRole('textbox', { name: 'Name of firm item 1' }), { target: { value: 'Confirm EFTPS and save receipt' } });
    view.rerender(panel({ lock: { kind: 'contained', companyName: 'Demo Diner', liveCompany: null } }));
    expect(await screen.findByText('Confirm EFTPS deposit')).toBeTruthy();
    expect(screen.queryByText('Confirm EFTPS and save receipt')).toBeNull();
    view.rerender(panel());
    expect(await screen.findByRole('textbox', { name: 'Name of firm item 1' })).toHaveProperty('value', 'Confirm EFTPS and save receipt');
  });

  it('starts a fresh draft after a save that changed nothing on the server', async () => {
    vi.mocked(closeoutChecklistsApi.updateOrganization).mockResolvedValue(status());
    open();
    const user = userEvent.setup();
    const [core] = await screen.findAllByRole('table');
    await user.click(within(core).getByRole('checkbox', { name: 'Include Prepare tax checks' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist defaults' }));
    expect(await screen.findByText(/Payday checklist saved/)).toBeTruthy();
    await user.click(within(screen.getAllByRole('table')[0]).getByRole('checkbox', { name: 'Include Prepare tax checks' }));
    expect(window.sessionStorage.getItem('firm-checklist-draft:2:1')).not.toBeNull();
  });

  it('says payroll is paused for maintenance and nothing was saved on a 503', async () => {
    vi.mocked(closeoutChecklistsApi.updateOrganization).mockRejectedValue(new ApiError('', 503));
    open();
    const user = userEvent.setup();
    const [core] = await screen.findAllByRole('table');
    await user.click(within(core).getByRole('checkbox', { name: 'Include Prepare tax checks' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist defaults' }));
    expect((await screen.findByRole('alert')).textContent).toBe('Payroll is briefly paused for maintenance. Nothing was saved. Try again in a few minutes.');
  });

  it('shows positive read-only due offsets in words', async () => {
    vi.mocked(closeoutChecklistsApi.getOrganization).mockResolvedValue(status());
    open({ lock: { kind: 'contained', companyName: 'Demo Diner', liveCompany: null } });
    const [core] = await screen.findAllByRole('table');
    expect(within(within(core).getByRole('row', { name: /Drop off tax checks/ })).getByText('1 day after payday')).toBeTruthy();
  });

  it('gives a re-added item a new key, so it never picks up an archived item’s client changes', async () => {
    vi.mocked(closeoutChecklistsApi.updateOrganization).mockResolvedValue(status());
    open();
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Archive Confirm EFTPS deposit' }));
    const add = screen.getByRole('group', { name: 'Add a firm item' });
    fireEvent.change(within(add).getByLabelText('Item name'), { target: { value: 'Confirm EFTPS deposit' } });
    await user.selectOptions(within(add).getByLabelText('Category'), 'tax_remittance');
    await user.click(within(add).getByRole('button', { name: 'Add item' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist defaults' }));
    const keys = vi.mocked(closeoutChecklistsApi.updateOrganization).mock.calls[0][1].custom_item_templates!.map((template) => template.item_key);
    expect(keys[0]).toBe('send_client_summary');
    expect(keys[1]).toMatch(/^confirm_eftps_deposit_[a-z0-9]{6}$/);
  });

  it('keeps another step’s stored override untouched when one step is edited', async () => {
    // Drop off tax checks stores proof_required: true, the same as the platform; it stays stored.
    vi.mocked(closeoutChecklistsApi.getOrganization).mockResolvedValue(status({ core_step_defaults: { drop_tax_checks: { proof_required: true } } }));
    vi.mocked(closeoutChecklistsApi.updateOrganization).mockResolvedValue(status());
    open();
    const user = userEvent.setup();
    const [core] = await screen.findAllByRole('table');
    await user.click(within(core).getByRole('checkbox', { name: 'Include Prepare payroll checks' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist defaults' }));
    expect(vi.mocked(closeoutChecklistsApi.updateOrganization).mock.calls[0][1].core_step_defaults).toEqual({
      drop_tax_checks: { proof_required: true }, prep_payroll_checks: { enabled: false },
    });
  });

  it('blocks Undo while the firm checklist is full, and says how to free a slot', async () => {
    const templates = Array.from({ length: 50 }, (_, index) => ({ item_key: `item_${index}`, label: `Item ${index}`, category: 'other' as const, default_enabled: true, auto_check_signal: 'none' as const, proof_required: false }));
    vi.mocked(closeoutChecklistsApi.getOrganization).mockResolvedValue(status({ custom_item_templates: templates }));
    open();
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Archive Item 0' }));
    const add = screen.getByRole('group', { name: 'Add a firm item' });
    fireEvent.change(within(add).getByLabelText('Item name'), { target: { value: 'Replacement' } });
    await user.selectOptions(within(add).getByLabelText('Category'), 'other');
    await user.click(within(add).getByRole('button', { name: 'Add item' }));
    expect(screen.getByText('The firm checklist is full (50 items). Archive another item to undo one of these.')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Undo archiving Item 0' })).toHaveProperty('disabled', true);
    await user.click(screen.getByRole('button', { name: 'Archive Item 1' }));
    expect(screen.getByRole('button', { name: 'Undo archiving Item 0' })).toHaveProperty('disabled', false);
  }, 60_000);

  it('shows read-only defaults to a contained workspace and explains plain admins', async () => {
    open({ lock: { kind: 'contained', companyName: 'Demo Diner', liveCompany: null } });
    expect(await screen.findByText('To change these defaults, switch to a live client first.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save checklist defaults' })).toBeNull();
    expect(screen.queryByRole('textbox')).toBeNull();
    cleanup();
    vi.mocked(closeoutChecklistsApi.getOrganization).mockClear();
    open({ role: 'admin' });
    expect(screen.getByText(/only organization admins and platform administrators can see and change it/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open Example Client’s payday checklist' }).getAttribute('href')).toBe('/companies/7/closeout-checklist');
    expect(closeoutChecklistsApi.getOrganization).not.toHaveBeenCalled();
  });
});
