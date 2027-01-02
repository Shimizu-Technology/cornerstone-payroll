// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import { ApiError } from '@/services/api';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { closeoutChecklistsApi, type CompanyChecklist, type CompanyChecklistItem } from '@/services/closeout-checklists';
import type { FulfillmentStepDefaultsResponse } from '@/services/fulfillmentSteps';
import { CompanyCloseoutChecklist } from './CompanyCloseoutChecklist';

vi.mock('@/services/closeout-checklists', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/closeout-checklists')>(),
  closeoutChecklistsApi: { getCompany: vi.fn(), updateCompany: vi.fn() },
}));
const fulfillmentDefaults = vi.hoisted(() => ({ defaults: vi.fn(), updateDefaults: vi.fn() }));
vi.mock('@/services/fulfillmentSteps', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/fulfillmentSteps')>(),
  fulfillmentStepsApi: fulfillmentDefaults,
}));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));
const actor = vi.hoisted(() => ({ canConfigure: true, viewAs: false, orgAdmin: true, companyLoading: false, activeCompany: { id: 7, name: 'Example Client', organization_id: 1 } as Record<string, unknown> }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => actor.canConfigure }));
vi.mock('@/hooks/useEntitlements', () => ({ useEntitlements: () => ({ viewAs: actor.viewAs }) }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { id: 2 }, isAdmin: actor.orgAdmin, hasCapability: (capability: string) => capability !== 'manage_organization_modules' || actor.orgAdmin,
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  loading: actor.companyLoading, activeCompanyId: actor.activeCompany.id, activeCompany: actor.activeCompany,
}) }));

const eftps = { item_key: 'confirm_eftps_deposit', label: 'Confirm EFTPS deposit', category: 'tax_remittance' as const, default_enabled: true, auto_check_signal: 'eftps_recorded' as const, proof_required: true };
const summary = { item_key: 'send_client_summary', label: 'Send client summary', category: 'client_communication' as const, default_enabled: true, auto_check_signal: 'none' as const, proof_required: false };
const firmItem = (template: typeof eftps | typeof summary, position: number, overrides: Partial<CompanyChecklistItem> = {}): CompanyChecklistItem => ({
  item_key: template.item_key, source: 'firm_default', label: template.label, category: template.category, enabled: template.default_enabled,
  auto_check_signal: template.auto_check_signal, proof_required: template.proof_required, due_offset_days_from_payday: null, default_assignee_id: null,
  default_assignee: null, position, override_id: null, firm_template: template, ...overrides,
});
const REVISION = 'a'.repeat(64);
const checklist = (items: CompanyChecklistItem[], revision = REVISION): CompanyChecklist => ({
  company_id: 7, company_name: 'Example Client', organization_id: 1, revision, generation: { active: true }, items, firm_templates: [eftps, summary], core_steps: [],
  catalog: { auto_check_signals: ['none', 'eftps_recorded', 'guam_withholding_recorded'], categories: ['tax_remittance', 'benefits_remittance', 'client_communication', 'other'], due_offset_range: [-7, 14], company_item_key_prefix: 'company_' },
});

/** Stands in for the client switcher: selects another client and opens its checklist in the same router. */
function SwitchClient() {
  const navigate = useNavigate();
  return <button type="button" onClick={() => { actor.activeCompany = { id: 8, name: 'Second Client', organization_id: 1 }; navigate('/companies/8/closeout-checklist'); }}>Switch to client 8</button>;
}

function open(path = '/companies/7/closeout-checklist') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <SwitchClient />
      <Routes><Route path="/companies/:companyId/closeout-checklist" element={<CompanyCloseoutChecklist />} /></Routes>
    </MemoryRouter>,
  );
}

