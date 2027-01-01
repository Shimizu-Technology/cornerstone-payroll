// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useNavigate } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import {
  operatingProfileApi, type CatalogEntry, type LayeredSetting, type OperatingProfileResponse, type ProvenanceKey,
} from '@/services/operating-profile';
import { ClientOperatingProfile } from './ClientOperatingProfile';

vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));
vi.mock('@/services/operating-profile', () => ({
  operatingProfileApi: { get: vi.fn(), update: vi.fn(), updatePrimaryHoursSource: vi.fn() },
}));
vi.mock('@/lib/payrollBusinessDate', () => ({ guamBusinessDate: () => '2026-12-07' }));
const actor = vi.hoisted(() => ({ orgAdmin: true, clientConfiguration: true }));
// The client's own grants (delegated Client management staff have them without a global capability).
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useOptionalSelectedCompanyCapability: () => actor.clientConfiguration }));
vi.mock('@/contexts/AuthContext', () => {
  const auth = () => ({ isAdmin: false, hasCapability: (capability: string) => capability !== 'manage_organization_modules' || actor.orgAdmin });
  return { useAuth: auth, useOptionalAuth: auth };
});

const workspace = vi.hoisted(() => ({ supportToken: null as string | null, company: null as Record<string, unknown> | null }));
vi.mock('@/support/grant', async (original) => ({
  ...await original<typeof import('@/support/grant')>(),
  get supportToken() { return workspace.supportToken; },
}));
vi.mock('@/contexts/CompanyContext', async (original) => ({
  ...await original<typeof import('@/contexts/CompanyContext')>(),
  useCompany: () => ({ refreshCompanies: vi.fn(), activeCompany: workspace.company, activeCompanyId: workspace.company?.id ?? null }),
}));
vi.mock('@/components/timekeeping/TimeLockSettings', () => ({ TimeLockSettings: () => <p>Time lock settings</p> }));
// forbidden: the grants endpoint answers 403, so the card calls onForbidden and renders nothing.
const selfApproval = vi.hoisted(() => ({ forbidden: false }));
vi.mock('@/components/timekeeping/SelfApprovalSettings', async () => {
  const { useEffect } = await import('react');
  function SelfApprovalSettings({ onForbidden }: { onForbidden?: () => void }) {
    const forbidden = selfApproval.forbidden;
    useEffect(() => { if (forbidden) onForbidden?.(); }, [forbidden, onForbidden]);
    return forbidden ? null : <p>Self-approval settings</p>;
  }
  return { SelfApprovalSettings };
});

const entry = { what: 'What it does.', example: 'Example', effect: 'Effect', requires: [] as string[] };
const catalog: CatalogEntry[] = [
  { ...entry, id: 'client_portal_enabled', label: 'Client portal enabled', section: 'client_portal', storage: 'column', type: 'boolean', default: false, allowed: [true, false] },
  { ...entry, id: 'tips.default', label: 'Default tip treatment', section: 'intake', storage: 'option', type: 'enum', default: 'paid_in_check', allowed: ['paid_in_check', 'already_paid_out'] },
  { ...entry, id: 'overtime.mode', label: 'Overtime calculation mode', section: 'intake', storage: 'option', type: 'enum', default: 'weekly_split', allowed: ['weekly_split', 'source_reports'] },
  { ...entry, id: 'workweek.alignment', label: 'Workweek alignment policy', section: 'intake', storage: 'option', type: 'enum', default: 'aligned', allowed: ['aligned', 'warn_if_offset'] },
  { ...entry, id: 'client_portal.sensitive_documents_visible', label: 'Sensitive documents visible to client users', section: 'client_portal', storage: 'option', type: 'boolean', default: false, allowed: [true, false] },
  { ...entry, id: 'employee_portal.former_access_years', label: 'Former employee portal access window (years)', section: 'employee_portal', storage: 'option', type: 'integer', default: 2, allowed: { min: 1, max: 10 } },
];

const LABELS: Record<ProvenanceKey, string> = {
  platform: 'Platform default', workbook: 'Workbook default', adapter: 'Adapter/Legacy settings', plan: 'Plan default',
  firm: 'Firm default', client: 'Client override', legacy_pinned: 'Pinned to client',
};
function layered(key: string, value: LayeredSetting['value'], provenance: ProvenanceKey, overrides: Partial<LayeredSetting> = {}): LayeredSetting {
  const field = catalog.find((item) => item.id === key)!;
  const option = key.startsWith('overtime') || key.startsWith('workweek') ? 'overtime.mode+workweek.alignment' : key;
  return {
    key, label: field.label, option_key: option, owning_module: 'core.payroll', pay_calc: key === 'tips.default' || option !== key,
    value, provenance: LABELS[provenance], provenance_key: provenance, explicit_override: provenance === 'client',
    inherits: provenance !== 'client' && provenance !== 'legacy_pinned', firm_default_value: null, inherited_value: value, ...overrides,
  };
}

// Version 2 inherits the overtime pair and the access window, so its options don't store them.
const version = {
  id: 9, effective_on: '2026-11-01', ends_on: null, version: 2, persisted: true, reason: null, offering: 'payroll_service', hours_source: 'manual',
  intake_adapter: null, client_portal_enabled: false, employee_portal_enabled: false,
  options: { tips: { default: 'already_paid_out' }, client_portal: { sensitive_documents_visible: true } },
};
const settings = [
  layered('tips.default', 'already_paid_out', 'client', { firm_default_value: 'paid_in_check', inherited_value: 'paid_in_check' }),
  layered('overtime.mode', 'source_reports', 'firm', { firm_default_value: 'source_reports' }),
  layered('workweek.alignment', 'warn_if_offset', 'firm', { firm_default_value: 'warn_if_offset' }),
  layered('client_portal.sensitive_documents_visible', true, 'client', { inherited_value: false }),
  layered('employee_portal.former_access_years', 5, 'firm', { firm_default_value: 5 }),
];
const fixture = (overrides: Partial<OperatingProfileResponse> = {}): OperatingProfileResponse => ({
  client_name: 'Example Client B', as_of: '2026-12-07', lock_version: 3, effective: version, history: [version], catalog,
  editable_keys: catalog.map((field) => field.id), locked_keys: [], available_effective_dates: ['2026-12-14', '2026-12-28'],
  offering_presets: {}, connected_source_active: false,
  layered_settings: { legacy_pinned: false, intake_format: null, firm_default: { version: 4, effective_on: '2026-12-01', options: {} }, settings },
  ...overrides,
});

function open() {
  render(
    <MemoryRouter initialEntries={['/companies/34/operating-profile']}>
      <Routes><Route path="/companies/:companyId/operating-profile" element={<ClientOperatingProfile />} /></Routes>
    </MemoryRouter>,
  );
}
const field = (label: string) => screen.getByLabelText(label, { selector: 'select, input' });

/** Opens one part of the page, and its form when it can be edited. */
async function part(title: string): Promise<HTMLElement> {
  const toggle = await screen.findByRole('button', { name: title });
  if (toggle.getAttribute('aria-expanded') !== 'true') fireEvent.click(toggle);
  const body = document.getElementById(toggle.getAttribute('aria-controls')!)!;
  const edit = within(body).queryByRole('button', { name: /^Edit / });
  if (edit) fireEvent.click(edit);
  return body;
}
const FILES = 'Payroll files you import';

beforeEach(() => {
  vi.resetAllMocks();
  window.history.replaceState(null, '', '/');
  actor.orgAdmin = true;
  actor.clientConfiguration = true;
  selfApproval.forbidden = false;
  workspace.supportToken = null;
  workspace.company = null;
  vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture());
});
afterEach(cleanup);