const coreStepsResponse = (companyId = 7): FulfillmentStepDefaultsResponse => ({
  company_id: companyId,
  firm_ops_enabled: true,
  steps: [
    { step_key: 'prep_tax_checks', label: 'Prepare tax checks', enabled: true, due_offset_days_from_payday: 0, proof_required: false, default_assignee_id: null, default_assignee: null, source: 'platform' },
    { step_key: 'drop_tax_checks', label: 'Drop off tax checks', enabled: true, due_offset_days_from_payday: 1, proof_required: true, default_assignee_id: null, default_assignee: null, source: 'organization' },
    { step_key: 'prep_payroll_checks', label: 'Prepare payroll checks', enabled: true, due_offset_days_from_payday: 0, proof_required: false, default_assignee_id: null, default_assignee: null, source: 'platform' },
    { step_key: 'deliver_payroll_checks', label: 'Deliver payroll checks', enabled: true, due_offset_days_from_payday: 0, proof_required: true, default_assignee_id: null, default_assignee: null, source: 'platform' },
  ],
  eligible_assignees: [],
  catalog: { step_keys: ['prep_tax_checks', 'drop_tax_checks', 'prep_payroll_checks', 'deliver_payroll_checks'], due_offset_range: [-7, 14] },
});

beforeEach(() => {
  vi.resetAllMocks();
  window.sessionStorage.clear();
  Object.assign(actor, { canConfigure: true, viewAs: false, orgAdmin: true, companyLoading: false, activeCompany: { id: 7, name: 'Example Client', organization_id: 1 } });
  vi.mocked(closeoutChecklistsApi.getCompany).mockResolvedValue(checklist([firmItem(eftps, 0), firmItem(summary, 1)]));
  fulfillmentDefaults.defaults.mockImplementation((companyId: number) => Promise.resolve(coreStepsResponse(companyId)));
  fulfillmentDefaults.updateDefaults.mockResolvedValue(coreStepsResponse(7));
});
afterEach(cleanup);