// Typing-heavy journeys; leave room on a busy CI runner.
describe('Operating profile layered settings', { timeout: 15_000 }, () => {
  it('leaves out Time lock settings in a support view and on a practice copy, where the server refuses them', async () => {
    const shown = async () => {
      open();
      await screen.findByRole('button', { name: FILES });
      const found = screen.queryByText('Time lock settings') !== null;
      expect(screen.queryByRole('button', { name: 'Time lock' }) !== null).toBe(found);
      cleanup();
      return found;
    };
    workspace.company = { id: 34, test_workspace: false };
    expect(await shown()).toBe(true);
    workspace.company = { id: 34, test_workspace: true, demo: true };
    expect(await shown()).toBe(true);
    workspace.company = { id: 34, test_workspace: true };
    expect(await shown()).toBe(false);
    workspace.company = { id: 34, test_workspace: false };
    workspace.supportToken = 'x'.repeat(43);
    expect(await shown()).toBe(false);
  });

  it('lists every part in page order, all closed', async () => {
    open();
    await screen.findByRole('button', { name: FILES });
    const parts = [...document.querySelectorAll<HTMLElement>('[data-section-toggle]')];
    expect(parts.map((button) => document.getElementById(button.getAttribute('aria-labelledby')!)!.textContent)).toEqual([
      FILES, 'Client portal', 'Employee app', 'Modules', 'Time lock', 'Approvers can approve their own time', 'Firm defaults', 'Past changes',
    ]);
    expect(parts.every((button) => button.getAttribute('aria-expanded') === 'false')).toBe(true);
  });

  it('drops the Own time approval part when the grants endpoint refuses, and brings them back for another company', async () => {
    function SwitchCompany() {
      const navigate = useNavigate();
      return <button type="button" onClick={() => navigate('/companies/35/operating-profile')}>Switch company</button>;
    }
    selfApproval.forbidden = true;
    render(
      <MemoryRouter initialEntries={['/companies/34/operating-profile']}>
        <SwitchCompany />
        <Routes><Route path="/companies/:companyId/operating-profile" element={<ClientOperatingProfile />} /></Routes>
      </MemoryRouter>,
    );
    await screen.findByRole('button', { name: 'Time lock' });
    await vi.waitFor(() => expect(screen.queryByRole('button', { name: 'Approvers can approve their own time' })).toBeNull());
    expect(document.getElementById('profile-self-approval')).toBeNull();

    selfApproval.forbidden = false;
    fireEvent.click(screen.getByRole('button', { name: 'Switch company' }));
    expect(await screen.findByText('Self-approval settings')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Approvers can approve their own time' })).toBeTruthy();
    expect(document.getElementById('profile-self-approval')).toBeTruthy();
  });

  it('names Kind of Employer codes in plain English', async () => {
    const kind: CatalogEntry = { ...entry, id: 'year_end.kind_of_employer', label: 'Year-end kind of employer (W-3SS / EFW2)', section: 'year_end', storage: 'option',
      type: 'enum', default: 'N', allowed: ['N', 'F', 'S', 'T', 'Y'] };
    vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture({ catalog: [...catalog, kind], editable_keys: [...catalog.map((item) => item.id), kind.id] }));
    open();
    await part('Year-end contact');
    const select = await screen.findByRole('combobox', { name: 'Year-end kind of employer (W-3SS / EFW2)' });
    expect(within(select).getAllByRole('option').map((option) => option.textContent)).toEqual([
      'N — None apply (most private employers)', 'F — Federal government', 'S — State or local government',
      'T — Tax-exempt 501(c), not government', 'Y — State or local government 501(c)',
    ]);
  });

  it('starts inherited settings from layered_settings and sends only real edits', async () => {
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture(), saved: version });
    open();
    await part(FILES);
    const user = userEvent.setup();
    // The stored options don't have the pair; layered_settings does, so nothing falls back to the platform default.
    expect(await screen.findByRole('combobox', { name: 'Overtime calculation mode' })).toHaveProperty('value', 'source_reports');
    expect(field('Workweek alignment policy')).toHaveProperty('value', 'warn_if_offset');
    expect(screen.queryByText(/Warn if offset requires Source reports/)).toBeNull();

    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await part('Employee app');
    expect(field('Former employee portal access window (years)')).toHaveProperty('value', '5');
    fireEvent.change(field('Former employee portal access window (years)'), { target: { value: '7' } });
    expect(screen.getByText('Saving makes this a client override; it then stays put when the firm default changes.')).toBeTruthy();
    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-12-14');
    fireEvent.change(screen.getByLabelText('Reason for change'), { target: { value: 'Client asked for a longer window' } });
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, {
      effective_on: '2026-12-14', reason: 'Client asked for a longer window', lock_version: 3, changes: { 'employee_portal.former_access_years': 7 },
    });
  });

  it('starts a scheduled version’s reset setting from what it inherits then, not the old value it still stores', async () => {
    // Version 3 starts Dec 14 and reset its tip treatment: options keep the old value, explicit_override_keys no longer lists it.
    const scheduled = {
      ...version, id: 10, version: 3, effective_on: '2026-12-14', legacy_pinned: false,
      explicit_override_keys: ['client_portal.sensitive_documents_visible', 'employee_portal.former_access_years'],
      options: { tips: { default: 'paid_in_check' }, client_portal: { sensitive_documents_visible: true }, employee_portal: { former_access_years: 4 } },
    };
    vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture({
      history: [scheduled, version],
      scheduled_layered_settings: { legacy_pinned: false, intake_format: null, firm_default: { version: 5, effective_on: '2026-12-10', options: {} }, settings: [
        layered('tips.default', 'already_paid_out', 'firm', { firm_default_value: 'already_paid_out' }),
        layered('overtime.mode', 'weekly_split', 'firm', { firm_default_value: 'weekly_split' }),
        layered('workweek.alignment', 'aligned', 'firm', { firm_default_value: 'aligned' }),
        layered('client_portal.sensitive_documents_visible', true, 'client', { inherited_value: false }),
        layered('employee_portal.former_access_years', 4, 'client', { inherited_value: 6 }),
      ] },
    }));
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture(), saved: scheduled });
    open();
    const user = userEvent.setup();
    await part(FILES);
    expect(within(document.getElementById('profile-section-intake-body')!).getByText(/A change is already set to start Dec 14, 2026/)).toBeTruthy();
    // Inherited on Dec 14 (the firm's, from its version 5), not the stored paid_in_check, nor today's client override.
    expect(field('Default tip treatment')).toHaveProperty('value', 'already_paid_out');
    expect(field('Overtime calculation mode')).toHaveProperty('value', 'weekly_split');
    expect(screen.queryByRole('button', { name: 'Reset Default tip treatment to inherited' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    fireEvent.click(screen.getByRole('button', { name: `Edit ${FILES}` }));
    await part('Employee app');
    // The version's own overrides keep their stored values.
    expect(field('Former employee portal access window (years)')).toHaveProperty('value', '4');
    // Each setting's layer, inherited value and Reset describe version 3, not today's version 2.
    const meta = (key: string) => within(document.querySelector<HTMLElement>(`[data-setting-meta="${key}"]`)!);
    expect(meta('tips.default').getByText('Firm default')).toBeTruthy();
    expect(meta('tips.default').queryByText('Client override')).toBeNull();
    expect(meta('employee_portal.former_access_years').getByText('Client override')).toBeTruthy();
    expect(meta('employee_portal.former_access_years').getByText(/Inherited value: 6 years\./)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Reset Former employee portal access window (years) to inherited' }));
    const reset = screen.getByRole('dialog', { name: 'Reset Former employee portal access window (years) to inherited?' });
    // “Now” is version 3’s own value, not today’s 5 years from the firm.
    expect(within(reset).getAllByRole('cell')[0].textContent).toBe('4 yearsClient override');
    await user.click(within(reset).getByRole('button', { name: 'Cancel' }));

    fireEvent.change(field('Former employee portal access window (years)'), { target: { value: '8' } });
    const app = within(await part('Employee app'));
    await user.selectOptions(app.getByLabelText('Starts on'), '2026-12-14');
    fireEvent.change(app.getByLabelText('Reason for change'), { target: { value: 'Longer window' } });
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    // The reset setting isn't sent back, so it keeps inheriting.
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, {
      effective_on: '2026-12-14', reason: 'Longer window', lock_version: 3, changes: { 'employee_portal.former_access_years': 8 },
    });
  });

  it('keeps a scheduled reset’s inherited workbook overtime when only one of the pair is edited', async () => {
    // Version 3 (Dec 14) reset the overtime pair; a semimonthly hours workbook inherits source-reported overtime then.
    const scheduled = {
      ...version, id: 10, version: 3, effective_on: '2026-12-14', legacy_pinned: false, hours_source: 'intake_adapter', intake_adapter: 'cornerstone_workbook',
      explicit_override_keys: ['tips.default', 'client_portal.sensitive_documents_visible', 'employee_portal.former_access_years'],
      options: { ...version.options, overtime: { mode: 'weekly_split' }, workweek: { alignment: 'aligned' } },
    };
    vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture({
      history: [scheduled, version],
      scheduled_layered_settings: { legacy_pinned: false, intake_format: 'cornerstone_workbook', firm_default: null, settings: [
        layered('tips.default', 'already_paid_out', 'client', { inherited_value: 'paid_in_check' }),
        layered('overtime.mode', 'source_reports', 'workbook'),
        layered('workweek.alignment', 'warn_if_offset', 'workbook'),
        layered('client_portal.sensitive_documents_visible', true, 'client', { inherited_value: false }),
        layered('employee_portal.former_access_years', 5, 'client'),
      ] },
    }));
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture(), saved: scheduled });
    open();
    await part(FILES);
    const user = userEvent.setup();
    expect(await screen.findByRole('combobox', { name: 'Overtime calculation mode' })).toHaveProperty('value', 'source_reports');
    expect(field('Workweek alignment policy')).toHaveProperty('value', 'warn_if_offset');

    // Overtime alone, away from Source reports, is blocked while the inherited alignment warns on offset.
    await user.selectOptions(field('Overtime calculation mode'), 'weekly_split');
    expect(screen.getByText(/Warn if offset requires Source reports/)).toBeTruthy();
    expect(field('Workweek alignment policy')).toHaveProperty('value', 'warn_if_offset');
    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-12-14');
    fireEvent.change(screen.getByLabelText('Reason for change'), { target: { value: 'Align workweeks' } });
    expect((screen.getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(true);

    // Alignment alone sends only the alignment; overtime still shows the inherited Source reports.
    await user.selectOptions(field('Overtime calculation mode'), 'source_reports');
    await user.selectOptions(field('Workweek alignment policy'), 'aligned');
    expect(field('Overtime calculation mode')).toHaveProperty('value', 'source_reports');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, {
      effective_on: '2026-12-14', reason: 'Align workweeks', lock_version: 3, changes: { 'workweek.alignment': 'aligned' },
    });
  });

  it('shows every provenance label payroll can report', async () => {
    const all = fixture({ layered_settings: { legacy_pinned: false, intake_format: 'cornerstone_workbook', firm_default: null, settings: [
      layered('tips.default', 'paid_in_check', 'adapter'), layered('overtime.mode', 'source_reports', 'workbook'),
      layered('workweek.alignment', 'warn_if_offset', 'workbook'), layered('client_portal.sensitive_documents_visible', false, 'platform'),
      layered('employee_portal.former_access_years', 3, 'plan'),
    ] } });
    vi.mocked(operatingProfileApi.get).mockResolvedValue(all);
    open();
    for (const label of ['Adapter/Legacy settings', 'Workbook default', 'Platform default', 'Plan default']) {
      expect((await screen.findAllByText(label)).length).toBeGreaterThan(0);
    }
    cleanup();
    vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture());
    open();
    expect((await screen.findAllByText('Client override')).length).toBe(2);
    expect(screen.getAllByText('Firm default').length).toBeGreaterThanOrEqual(3);
    cleanup();
    vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture({ layered_settings: { ...fixture().layered_settings!, legacy_pinned: true,
      settings: settings.map((setting) => ({ ...setting, provenance: 'Pinned to client', provenance_key: 'legacy_pinned' as const, explicit_override: false, inherits: false })) } }));
    open();
    expect((await screen.findAllByText('Pinned to client')).length).toBe(5);
  });

  it('names the layers inherited settings come from in the summary', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture({ layered_settings: { legacy_pinned: false, intake_format: 'cornerstone_workbook', firm_default: null, settings: [
      layered('tips.default', 'paid_in_check', 'client'), layered('overtime.mode', 'source_reports', 'workbook'),
      layered('workweek.alignment', 'warn_if_offset', 'workbook'), layered('client_portal.sensitive_documents_visible', false, 'plan'),
      layered('employee_portal.former_access_years', 2, 'platform'),
    ] } }));
    open();
    expect(await screen.findByText('1 firm-defaultable setting is this client’s own value (Client override); the rest are inherited (Workbook default, Plan default, Platform default).')).toBeTruthy();
  });

  it('drops an unsaved workbook overtime edit when the overtime pair is reset, so a later save can’t bring it back', async () => {
    const hours = { ...entry, id: 'hours_source', label: 'Hours source', section: 'core', storage: 'column' as const, type: 'enum' as const, default: 'manual', allowed: ['manual', 'intake_adapter'] };
    const adapter = { ...entry, id: 'intake_adapter', label: 'Intake adapter', section: 'core', storage: 'column' as const, type: 'nullable_enum' as const, default: null, allowed: ['cornerstone_workbook'] };
    const withWorkbook = fixture({
      catalog: [hours, adapter, ...catalog], editable_keys: ['hours_source', 'intake_adapter', ...catalog.map((field) => field.id)],
      workbook_overtime_defaults: { '2026-12-14': { overtime_mode: 'source_reports', workweek_alignment: 'warn_if_offset' } },
      layered_settings: { ...fixture().layered_settings!, settings: [
        settings[0],
        layered('overtime.mode', 'source_reports', 'client', { inherited_value: 'weekly_split' }),
        layered('workweek.alignment', 'warn_if_offset', 'client', { inherited_value: 'aligned' }),
        ...settings.slice(3),
      ] },
    });
    vi.mocked(operatingProfileApi.get).mockResolvedValue(withWorkbook);
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...withWorkbook, saved: version });
    open();
    await part(FILES);
    const user = userEvent.setup();
    // Switching to the hours workbook starts the pair from the workbook's defaults; then the user changes the mode.
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Hours source' }), 'cornerstone_workbook');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Overtime calculation mode' }), 'weekly_split');
    expect(field('Overtime calculation mode')).toHaveProperty('value', 'weekly_split');

    await user.click(screen.getByRole('button', { name: 'Reset Overtime calculation mode to inherited' }));
    const dialog = screen.getByRole('dialog');
    await user.type(within(dialog).getByLabelText('Reason for this change'), 'Follow the firm');
    await user.click(within(dialog).getByRole('button', { name: 'Reset to inherited' }));
    await screen.findByText(/reset to inherited/);
    // The hours source edit is kept; the stale overtime edit is gone, so the workbook default shows again.
    expect(field('Hours source')).toHaveProperty('value', 'cornerstone_workbook');
    expect(field('Overtime calculation mode')).toHaveProperty('value', 'source_reports');
  });

  it('lets a dormant portal preference be edited while its portal is off, saying when it applies', async () => {
    open();
    await part('Client portal');
    expect(field('Sensitive documents visible to client users')).toHaveProperty('disabled', false);
    await part('Employee app');
    expect(await screen.findByText('The employee app is off. You can still set this now; it takes effect once the employee app is turned on.')).toBeTruthy();
    expect(screen.getByText('The client portal is off. You can still set this now; it takes effect once the client portal is turned on.')).toBeTruthy();
    expect(field('Former employee portal access window (years)')).toHaveProperty('disabled', false);
  });

  it('resets a pay setting to inherited at the next draft pay period and says so', async () => {
    const after = fixture({ lock_version: 4, layered_settings: { ...fixture().layered_settings!, settings: [layered('tips.default', 'already_paid_out', 'client', { inherited_value: 'paid_in_check' }), ...settings.slice(1)] } });
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...after, saved: { ...version, version: 3, effective_on: '2026-12-14' } });
    open();
    await part(FILES);
    const user = userEvent.setup();
    expect(await screen.findByText(/Inherited value: Paid on the check\. Resetting changes pay, so it starts at a draft pay period\./)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Reset Default tip treatment to inherited' }));
    const dialog = screen.getByRole('dialog', { name: 'Reset Default tip treatment to inherited?' });
    const row = within(dialog).getByRole('row', { name: /Default tip treatment/ });
    expect(within(row).getAllByRole('cell').map((cell) => cell.textContent)).toEqual(['Already paid outClient override', 'Paid on the checkFirm default']);
    expect(within(dialog).getByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-14');
    expect(within(dialog).getByText(/This changes how pay is calculated/)).toBeTruthy();
    await user.type(within(dialog).getByLabelText('Reason for this change'), 'Follow the firm tip policy');
    await user.click(within(dialog).getByRole('button', { name: 'Reset to inherited' }));
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, {
      effective_on: '2026-12-14', reason: 'Follow the firm tip policy', lock_version: 3, reset_override_keys: ['tips.default'],
    });
    expect(await screen.findByText(/Default tip treatment reset to inherited, starting Dec 14, 2026 \(the start of a draft pay period, Guam ChST\)/)).toBeTruthy();
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('resets a portal preference today, and offers the next draft date in one click when the server needs it', async () => {
    const reset = settings.map((setting) => (setting.key === 'client_portal.sensitive_documents_visible'
      ? layered(setting.key, false, 'platform') : setting));
    vi.mocked(operatingProfileApi.update)
      .mockRejectedValueOnce(new ApiError('This would change pay settings payroll already uses from today. Choose the start of the next draft pay period (2026-12-14).', 422))
      .mockResolvedValueOnce({ ...fixture({ layered_settings: { ...fixture().layered_settings!, settings: reset } }), saved: version });
    open();
    await part('Client portal');
    const user = userEvent.setup();
    await user.click(await screen.findByRole('button', { name: 'Reset Sensitive documents visible to client users to inherited' }));
    const dialog = screen.getByRole('dialog');
    expect(within(dialog).getByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-07');
    expect(within(dialog).getByText('No pay amounts change, so this can start today.')).toBeTruthy();
    await user.type(within(dialog).getByLabelText('Reason for this change'), 'Use the platform default');
    await user.click(within(dialog).getByRole('button', { name: 'Reset to inherited' }));
    const alert = await within(dialog).findByRole('alert');
    expect(alert.textContent).toContain('Nothing was saved.');
    await user.click(within(alert).getByRole('button', { name: 'Schedule for Dec 14, 2026' }));
    expect(within(dialog).getByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-14');
    await user.click(within(dialog).getByRole('button', { name: 'Reset to inherited' }));
    expect(vi.mocked(operatingProfileApi.update).mock.calls[1][1]).toMatchObject({ effective_on: '2026-12-14', reset_override_keys: ['client_portal.sensitive_documents_visible'] });
  });

  it('adopts firm defaults for a legacy-pinned client and links to the firm defaults', async () => {
    const pinned = fixture({ layered_settings: { ...fixture().layered_settings!, legacy_pinned: true,
      settings: settings.map((setting) => ({ ...setting, provenance: 'Pinned to client', provenance_key: 'legacy_pinned' as const, explicit_override: false, inherits: false, value: setting.inherited_value })) } });
    vi.mocked(operatingProfileApi.get).mockResolvedValue(pinned);
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture(), saved: version });
    open();
    await part('Firm defaults');
    const user = userEvent.setup();
    expect(await screen.findByText(/This client is kept at its earlier values \(Pinned to client\)/)).toBeTruthy();
    const card = within(document.getElementById('profile-firm-defaults')!);
    expect(card.getByRole('link', { name: 'Firm defaults' }).getAttribute('href')).toBe('/settings/organization-package?tab=firm-defaults');
    expect(card.getByRole('link', { name: 'Close-out checklist' }).getAttribute('href')).toBe('/companies/34/closeout-checklist');
    await user.click(screen.getByRole('button', { name: 'Adopt firm defaults' }));
    const dialog = screen.getByRole('dialog', { name: 'Adopt firm defaults for Example Client B?' });
    // No resolved value moves, so adopting can start today.
    expect(within(dialog).getByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-07');
    await user.type(within(dialog).getByLabelText('Reason for this change'), 'Follow the firm');
    await user.click(within(dialog).getByRole('button', { name: 'Adopt firm defaults' }));
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, { effective_on: '2026-12-07', reason: 'Follow the firm', lock_version: 3, adopt_firm_defaults: true });
    expect(await screen.findByText(/Firm defaults adopted, in effect today\./)).toBeTruthy();
  });

  it('tells staff who can’t manage firm defaults who does, and links the checklist only with this client’s grant', async () => {
    actor.orgAdmin = false;
    open();
    await part('Firm defaults');
    expect(await screen.findByText('An organization admin manages the firm defaults.')).toBeTruthy();
    expect(within(document.getElementById('profile-firm-defaults')!).queryByRole('link', { name: 'Firm defaults' })).toBeNull();
    expect(screen.getByRole('link', { name: 'Close-out checklist' })).toBeTruthy();
    cleanup();
    actor.clientConfiguration = false;
    open();
    await part('Firm defaults');
    await screen.findByText('An organization admin manages the firm defaults.');
    expect(screen.queryByRole('link', { name: 'Close-out checklist' })).toBeNull();
  });

  it('offers Reset to inherited on a legacy-pinned pay setting that shows its workbook layer', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture({ layered_settings: { ...fixture().layered_settings!, legacy_pinned: true, settings: [
      layered('tips.default', 'paid_in_check', 'adapter', { explicit_override: false, inherits: false }),
      layered('overtime.mode', 'source_reports', 'workbook', { explicit_override: false, inherits: false, inherited_value: 'weekly_split' }),
      layered('workweek.alignment', 'warn_if_offset', 'workbook', { explicit_override: false, inherits: false, inherited_value: 'aligned' }),
      ...settings.slice(3).map((setting) => ({ ...setting, provenance: 'Pinned to client', provenance_key: 'legacy_pinned' as const, explicit_override: false, inherits: false })),
    ] } }));
    open();
    await part(FILES);
    expect(await screen.findByRole('button', { name: 'Reset Overtime calculation mode to inherited' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Reset Default tip treatment to inherited' })).toBeTruthy();
  });
});