// Typing-heavy journeys; leave room on a busy CI runner.
describe('Company close-out checklist overrides', { timeout: 15_000 }, () => {
  it('shows inherited firm items as Firm default and links back to the firm defaults', async () => {
    open();
    const table = await screen.findByRole('table');
    expect(within(within(table).getByRole('row', { name: /Confirm EFTPS deposit/ })).getByText('Your firm')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Payday checklist for all clients' }).getAttribute('href')).toBe('/settings/organization-package?tab=checklists');
    expect(screen.getByRole('link', { name: 'How this client runs' }).getAttribute('href')).toBe('/companies/7/operating-profile');
    expect(closeoutChecklistsApi.getCompany).toHaveBeenCalledWith(7, expect.any(AbortSignal));
  });

  it('turns off a firm item as a company override and adds a client item without shadowing firm items', async () => {
    vi.mocked(closeoutChecklistsApi.updateCompany).mockResolvedValue(checklist([
      firmItem(eftps, 0), firmItem(summary, 1, { source: 'firm_override', enabled: false, override_id: 3 }),
      { ...firmItem(summary, 2), item_key: 'company_401_k_remittance', source: 'company_custom', label: '401(k) remittance', category: 'benefits_remittance', firm_template: null, override_id: 5 },
    ]));
    open();
    const user = userEvent.setup();
    const table = await screen.findByRole('table');
    await user.click(within(table).getByRole('checkbox', { name: 'Include Send client summary on pay runs' }));
    expect(within(within(table).getByRole('row', { name: /Send client summary/ })).getByText('Changed here')).toBeTruthy();
    const add = screen.getByRole('group', { name: 'Add a client item' });
    await user.type(within(add).getByLabelText('Item name'), '401(k) remittance');
    // No category is picked for them: Add waits until one is chosen.
    expect((within(add).getByLabelText('Category') as HTMLSelectElement).value).toBe('');
    expect(within(add).getByRole('button', { name: 'Add item' })).toHaveProperty('disabled', true);
    await user.selectOptions(within(add).getByLabelText('Category'), 'benefits_remittance');
    await user.click(within(add).getByRole('button', { name: 'Add item' }));
    expect((within(add).getByLabelText('Category') as HTMLSelectElement).value).toBe('');
    expect(within(screen.getByRole('table')).getByText('This client only')).toBeTruthy();
    const save = screen.getByRole('button', { name: 'Save checklist' });
    await user.click(save);

    // The untouched firm item is left out, so it keeps inheriting (and a firm item added later can't collide with company_ keys).
    expect(closeoutChecklistsApi.updateCompany).toHaveBeenCalledWith(7, [
      { item_key: 'send_client_summary', enabled: false, label: null, category: null, auto_check_signal: null, proof_required: null, due_offset_days_from_payday: null, default_assignee_id: null },
      { item_key: 'company_401_k_remittance', enabled: true, label: '401(k) remittance', category: 'benefits_remittance', auto_check_signal: 'none', proof_required: false, due_offset_days_from_payday: null, default_assignee_id: null, position: 0 },
    ], REVISION);
    const saved = await screen.findByText(/Payday checklist saved/);
    // The saved message shows below the Save button, where the person is, not at the top of the page.
    expect(screen.getByRole('button', { name: 'Save checklist' }).compareDocumentPosition(saved) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    // The saved client item comes back from payroll and stays listed as this client's own.
    expect(within(within(screen.getByRole('table')).getByRole('row', { name: /401\(k\) remittance/ })).getByText('This client only')).toBeTruthy();
  });

  it('puts a customized firm item back on the firm default', async () => {
    vi.mocked(closeoutChecklistsApi.getCompany).mockResolvedValue(checklist([
      firmItem(eftps, 0, { source: 'firm_override', label: 'Confirm EFTPS and file receipt', override_id: 4, due_offset_days_from_payday: 2 }), firmItem(summary, 1),
    ]));
    vi.mocked(closeoutChecklistsApi.updateCompany).mockResolvedValue(checklist([firmItem(eftps, 0), firmItem(summary, 1)]));
    open();
    const user = userEvent.setup();
    const row = within(await screen.findByRole('table')).getByRole('row', { name: /Confirm EFTPS and file receipt/ });
    expect(within(row).getByText('Changed here')).toBeTruthy();
    expect(within(row).getByText('Firm name: Confirm EFTPS deposit')).toBeTruthy();
    await user.click(within(row).getByRole('button', { name: 'Match your firm' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    expect(closeoutChecklistsApi.updateCompany).toHaveBeenCalledWith(7, [], REVISION);
  });

  it('keeps a firm override’s other fields while changing only what differs from the firm', async () => {
    vi.mocked(closeoutChecklistsApi.updateCompany).mockResolvedValue(checklist([firmItem(eftps, 0), firmItem(summary, 1)]));
    open();
    const user = userEvent.setup();
    const table = await screen.findByRole('table');
    await user.click(within(table).getByRole('checkbox', { name: 'Proof required for Confirm EFTPS deposit' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    expect(vi.mocked(closeoutChecklistsApi.updateCompany).mock.calls[0][1]).toEqual([
      { item_key: 'confirm_eftps_deposit', enabled: true, label: null, category: null, auto_check_signal: null, proof_required: false, due_offset_days_from_payday: null, default_assignee_id: null },
    ]);
  });

  it('edits a due offset on a firm item as an override and keeps its assignee', async () => {
    vi.mocked(closeoutChecklistsApi.getCompany).mockResolvedValue(checklist([firmItem(eftps, 0, { source: 'firm_override', override_id: 4, default_assignee_id: 31 }), firmItem(summary, 1)]));
    vi.mocked(closeoutChecklistsApi.updateCompany).mockResolvedValue(checklist([firmItem(eftps, 0), firmItem(summary, 1)]));
    open();
    const user = userEvent.setup();
    const table = await screen.findByRole('table');
    await user.selectOptions(within(table).getByRole('combobox', { name: 'Due days from payday for Confirm EFTPS deposit' }), '2');
    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    expect(vi.mocked(closeoutChecklistsApi.updateCompany).mock.calls[0][1]).toEqual([
      { item_key: 'confirm_eftps_deposit', enabled: true, label: null, category: null, auto_check_signal: null, proof_required: null, due_offset_days_from_payday: 2, default_assignee_id: 31 },
    ]);
  });

  it('goes back to Firm default when a changed firm item is changed back', async () => {
    open();
    const user = userEvent.setup();
    const table = await screen.findByRole('table');
    const checkbox = within(table).getByRole('checkbox', { name: 'Include Send client summary on pay runs' });
    await user.click(checkbox);
    const row = () => within(table).getByRole('row', { name: /Send client summary/ });
    expect(within(row()).getByText('Changed here')).toBeTruthy();
    await user.click(checkbox);
    expect(within(row()).getByText('Your firm')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Save checklist' })).toHaveProperty('disabled', true);
  });

  it('shows a read-only test workspace’s message instead of the editor', async () => {
    actor.activeCompany = { id: 7, name: 'Example Practice', organization_id: 1, test_workspace: true, test_workspace_expired: true, workspace_write_permissions: { manage_client_configuration: true } };
    open();
    expect(await screen.findByText('This test workspace has expired. You can review its records; changes are unavailable.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save checklist' })).toBeNull();
  });

  it('switching clients in the same router never shows the previous client’s rows or banner', async () => {
    vi.mocked(closeoutChecklistsApi.updateCompany).mockResolvedValue(checklist([firmItem(eftps, 0), firmItem(summary, 1)]));
    open();
    const user = userEvent.setup();
    await user.click(within(await screen.findByRole('table')).getByRole('checkbox', { name: 'Include Send client summary on pay runs' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    expect(await screen.findByText(/Payday checklist saved/)).toBeTruthy();

    let resolve: (value: CompanyChecklist) => void = () => undefined;
    vi.mocked(closeoutChecklistsApi.getCompany).mockReturnValue(new Promise((done) => { resolve = done; }));
    await user.click(screen.getByRole('button', { name: 'Switch to client 8' }));
    // While client 8 loads: none of client 7's rows, and no saved banner.
    expect(await screen.findByText('Loading payday checklist')).toBeTruthy();
    expect(screen.queryByRole('table')).toBeNull();
    expect(screen.queryByText('Confirm EFTPS deposit')).toBeNull();
    expect(screen.queryByText(/Payday checklist saved/)).toBeNull();
    expect(closeoutChecklistsApi.getCompany).toHaveBeenLastCalledWith(8, expect.any(AbortSignal));

    resolve({ ...checklist([{ ...firmItem(summary, 0), label: 'Second client summary' }]), company_id: 8, company_name: 'Second Client' });
    const table = await screen.findByRole('table');
    expect(within(table).getByRole('row', { name: /Second client summary/ })).toBeTruthy();
    expect(within(table).queryByRole('row', { name: /Confirm EFTPS deposit/ })).toBeNull();
    expect(screen.queryByText(/Payday checklist saved/)).toBeNull();
  });

  it('says payroll is paused for maintenance and nothing was saved on a 503', async () => {
    vi.mocked(closeoutChecklistsApi.updateCompany).mockRejectedValue(new ApiError('', 503));
    open();
    const user = userEvent.setup();
    await user.click(within(await screen.findByRole('table')).getByRole('checkbox', { name: 'Include Send client summary on pay runs' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    expect((await screen.findByRole('alert')).textContent).toBe('Payroll is briefly paused for maintenance. Nothing was saved. Try again in a few minutes.');
  });

  it('sends the loaded revision, then the saved one, and refuses to overwrite someone else’s change until refreshed', async () => {
    const saved = 'b'.repeat(64);
    const latest = 'c'.repeat(64);
    vi.mocked(closeoutChecklistsApi.updateCompany)
      .mockResolvedValueOnce(checklist([firmItem(eftps, 0), firmItem(summary, 1, { source: 'firm_override', enabled: false, override_id: 3 })], saved))
      .mockRejectedValueOnce(new ApiError('This client’s closeout checklist was changed by someone else.', 409, undefined,
        { code: 'stale_closeout_checklist_revision', current_revision: latest }));
    open();
    const user = userEvent.setup();
    await user.click(within(await screen.findByRole('table')).getByRole('checkbox', { name: 'Include Send client summary on pay runs' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    expect(await screen.findByText(/Payday checklist saved/)).toBeTruthy();
    expect(vi.mocked(closeoutChecklistsApi.updateCompany).mock.calls[0][2]).toBe(REVISION);

    await user.click(within(screen.getByRole('table')).getByRole('checkbox', { name: 'Include Confirm EFTPS deposit on pay runs' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    expect(vi.mocked(closeoutChecklistsApi.updateCompany).mock.calls[1][2]).toBe(saved);
    const conflict = await screen.findByRole('alert');
    expect(conflict.textContent).toContain('Someone else changed this client’s payday checklist after you opened it, so nothing was saved.');
    // The stale edit can't be saved again or kept editing; only a refresh moves on.
    expect((screen.getByRole('button', { name: 'Save checklist' }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(screen.getByRole('table')).getByRole('checkbox', { name: 'Include Confirm EFTPS deposit on pay runs' }) as HTMLInputElement).disabled).toBe(true);
    expect(closeoutChecklistsApi.updateCompany).toHaveBeenCalledTimes(2);

    vi.mocked(closeoutChecklistsApi.getCompany).mockResolvedValue(checklist([firmItem(eftps, 0), firmItem(summary, 1, { label: 'Send the client summary' })], latest));
    await user.click(within(conflict).getByRole('button', { name: 'Refresh checklist' }));
    const table = await screen.findByRole('table');
    expect(within(table).getByRole('row', { name: /Send the client summary/ })).toBeTruthy();
    expect(screen.queryByText(/Someone else changed/)).toBeNull();
    expect(closeoutChecklistsApi.getCompany).toHaveBeenCalledTimes(2);
  });

  it('refreshes only the checklist after a conflict, keeping an unsaved core steps edit and the restored-draft notice locked', async () => {
    const latest = 'c'.repeat(64);
    // A restored unsaved draft: its "Discard them" can't run while a conflict is showing either.
    window.sessionStorage.setItem('company-checklist-draft:2:7', JSON.stringify({
      base: JSON.stringify([firmItem(eftps, 0), firmItem(summary, 1)]),
      rows: [eftps, summary].map((template) => ({ item_key: template.item_key, firm: true, override: template === summary, label: template.label, category: template.category,
        enabled: template !== summary, auto_check_signal: template.auto_check_signal, proof_required: template.proof_required, due_offset_days_from_payday: null,
        default_assignee_id: null, template })),
    }));
    vi.mocked(closeoutChecklistsApi.updateCompany).mockRejectedValueOnce(new ApiError('Changed by someone else.', 409, undefined,
      { code: 'stale_closeout_checklist_revision', current_revision: latest }));
    open();
    const user = userEvent.setup();
    expect(await screen.findByText('We kept your unsaved changes from before.')).toBeTruthy();
    const core = await screen.findByTestId('fulfillment-step-defaults');
    const useStep = within(screen.getByTestId('defaults-prep_tax_checks')).getByLabelText('Use this step') as HTMLInputElement;
    await user.click(useStep);
    expect(useStep.checked).toBe(false);

    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    const conflict = await screen.findByRole('alert');
    expect((screen.getByRole('button', { name: 'Discard them' }) as HTMLButtonElement).disabled).toBe(true);

    vi.mocked(closeoutChecklistsApi.getCompany).mockResolvedValue(checklist([firmItem(eftps, 0), firmItem(summary, 1, { label: 'Send the client summary' })], latest));
    await user.click(within(conflict).getByRole('button', { name: 'Refresh checklist' }));
    expect(await screen.findByRole('row', { name: /Send the client summary/ })).toBeTruthy();
    expect(screen.queryByText(/Someone else changed/)).toBeNull();
    // The core steps card never unmounted or reloaded, so its unsaved edit is still there.
    expect(screen.getByTestId('fulfillment-step-defaults')).toBe(core);
    expect((within(screen.getByTestId('defaults-prep_tax_checks')).getByLabelText('Use this step') as HTMLInputElement).checked).toBe(false);
    expect(fulfillmentDefaults.defaults).toHaveBeenCalledTimes(1);
    expect(closeoutChecklistsApi.getCompany).toHaveBeenCalledTimes(2);
  });

  it('keeps the conflict showing and says so when the refresh itself fails', async () => {
    vi.mocked(closeoutChecklistsApi.updateCompany).mockRejectedValueOnce(new ApiError('Changed by someone else.', 409, undefined,
      { code: 'stale_closeout_checklist_revision', current_revision: 'c'.repeat(64) }));
    open();
    const user = userEvent.setup();
    await user.click(within(await screen.findByRole('table')).getByRole('checkbox', { name: 'Include Send client summary on pay runs' }));
    await user.click(screen.getByRole('button', { name: 'Save checklist' }));
    await screen.findByText(/Someone else changed/);
    vi.mocked(closeoutChecklistsApi.getCompany).mockRejectedValueOnce(new TypeError('Failed to fetch'));
    await user.click(screen.getByRole('button', { name: 'Refresh checklist' }));
    expect(await screen.findByText('The payday checklist could not be loaded. Check your connection and try again.')).toBeTruthy();
    expect(screen.getByText(/Someone else changed/)).toBeTruthy();
    expect(screen.getByRole('table')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Refresh checklist' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('shows the four core fulfillment steps above custom checklist items using the firm-checklist names', async () => {
    open();
    const coreCard = await screen.findByTestId('fulfillment-step-defaults');
    const customHeading = await screen.findByRole('heading', { name: 'Other items' });
    expect(Boolean(coreCard.compareDocumentPosition(customHeading) & Node.DOCUMENT_POSITION_FOLLOWING)).toBe(true);
    expect(within(coreCard).getByText('Standard steps')).toBeTruthy();
    expect(within(coreCard).getByText('Prepare tax checks')).toBeTruthy();
    expect(within(coreCard).getByText('Drop off tax checks')).toBeTruthy();
    expect(within(coreCard).getByText('Prepare payroll checks')).toBeTruthy();
    expect(within(coreCard).getByText('Deliver payroll checks')).toBeTruthy();
    expect(fulfillmentDefaults.defaults).toHaveBeenCalledWith(7);
  });

  it('says once that the checklist is off, who turns it on, and gives one button', async () => {
    vi.mocked(closeoutChecklistsApi.getCompany).mockResolvedValue({ ...checklist([firmItem(eftps, 0)]), generation: { active: false } });
    fulfillmentDefaults.defaults.mockResolvedValue({ ...coreStepsResponse(7), firm_ops_enabled: false });
    open();
    expect(await screen.findByText('The payday checklist is off for your firm')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Go to the switch' }).getAttribute('href')).toBe('/settings/organization-package?tab=switches');
    expect(await screen.findByText(/These steps are off for Example Client too/)).toBeTruthy();
    expect(screen.getByText(/they’re saved, and start once the checklist is on/)).toBeTruthy();
    cleanup();

    actor.orgAdmin = false;
    open();
    expect((await screen.findByRole('link', { name: 'Ask an admin' })).getAttribute('href')).toMatch(/^mailto:\?subject=/);
    expect(screen.queryByRole('link', { name: 'Go to the switch' })).toBeNull();
  });

  it('is read only in a support view and for staff without client configuration', async () => {
    actor.viewAs = true;
    open();
    expect(await screen.findByText('This is a support view, so the checklist is read only.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Save checklist' })).toBeNull();
    cleanup();
    fulfillmentDefaults.defaults.mockClear();
    Object.assign(actor, { viewAs: false, canConfigure: false, orgAdmin: false });
    open();
    expect(await screen.findByText(/Changing it needs Client configuration access/)).toBeTruthy();
    expect(screen.getByText('An organization admin manages the firm’s items.')).toBeTruthy();
    expect(screen.queryByTestId('fulfillment-step-defaults')).toBeNull();
    expect(fulfillmentDefaults.defaults).not.toHaveBeenCalled();
    expect(screen.queryByRole('checkbox')).toBeNull();
  });

  it('waits for the client list before loading, so nothing flickers', () => {
    actor.companyLoading = true;
    open();
    expect(screen.getByText('Loading payday checklist')).toBeTruthy();
    expect(closeoutChecklistsApi.getCompany).not.toHaveBeenCalled();
  });
});
