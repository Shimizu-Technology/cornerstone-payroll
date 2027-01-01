// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { operatingProfileApi, type CatalogEntry, type OperatingProfileResponse } from '@/services/operating-profile';
import { ClientOperatingProfile } from './ClientOperatingProfile';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';

const lifecycleMocks = vi.hoisted(() => ({ retry: vi.fn(), revert: vi.fn() }));
vi.mock('@/services/staff-employee-lifecycle', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/staff-employee-lifecycle')>(),
  staffEmployeeLifecycleApi: { retryActivation: lifecycleMocks.retry, revertActivation: lifecycleMocks.revert },
}));
const authMocks = vi.hoisted(() => ({ capabilities: [] as string[], signedIn: false }));
vi.mock('@/contexts/AuthContext', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/contexts/AuthContext')>(),
  useOptionalAuth: () => authMocks.signedIn
    ? { isAdmin: false, hasCapability: (capability: string) => authMocks.capabilities.includes(capability) }
    : null,
}));
vi.mock('@/contexts/CompanyContext', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/contexts/CompanyContext')>();
  return {
    ...actual,
    useCompany: () => {
      const context = actual.useCompany();
      if (!authMocks.capabilities.includes('manage_client_configuration')) return context;
      return { ...context, companies: [{ id: 34, client_capabilities: ['manage_client_configuration'] }] };
    },
  };
});
vi.mock('@/components/timekeeping/TimeLockSettings', () => ({ TimeLockSettings: () => <p>Time lock settings</p> }));
vi.mock('@/components/timekeeping/SelfApprovalSettings', () => ({ SelfApprovalSettings: () => <p>Self-approval settings</p> }));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));
vi.mock('@/services/operating-profile', () => ({
  operatingProfileApi: { get: vi.fn(), update: vi.fn(), updatePrimaryHoursSource: vi.fn() },
}));

const baseEntry = { section: 'core', storage: 'column', type: 'enum', what: 'How this setting works.', example: 'Example', effect: 'Effect', requires: [] } as const;
const catalog: CatalogEntry[] = [
  { ...baseEntry, requires: [], id: 'offering', label: 'Service offering', default: 'payroll_service', allowed: ['payroll_service', 'workforce_suite'] },
  { ...baseEntry, requires: [], id: 'hours_source', label: 'Hours source', default: 'manual', allowed: ['manual', 'connected_app', 'intake_adapter', 'salaried_only'] },
  { ...baseEntry, requires: ['hours_source=intake_adapter'], id: 'intake_adapter', label: 'Intake adapter',
    type: 'nullable_enum', default: null, allowed: ['mosa_revel', 'spike_email', 'cornerstone_workbook'] },
  { ...baseEntry, requires: [], id: 'intake_rules_format', label: 'File format for intake rules', section: 'intake', storage: 'column',
    type: 'nullable_enum', default: 'inherit', allowed: ['inherit', 'mosa_revel', 'spike_email', 'cornerstone_workbook'] },
  { ...baseEntry, requires: ['hours_source=intake_adapter'], id: 'intake.required_sources', label: 'Required intake sources',
    section: 'intake', storage: 'option', type: 'nullable_string_array', default: null, allowed: null },
  { ...baseEntry, requires: [], id: 'overtime.mode', label: 'Overtime calculation mode', section: 'intake', storage: 'option',
    default: 'weekly_split', allowed: ['weekly_split', 'source_reports'] },
  { ...baseEntry, requires: [], id: 'workweek.alignment', label: 'Workweek alignment policy', section: 'intake', storage: 'option',
    default: 'aligned', allowed: ['aligned', 'warn_if_offset'] },
  { ...baseEntry, requires: ['client_portal_enabled'], id: 'client_portal.employee_lifecycle_mode',
    label: 'Employee lifecycle mode', section: 'client_portal', storage: 'option', type: 'enum',
    default: 'approval_first', allowed: ['approval_first', 'client_managed'], locked_until_milestone: 4 },
  { ...baseEntry, requires: [], id: 'employee_portal_enabled', label: 'Employee portal enabled', section: 'employee_portal', type: 'boolean', default: false, allowed: [true, false], locked_until_milestone: 4 },
  { ...baseEntry, requires: ['employee_portal_enabled'], id: 'employee_portal.former_access_years',
    label: 'Former employee portal access window (years)', section: 'employee_portal', storage: 'option',
    type: 'integer', default: 6, allowed: { min: 1, max: 10 } },
  { ...baseEntry, requires: [], id: 'tips.default', label: 'Tips default', section: 'intake', storage: 'option', default: 'paid_in_check', allowed: ['paid_in_check', 'already_paid_out'] },
];

const version = {
  id: 9, effective_on: '2026-01-01', ends_on: null, version: 1, persisted: true, reason: null,
  offering: 'payroll_service', hours_source: 'manual', intake_adapter: null, client_portal_enabled: false,
  employee_portal_enabled: false, options: { tips: { default: 'paid_in_check' } },
};
const fixture: OperatingProfileResponse = {
  client_name: 'Fictional Test Client', as_of: '2026-11-23', lock_version: 0, effective: version, history: [version],
  catalog, editable_keys: catalog.map((field) => field.id), locked_keys: ['client_portal.employee_lifecycle_mode', 'employee_portal_enabled'],
  available_effective_dates: ['2026-11-16', '2026-11-30'],
  offering_presets: { workforce_suite: { hours_source: 'connected_app' } }, connected_source_active: false,
};

function open() {
  render(
    <MemoryRouter initialEntries={['/companies/34/operating-profile']}>
      <Routes><Route path="/companies/:companyId/operating-profile" element={<ClientOperatingProfile />} /></Routes>
    </MemoryRouter>,
  );
}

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

async function fillDraft() {
  const user = userEvent.setup();
  await part(FILES);
  await user.selectOptions(await screen.findByRole('combobox', { name: 'Tips default' }), 'already_paid_out');
  fireEvent.change(screen.getByLabelText('Starts on'), { target: { value: '2026-11-16' } });
  await user.type(screen.getByLabelText('Reason for change'), 'Document the tips payment workflow');
  return user;
}

const guamTime = (time: string) => new Date(`${time}+10:00`);

beforeEach(() => {
  vi.resetAllMocks();
  window.history.replaceState(null, '', '/');
  vi.useFakeTimers({ toFake: ['Date'], now: guamTime('2026-11-23T09:00:00') });
  authMocks.signedIn = false;
  authMocks.capabilities = [];
  vi.mocked(operatingProfileApi.get).mockResolvedValue(fixture);
});

afterEach(() => { cleanup(); vi.useRealTimers(); setClerkImpersonating(false); });

describe('Client operating profile editor', () => {
  it('shows the profile read only during Sign in as, with no save, and says why once', async () => {
    setClerkImpersonating(true);
    open();
    const files = await part(FILES);
    expect(files.querySelector('[data-setting="tips.default"] dd')?.textContent).toContain('Paid on the check');
    expect(files.querySelector('[data-setting="hours_source"] dd')?.textContent).toBe('Manual entry');
    expect(within(files).queryByRole('combobox')).toBeNull();
    expect(screen.queryByRole('button', { name: /^Edit/ })).toBeNull();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByText('Save changes')).toBeNull();
    expect(operatingProfileApi.update).not.toHaveBeenCalled();
  });

  it.each([
    { source: 'manual', adapter: null, label: 'Manual entry' },
    { source: 'connected_app', adapter: null, label: 'Connected time tracking (AIRE)' },
    { source: 'salaried_only', adapter: null, label: 'Salaried only' },
    { source: 'intake_adapter', adapter: 'mosa_revel', label: 'Revel hours + change workbook' },
    { source: 'intake_adapter', adapter: 'spike_email', label: 'Spike email' },
    { source: 'intake_adapter', adapter: 'cornerstone_workbook', label: 'Cornerstone payroll workbook' },
  ])('displays $label and leaves the saved hours source out of an unrelated update', async ({ source, adapter, label }) => {
    const effective = { ...version, hours_source: source, intake_adapter: adapter };
    const profile = { ...fixture, effective, history: [effective] };
    vi.mocked(operatingProfileApi.get).mockResolvedValue(profile);
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...profile, saved: effective });
    open();
    await part(FILES);

    const user = userEvent.setup();
    const hoursSource = await screen.findByRole('combobox', { name: 'Hours source' });
    expect(hoursSource).toHaveProperty('value', adapter ?? source);
    expect(within(hoursSource).getByRole('option', { name: label })).toHaveProperty('selected', true);

    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-11-16');
    await user.type(screen.getByLabelText('Reason for change'), 'Document the tips workflow');
    const save = screen.getByRole('button', { name: 'Save changes' });
    expect(save).toHaveProperty('disabled', true);
    await user.click(save);
    expect(operatingProfileApi.update).not.toHaveBeenCalled();

    await user.selectOptions(screen.getByRole('combobox', { name: 'Tips default' }), 'already_paid_out');
    await user.click(save);
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      changes: { 'tips.default': 'already_paid_out' },
    }));
  });

  it('saves the primary independently of the existing portal and payroll rules', async () => {
    const hoursSources = {
      primary: { key: 'connected_app', label: 'Connected time tracking (AIRE)' },
      secondary: [
        { key: 'manual', label: 'Manual entry' },
        { key: 'mosa_revel', label: 'Revel hours + change workbook' },
      ],
      portal_format: { key: 'mosa_revel', label: 'Revel hours + change workbook' },
      available_primary_keys: ['manual', 'mosa_revel', 'connected_app'],
    };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, hours_sources: hoursSources });
    vi.mocked(operatingProfileApi.updatePrimaryHoursSource).mockResolvedValue({
      ...fixture, hours_sources: { ...hoursSources, primary: hoursSources.secondary[0] },
    });
    open();
    await part('Where hours come from');

    const user = userEvent.setup();
    const source = await screen.findByRole('combobox', { name: 'Primary hours source' });
    expect(source).toHaveProperty('value', 'connected_app');

    await user.selectOptions(source, 'manual');
    await user.type(screen.getByLabelText('Reason for changing the primary hours source'), 'Manual hours for new runs');
    await user.click(screen.getByRole('button', { name: 'Save primary hours source' }));

    expect(operatingProfileApi.updatePrimaryHoursSource).toHaveBeenCalledWith(34, {
      primary_hours_source: 'manual', expected_primary_hours_source: 'connected_app', reason: 'Manual hours for new runs',
    });
    expect(operatingProfileApi.update).not.toHaveBeenCalled();
    expect(await screen.findByText('Primary hours source saved for new pay runs.')).toBeTruthy();
  });

  it('clears a file rules format without submitting a primary or legacy hours source change', async () => {
    const effective = { ...version, hours_source: 'salaried_only', intake_rules_format: 'mosa_revel' };
    const profile = { ...fixture, effective, history: [effective], hours_sources: {
      primary: { key: 'connected_app', label: 'Connected time tracking (AIRE)' },
      secondary: [{ key: 'mosa_revel', label: 'Revel hours + change workbook' }],
      portal_format: { key: 'mosa_revel', label: 'Revel hours + change workbook' },
      available_primary_keys: ['connected_app', 'mosa_revel'],
    } };
    vi.mocked(operatingProfileApi.get).mockResolvedValue(profile);
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...profile, saved: effective });
    open();
    await part(FILES);

    const user = userEvent.setup();
    const format = await screen.findByRole('combobox', { name: 'File format for intake rules' });
    expect(format).toHaveProperty('value', 'mosa_revel');
    await user.selectOptions(format, '');
    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-11-16');
    await user.type(screen.getByLabelText('Reason for change'), 'Use default intake rules');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      changes: { 'intake_rules_format': null },
    }));
    expect(operatingProfileApi.updatePrimaryHoursSource).not.toHaveBeenCalled();
  });

  it('keeps the original profile lock and draft when the primary save returns a concurrent edit', async () => {
    const hoursSources = {
      primary: { key: 'connected_app', label: 'Connected time tracking (AIRE)' },
      secondary: [{ key: 'manual', label: 'Manual entry' }],
      portal_format: null, available_primary_keys: ['connected_app', 'manual'],
    };
    const initial = { ...fixture, hours_sources: hoursSources, lock_version: 3 };
    const concurrent = { ...version, options: { ...version.options, tips: { default: 'already_paid_out' } } };
    vi.mocked(operatingProfileApi.get).mockResolvedValue(initial);
    vi.mocked(operatingProfileApi.updatePrimaryHoursSource).mockResolvedValue({
      ...initial, effective: concurrent, history: [concurrent], lock_version: 4,
      hours_sources: { ...hoursSources, primary: hoursSources.secondary[0] },
    });
    vi.mocked(operatingProfileApi.update).mockRejectedValue(new ApiError('The operating profile changed. Reload the latest version before saving.', 409));
    open();

    const user = userEvent.setup();
    await part(FILES);
    await user.selectOptions(screen.getByRole('combobox', { name: 'Overtime calculation mode' }), 'source_reports');
    await part('Where hours come from');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Primary hours source' }), 'manual');
    await user.type(screen.getByLabelText('Reason for changing the primary hours source'), 'Manual for later runs');
    await user.click(screen.getByRole('button', { name: 'Save primary hours source' }));
    await screen.findByText('Primary hours source saved for new pay runs.');
    await part(FILES);
    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-11-16');
    await user.type(screen.getByLabelText('Reason for change'), 'Record source-reported overtime');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      lock_version: 3, changes: { 'overtime.mode': 'source_reports' },
    }));
    expect(await screen.findByText(/The operating profile changed/)).toBeTruthy();
  });

  it('uses the currently selected rules format in the readiness warning', async () => {
    const effective = { ...version, hours_source: 'intake_adapter', intake_adapter: 'mosa_revel', intake_rules_format: 'inherit' };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture, effective, history: [effective], payroll_intake_source_types: ['cornerstone_workbook'],
      hours_sources: {
        primary: { key: 'manual', label: 'Manual entry' }, secondary: [], portal_format: null, available_primary_keys: ['manual'],
      },
    });
    open();
    await part(FILES);

    expect(await screen.findByText(/Revel hours \+ change workbook is disabled/)).toBeTruthy();
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'File format for intake rules' }), 'cornerstone_workbook');
    expect(screen.queryByText(/Revel hours \+ change workbook is disabled/)).toBeNull();
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'File format for intake rules' }), 'spike_email');
    expect(screen.getByText(/Spike email is disabled/)).toBeTruthy();
  });

  it('allows staff to select Salaried only', async () => {
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture, saved: version });
    open();
    await part(FILES);

    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Hours source' }), 'salaried_only');
    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-11-16');
    await user.type(screen.getByLabelText('Reason for change'), 'This client has only salaried employees');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      changes: { hours_source: 'salaried_only' },
    }));
  });

  it.each([false, true])('uses the effective client portal switch (%s) when the workbook is the portal format', async (enabled) => {
    const effective = { ...version, client_portal_enabled: enabled };
    const scheduled = { ...effective, version: 2, effective_on: '2026-11-30', client_portal_enabled: !enabled };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture,
      effective,
      history: [scheduled, effective],
      payroll_intake_source_types: ['cornerstone_workbook'],
      workbook_setup: { portal_selected: true, earliest_draft_date: null, drafts: {} },
    });
    open();

    const ready = 'Ready: clients see the hours workbook in Pay period files.';
    const off = 'The client portal is off.';
    expect(await screen.findAllByText(enabled ? ready : off)).toHaveLength(enabled ? 1 : 2);
    expect(screen.queryByText(enabled ? off : ready)).toBeNull();
  });

  it('blocks a weekly split draft with Warn if offset and lets staff correct it before saving', async () => {
    const workbook = {
      ...version, hours_source: 'intake_adapter', intake_adapter: 'cornerstone_workbook',
      options: { overtime: { mode: 'source_reports' }, workweek: { alignment: 'warn_if_offset' } },
    };
    const profile = { ...fixture, effective: workbook, history: [workbook], payroll_intake_source_types: ['cornerstone_workbook'] };
    vi.mocked(operatingProfileApi.get).mockResolvedValue(profile);
    const saved = { ...workbook, version: 2, options: { overtime: { mode: 'weekly_split' }, workweek: { alignment: 'aligned' } } };
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...profile, effective: saved, history: [saved, workbook], saved });
    open();
    await part(FILES);

    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Overtime calculation mode' }), 'weekly_split');
    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-11-16');
    await user.type(screen.getByLabelText('Reason for change'), 'Use weekly split');

    const save = screen.getByRole('button', { name: 'Save changes' });
    const guidance = 'Warn if offset requires Source reports. Set Overtime calculation mode to Source reports, or set Workweek alignment policy to Aligned.';
    expect(save).toHaveProperty('disabled', true);
    expect(screen.getByText(guidance)).toBeTruthy();
    await user.click(save);
    expect(operatingProfileApi.update).not.toHaveBeenCalled();

    await user.selectOptions(screen.getByRole('combobox', { name: 'Workweek alignment policy' }), 'aligned');
    expect(screen.queryByText(guidance)).toBeNull();
    await user.click(save);
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      changes: { 'overtime.mode': 'weekly_split', 'workweek.alignment': 'aligned' },
    }));
    expect(await screen.findByText('Saved. Starts Jan 1, 2026.')).toBeTruthy();
  });

  it('shows and submits workbook defaults for the selected effective date', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture,
      workbook_overtime_defaults: { '2026-11-30': { overtime_mode: 'source_reports', workweek_alignment: 'warn_if_offset' } },
    });
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture, saved: version });
    open();
    await part(FILES);

    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Hours source' }), 'cornerstone_workbook');
    expect(screen.queryByRole('combobox', { name: 'Intake adapter' })).toBeNull();
    expect(screen.getByRole('heading', { name: 'Hours workbook setup' })).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Enable the hours workbook in Edit Client' })).toBeTruthy();
    const overtimeMode = screen.getByRole('combobox', { name: 'Overtime calculation mode' });
    const alignment = screen.getByRole('combobox', { name: 'Workweek alignment policy' });
    expect(overtimeMode).toHaveProperty('value', 'weekly_split');

    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-11-30');
    expect(overtimeMode).toHaveProperty('value', 'source_reports');
    expect(alignment).toHaveProperty('value', 'warn_if_offset');
    await user.type(screen.getByLabelText('Reason for change'), 'Use the hours workbook');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      effective_on: '2026-11-30',
      changes: { hours_source: 'intake_adapter', intake_adapter: 'cornerstone_workbook',
        'overtime.mode': 'source_reports', 'workweek.alignment': 'warn_if_offset' },
    }));
  });

  it('can replace an incompatible workbook override with the same overtime mode as the old hours source in one save', async () => {
    const connected = { ...version, hours_source: 'connected_app', options: { overtime: { mode: 'source_reports' } } };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture, effective: connected, history: [connected],
      workbook_overtime_defaults: { '2026-11-16': { overtime_mode: 'weekly_split', workweek_alignment: 'aligned' } },
    });
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture, saved: version });
    open();
    await part(FILES);

    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Hours source' }), 'cornerstone_workbook');
    const overtimeMode = screen.getByRole('combobox', { name: 'Overtime calculation mode' });
    expect(overtimeMode).toHaveProperty('value', 'weekly_split');
    expect(screen.getByText(/this pay period’s workbook needs source-reported overtime/i)).toBeTruthy();
    await user.selectOptions(overtimeMode, 'source_reports');
    expect(screen.getByRole('combobox', { name: 'Workweek alignment policy' })).toHaveProperty('value', 'warn_if_offset');
    await user.selectOptions(screen.getByLabelText('Starts on'), '2026-11-16');
    await user.type(screen.getByLabelText('Reason for change'), 'Use source reports');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      changes: { hours_source: 'intake_adapter', intake_adapter: 'cornerstone_workbook',
        'overtime.mode': 'source_reports', 'workweek.alignment': 'warn_if_offset' },
    }));
  });

  it('warns when the saved rules use a disabled format and clears the warning for an enabled format', async () => {
    authMocks.signedIn = true;
    authMocks.capabilities = ['manage_client_configuration'];
    const revelVersion = { ...version, hours_source: 'intake_adapter', intake_adapter: 'mosa_revel' };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture,
      history: [revelVersion],
      effective: revelVersion,
      payroll_intake_source_types: ['cornerstone_workbook'],
    });
    open();
    await part(FILES);

    const warning = /Revel hours \+ change workbook is disabled for this client/;
    expect(await screen.findByText(warning)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Edit Client' }).getAttribute('href')).toBe('/settings/clients?edit=34#payroll-file-formats');

    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'Hours source' }), 'cornerstone_workbook');
    expect(screen.queryByText(warning)).toBeNull();
  });

  it('submits only changed settings with the lock token and displays the saved version', async () => {
    const saved = { ...version, id: 10, version: 2, effective_on: '2026-11-16', options: { tips: { default: 'already_paid_out' } } };
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture, history: [saved, version], effective: saved, lock_version: 1, saved });
    open();

    const user = await fillDraft();
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, {
      effective_on: '2026-11-16',
      reason: 'Document the tips payment workflow',
      lock_version: 0,
      changes: { 'tips.default': 'already_paid_out' },
    });
    expect(await screen.findByText('Saved. Starts Nov 16, 2026.')).toBeTruthy();
    // The save button sits far below the message, so focus moves to it like the other save paths.
    await waitFor(() => expect(document.activeElement?.textContent).toBe('Saved. Starts Nov 16, 2026.'));
    // The form closes back to what's set now.
    expect(screen.queryByRole('combobox', { name: 'Tips default' })).toBeNull();
    expect(document.querySelector('[data-setting="tips.default"] dd')?.textContent).toContain('Already paid out');
  });

  it('explains a missing draft pay period only once there is a change to save', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, available_effective_dates: [] });
    open();
    await part(FILES);

    const user = userEvent.setup();
    const tips = await screen.findByRole('combobox', { name: 'Tips default' });
    expect(screen.queryByText(/No draft pay periods/)).toBeNull();
    expect(screen.queryByText(/need a draft pay period/)).toBeNull();
    expect(screen.getByLabelText('Starts on').getAttribute('aria-describedby')).toBeNull();

    await user.selectOptions(tips, 'already_paid_out');
    const help = screen.getByText('These changes need a draft pay period to start in, and none is available yet. Create the next pay period, then save.');
    expect(screen.getByLabelText('Starts on').getAttribute('aria-describedby')).toBe(help.id);
    expect(help.closest('[role="alert"]')).toBeNull();
  });

  describe('settings that can start today', () => {
    const phone: CatalogEntry = { ...baseEntry, requires: [], id: 'employee_portal.phone_sign_in', label: 'Employees can sign in with a phone number',
      section: 'employee_portal', storage: 'option', type: 'boolean', default: false, allowed: [true, false] };
    const withPhone = { ...fixture, catalog: [...catalog, phone], editable_keys: [...fixture.editable_keys, phone.id],
      available_effective_dates: [] as string[], today_forward_keys: [phone.id] };

    it('saves one from today with no draft pay period open', async () => {
      vi.mocked(operatingProfileApi.get).mockResolvedValue(withPhone);
      const saved = { ...version, version: 2, effective_on: fixture.as_of };
      vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...withPhone, saved });
      open();

      const user = userEvent.setup();
      await part('Employee app');
      await user.selectOptions(screen.getByRole('combobox', { name: phone.label }), 'on');
      const date = screen.getByLabelText('Starts on') as HTMLSelectElement;
      expect(date.value).toBe('2026-11-23');
      expect(within(date).getByRole('option', { name: 'Today (Nov 23, 2026)' })).toBeTruthy();
      expect(screen.getByText('These settings don’t affect pay, so they can start today.')).toBeTruthy();
      await user.type(screen.getByLabelText('Reason for change'), 'Staff have no email');
      await user.click(screen.getByRole('button', { name: 'Save changes' }));
      expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
        effective_on: '2026-11-23', changes: { [phone.id]: true },
      }));
    });

    it.each([
      [['2026-12-06'], 'The version scheduled for Dec 6, 2026 gets them too.'],
      [['2026-12-20', '2026-12-06'], 'The versions already scheduled get them too.'],
    ])('says scheduled versions get the change too (%s)', async (dates, help) => {
      const scheduled = dates.map((effective_on, index) => ({ ...version, id: 90 - index, version: 9 - index, effective_on }));
      vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...withPhone, history: [...scheduled, ...fixture.history] });
      open();
      await part('Employee app');
      await userEvent.setup().selectOptions(screen.getByRole('combobox', { name: phone.label }), 'on');
      expect(screen.getByText(`These settings don’t affect pay, so they can start today. ${help}`)).toBeTruthy();
    });

    describe('on a page left open past Guam midnight', () => {
      const overnight = { ...withPhone, available_effective_dates: ['2026-12-06'],
        history: [{ ...version, id: 9, version: 2, effective_on: '2026-11-24' }, ...fixture.history] };
      const passMidnight = () => act(() => {
        vi.setSystemTime(guamTime('2026-11-24T00:00:05'));
        window.dispatchEvent(new Event('focus'));
      });
      const start = async () => {
        vi.mocked(operatingProfileApi.get).mockResolvedValue(overnight);
        vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...overnight, saved: version });
        open();
        const user = userEvent.setup();
        await part('Employee app');
        await user.selectOptions(screen.getByRole('combobox', { name: phone.label }), 'on');
        await user.type(screen.getByLabelText('Reason for change'), 'Staff have no email');
        return { user, date: screen.getByLabelText('Starts on') as HTMLSelectElement };
      };
      const submitted = async (user: ReturnType<typeof userEvent.setup>) => {
        await user.click(screen.getByRole('button', { name: 'Save changes' }));
        return vi.mocked(operatingProfileApi.update).mock.calls[0][1].effective_on;
      };

      it.each(['left as Today', 'picked Today'])('saves the new day when the date was %s', async choice => {
        const { user, date } = await start();
        if (choice === 'picked Today') {
          await user.selectOptions(date, '2026-12-06');
          await user.selectOptions(date, '2026-11-23');
        }
        expect(screen.getByText(/The version scheduled for Nov 24, 2026 gets them too/)).toBeTruthy();
        passMidnight();
        expect(date.value).toBe('2026-11-24');
        expect(within(date).getAllByRole('option', { name: /^Today/ }).map(option => option.textContent)).toEqual(['Today (Nov 24, 2026)']);
        expect(within(date).queryByRole('option', { name: /Nov 23, 2026/ })).toBeNull();
        // That version is in effect now, so it's no longer scheduled.
        expect(screen.queryByText(/gets them too/)).toBeNull();
        expect(await submitted(user)).toBe('2026-11-24');
      });

      it('keeps a draft pay period date someone picked', async () => {
        const { user, date } = await start();
        await user.selectOptions(date, '2026-12-06');
        passMidnight();
        expect(date.value).toBe('2026-12-06');
        expect(await submitted(user)).toBe('2026-12-06');
      });
    });

    it('still starts today while a pay setting in another part waits for a draft pay period', async () => {
      vi.mocked(operatingProfileApi.get).mockResolvedValue(withPhone);
      vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...withPhone, lock_version: 1, saved: { ...version, effective_on: fixture.as_of } });
      open();

      const user = userEvent.setup();
      await part(FILES);
      await user.selectOptions(screen.getByRole('combobox', { name: 'Tips default' }), 'already_paid_out');
      expect((screen.getByLabelText('Starts on') as HTMLSelectElement).value).toBe('');
      expect((screen.getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(true);

      const app = within(await part('Employee app'));
      await user.selectOptions(app.getByRole('combobox', { name: phone.label }), 'on');
      expect((app.getByLabelText('Starts on') as HTMLSelectElement).value).toBe('2026-11-23');
      await user.type(app.getByLabelText('Reason for change'), 'Staff have no email');
      await user.click(app.getByRole('button', { name: 'Save changes' }));
      expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({ effective_on: '2026-11-23', changes: { [phone.id]: true } }));
    });
  });

  it('shows the real state of a setting the employee app switch controls and links there', async () => {
    authMocks.signedIn = true;
    authMocks.capabilities = ['manage_employee_app_switch'];
    const subdomain: CatalogEntry = { ...baseEntry, requires: [], id: 'subdomain_enabled', label: 'Company web address for the employee app',
      section: 'platform', storage: 'option', type: 'boolean', default: false, allowed: [true, false], locked_until_milestone: 4,
      managed_by_employee_app_switch: true };
    const time: CatalogEntry = { ...baseEntry, requires: [], id: 'time_module_enabled', label: 'Built-in time tracking module enabled',
      section: 'platform', storage: 'option', type: 'boolean', default: false, allowed: [true, false], locked_until_milestone: 6 };
    const effective = { ...version, options: { ...version.options, subdomain_enabled: true } };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture, catalog: [...catalog, subdomain, time], effective, history: [effective],
      locked_keys: [...fixture.locked_keys, 'subdomain_enabled', 'time_module_enabled'],
    });
    open();
    await part('Employee app');

    const link = await screen.findByRole('link', { name: 'Change on Turn employee app on or off' });
    expect(link.getAttribute('href')).toBe('/companies/34/employee-app/switch');
    expect(link.parentElement?.textContent).toBe('On ·Change on Turn employee app on or off');
    // Milestone-locked settings the switch doesn't control (time tracking, the fixture's portal flag) still say they're coming.
    expect(screen.getAllByText('Off · Coming soon')).toHaveLength(2);
  });

  it('keeps the On/Off state but sends staff without switch access to an admin', async () => {
    authMocks.signedIn = true;
    authMocks.capabilities = ['payroll_operations'];
    const subdomain: CatalogEntry = { ...baseEntry, requires: [], id: 'subdomain_enabled', label: 'Company web address for the employee app',
      section: 'platform', storage: 'option', type: 'boolean', default: false, allowed: [true, false], locked_until_milestone: 4,
      managed_by_employee_app_switch: true };
    const effective = { ...version, options: { ...version.options, subdomain_enabled: true } };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture, catalog: [...catalog, subdomain], effective, history: [effective], locked_keys: [...fixture.locked_keys, 'subdomain_enabled'],
    });
    open();

    const guidance = await screen.findByText('Ask an admin with access to the employee app switch to change it.');
    expect(guidance.parentElement?.textContent).toBe('On ·Ask an admin with access to the employee app switch to change it.');
    expect(screen.queryByRole('link', { name: 'Change on Turn employee app on or off' })).toBeNull();
  });

  it('applies the offering preset and warns when there is no active connected source', async () => {
    open();
    await part('Client portal');
    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Service offering preset' }), 'workforce_suite');

    // The preset reaches a setting in another part, which opens for editing and says so here.
    expect(screen.getByText('Preset applied. It isn’t saved yet. It also filled in settings under “Payroll files you import”. Save there too.')).toBeTruthy();
    await part(FILES);
    expect((screen.getByRole('combobox', { name: 'Hours source' }) as HTMLSelectElement).value).toBe('connected_app');
    expect(screen.getByText('This client has no active connected time source.')).toBeTruthy();
    await part('Employee app');
    expect(screen.getByText('Off · Coming soon')).toBeTruthy();
    expect(screen.getByText('Cornerstone approves first · Coming soon')).toBeTruthy();
    expect(screen.queryByText(/Milestone/)).toBeNull();
    expect(screen.queryByRole('combobox', { name: 'Employee lifecycle mode' })).toBeNull();
    expect(screen.queryByRole('combobox', { name: 'Employee portal enabled' })).toBeNull();
    // A dormant preference: editable before the employee portal launches.
    expect((screen.getByRole('spinbutton', { name: /Former employee/ }) as HTMLInputElement).value).toBe('6');
    expect(operatingProfileApi.update).not.toHaveBeenCalled();
  });

  it('keeps the manager’s hours source when applying a preset', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, editable_keys: ['offering'] });
    open();
    await part('Client portal');
    await userEvent.setup().selectOptions(screen.getByRole('combobox', { name: 'Service offering preset' }), 'workforce_suite');

    expect(document.querySelector('[data-setting="hours_source"] dd')?.textContent).toBe('Manual entry');
    expect(screen.queryByText(/Save there too/)).toBeNull();
    expect(screen.getByText(/Kept Hours source/)).toBeTruthy();
  });

  it('shows read-only settings and exposes help explaining the setting, effect and example', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, editable_keys: [] });
    open();

    expect(await screen.findByText('You can see these settings but not change them.')).toBeTruthy();
    const files = await part(FILES);
    expect(files.querySelector('[data-setting="hours_source"] dd')?.textContent).toBe('Manual entry');
    expect(screen.queryByRole('button', { name: /^Edit/ })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Save changes' })).toBeNull();

    const help = screen.getByRole('button', { name: 'Help for Hours source' });
    const popoverId = help.getAttribute('popovertarget');
    const popover = document.getElementById(popoverId ?? '');
    expect(popover?.getAttribute('popover')).toBe('auto');
    expect(popover?.textContent).toContain('How this setting works.');
    expect(popover?.textContent).toContain('Effect');
    expect(popover?.textContent).toContain('Example');
  });

  it('clears the adapter and any specific source requirements when switching away from intake', async () => {
    const intake = { ...version, hours_source: 'intake_adapter', intake_adapter: 'mosa_revel',
      options: { intake: { required_sources: ['revel_pdf'] } } };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, effective: intake, history: [intake] });
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture, saved: version });
    open();

    const user = await fillDraft();
    await user.selectOptions(screen.getByRole('combobox', { name: 'Hours source' }), 'manual');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      changes: { 'tips.default': 'already_paid_out', hours_source: 'manual', intake_adapter: null, 'intake.required_sources': null },
    }));
  });

  it.each([
    { mode: 'inherit', initial: ['revel_pdf'], expected: null },
    { mode: 'single', initial: null, expected: [] },
    { mode: 'list', initial: [], expected: ['revel_pdf', 'workbook'] },
  ])('submits the $mode source mode and trims blank list items', async ({ mode, initial, expected }) => {
    const intake = { ...version, hours_source: 'intake_adapter', intake_adapter: 'mosa_revel',
      options: { intake: { required_sources: initial } } };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, effective: intake, history: [intake] });
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...fixture, saved: intake });
    open();

    const user = await fillDraft();
    const sourceMode = screen.getByRole('combobox', { name: 'Required intake sources' }) as HTMLSelectElement;
    expect(sourceMode.value).toBe(initial === null ? 'inherit' : initial.length === 0 ? 'single' : 'list');
    await user.selectOptions(sourceMode, mode);
    if (mode === 'list') {
      await user.type(screen.getByLabelText('Source roles'), ' revel_pdf, , workbook, ');
    }
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({
      changes: { 'tips.default': 'already_paid_out', 'intake.required_sources': expected },
    }));
  });

  it('preserves the draft on rejection and asks for an explicit reload on conflict', async () => {
    vi.mocked(operatingProfileApi.update)
      .mockRejectedValueOnce(new ApiError('Use the start of a draft pay period.', 422))
      .mockRejectedValueOnce(new ApiError('The operating profile changed.', 409));
    open();

    const user = await fillDraft();
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    expect((await screen.findByRole('alert')).textContent).toContain('Use the start of a draft pay period.');
    expect((screen.getByLabelText('Reason for change') as HTMLTextAreaElement).value).toBe('Document the tips payment workflow');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));
    await user.click(await screen.findByRole('button', { name: 'Reload and discard draft' }));
    await waitFor(() => expect(operatingProfileApi.get).toHaveBeenCalledTimes(2));
    // The part that was open reopens.
    expect((await screen.findByRole('button', { name: FILES })).getAttribute('aria-expanded')).toBe('true');
    await part(FILES);
    expect((await screen.findByRole('combobox', { name: 'Tips default' }) as HTMLSelectElement).value).toBe('paid_in_check');
  });
});

describe('Parts of How this client runs', () => {
  const contact: CatalogEntry = { ...baseEntry, requires: [], id: 'year_end.contact.name', label: 'Year-end contact name', section: 'year_end',
    storage: 'option', type: 'nullable_string', default: null, allowed: null };
  const phone: CatalogEntry = { ...baseEntry, requires: [], id: 'employee_portal.phone_sign_in', label: 'Employees can sign in with a phone number',
    section: 'employee_portal', storage: 'option', type: 'boolean', default: false, allowed: [true, false] };
  const profile = { ...fixture, catalog: [...catalog, contact, phone], editable_keys: [...fixture.editable_keys, contact.id, phone.id] };
  const toggle = (name: string) => screen.getByRole('button', { name });

  it('opens one part at a time and saves only that part, keeping what was typed in another', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue(profile);
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...profile, lock_version: 1, saved: version });
    open();
    const user = userEvent.setup();

    await part(FILES);
    await user.selectOptions(screen.getByRole('combobox', { name: 'Tips default' }), 'already_paid_out');
    const app = within(await part('Employee app'));
    expect(toggle(FILES).getAttribute('aria-expanded')).toBe('false');
    expect(within(toggle(FILES)).getByText('Not saved yet')).toBeTruthy();

    await user.selectOptions(app.getByRole('combobox', { name: phone.label }), 'on');
    await user.selectOptions(app.getByLabelText('Starts on'), '2026-11-16');
    await user.type(app.getByLabelText('Reason for change'), 'Staff have no email');
    await user.click(app.getByRole('button', { name: 'Save changes' }));
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, {
      effective_on: '2026-11-16', reason: 'Staff have no email', lock_version: 0, changes: { [phone.id]: true },
    });
    await screen.findByText('Saved. Starts Jan 1, 2026.');

    await part(FILES);
    expect((screen.getByRole('combobox', { name: 'Tips default' }) as HTMLSelectElement).value).toBe('already_paid_out');
  });

  it('cancels one part without touching another', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue(profile);
    open();
    const user = userEvent.setup();
    await part(FILES);
    await user.selectOptions(screen.getByRole('combobox', { name: 'Tips default' }), 'already_paid_out');
    const app = within(await part('Employee app'));
    await user.selectOptions(app.getByRole('combobox', { name: phone.label }), 'on');
    await user.click(app.getByRole('button', { name: 'Cancel' }));

    expect(within(toggle('Employee app')).queryByText('Not saved yet')).toBeNull();
    expect(within(toggle(FILES)).getByText('Not saved yet')).toBeTruthy();
    expect(operatingProfileApi.update).not.toHaveBeenCalled();
  });

  it('says in words what is set, and which parts change payroll', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue(profile);
    open();
    const files = await screen.findByRole('button', { name: FILES });
    expect(within(files).getByText(/Tips are paid on the check\./)).toBeTruthy();
    expect(within(files).getByText('Changes payroll')).toBeTruthy();
    expect(within(toggle('Employee app')).getByText('Doesn’t change pay')).toBeTruthy();
    expect(within(toggle('Year-end contact')).queryByText('Notes only')).toBeNull();
    const yearEnd = await part('Year-end contact');
    expect(within(yearEnd).getAllByText('A note only. W-2GU and W-3SS forms use the one in Edit Client.').length).toBeGreaterThan(0);
  });

  it('doesn’t call the year-end part notes only while one of its settings changes the year-end review', async () => {
    const proposals = { ...contact, id: 'year_end.native_box12_proposals', label: 'Draft tips and overtime proposals', type: 'boolean' as const };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...profile, catalog: [...profile.catalog, proposals] });
    open();
    const yearEnd = await part('Year-end contact');
    expect(within(toggle('Year-end contact')).queryByText('Notes only')).toBeNull();
    expect(within(yearEnd).getByText(/Shows suggested amounts in year-end review/)).toBeTruthy();
  });

  it.each([
    ['#profile-section-intake', FILES], ['#profile-section-core', 'Client portal'], ['#profile-section-platform', 'Employee app'],
    ['#profile-section-year_end', 'Year-end contact'], ['#profile-version-history', 'Past changes'],
  ])('opens the right part from %s', async (hash, title) => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue(profile);
    render(
      <MemoryRouter initialEntries={[`/companies/34/operating-profile${hash}`]}>
        <Routes><Route path="/companies/:companyId/operating-profile" element={<ClientOperatingProfile />} /></Routes>
      </MemoryRouter>,
    );
    expect((await screen.findByRole('button', { name: title })).getAttribute('aria-expanded')).toBe('true');
    expect(screen.getAllByRole('button', { expanded: true })).toHaveLength(1);
  });
});

describe('Employee lifecycle controls', () => {
  const lifecycle = 'client_portal.employee_lifecycle_mode';
  const pendingChecks = {
    pending_non_address_change_requests_count: 2,
    active_intake_window: true,
    qualifying_staff_notification_recipients_count: 0,
    ready: false,
    blockers: [],
    lifecycle_mode_activation_status: 'blocked' as const,
    lifecycle_mode_activation_blockers: {
      pending_non_address_change_requests_count: 1, active_intake_window: true, qualifying_staff_notification_recipients_count: 0,
    },
    scheduled_effective_on: '2026-11-16',
  };

  it('keeps the mode control locked and hides deprecated review-first settings', async () => {
    const deprecated = { ...catalog.find(field => field.id === lifecycle)!, id: 'client_portal.review_first.pay', label: 'Legacy review-first pay', deprecated: true };
    const catalogDeprecated = { ...deprecated, id: 'client_portal.retired_option', label: 'Retired option' };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, catalog: [...catalog, deprecated, catalogDeprecated],
      editable_keys: [...fixture.editable_keys, catalogDeprecated.id] });
    open();
    await screen.findByText(/Cornerstone approves first · Coming soon/);
    expect(screen.queryByRole('combobox', { name: 'Employee lifecycle mode' })).toBeNull();
    expect(screen.queryByText('Legacy review-first pay')).toBeNull();
    expect(screen.queryByText('Retired option')).toBeNull();
    expect(screen.queryByText('Scheduled employee lifecycle switch blocked')).toBeNull();
  });

  it('renders each preflight requirement and retries through the activation endpoint', async () => {
    lifecycleMocks.retry.mockResolvedValue({ ...fixture, employee_lifecycle_preflight: { ...pendingChecks, lifecycle_mode_activation_status: 'active' } });
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, locked_keys: [], employee_lifecycle_preflight: pendingChecks });
    open();
    await part('Client portal');
    const blocked = (await screen.findByRole('heading', { name: 'Scheduled employee lifecycle switch blocked' })).closest('[role=status]') as HTMLElement;
    const preflight = screen.getByRole('heading', { name: 'Before switching to client-managed mode' }).parentElement!;
    expect(within(blocked).getByText('1 pending employee change request to review.')).toBeTruthy();
    expect(within(preflight).getByText('2 pending employee change requests to review.')).toBeTruthy();
    for (const section of [blocked, preflight]) {
      expect(within(section).getByRole('link', { name: 'Review change requests' })).toHaveProperty('pathname', '/companies/34/client-change-requests');
      expect(within(section).getByRole('link', { name: 'Open employee entry settings' })).toHaveProperty('pathname', '/companies/34/employees');
      expect(within(section).getByRole('link', { name: 'Manage notification recipients' }).getAttribute('href')).toBe('/companies/34/client-documents#portal-alert-recipients');
    }
    fireEvent.click(screen.getByRole('button', { name: 'Retry activation' }));
    await screen.findByText('Client-managed mode is active.');
    expect(lifecycleMocks.retry).toHaveBeenCalledWith(34);
  });

  it.each([
    ['blocked', 'Changes to people and pay wait for your approval.'],
    ['scheduled', 'Changes to people and pay wait for your approval.'],
    ['active', 'The client changes people and pay, and you check after.'],
  ] as const)('says who changes people now, not what was chosen, when the switch is %s', async (status, words) => {
    const portal: CatalogEntry = { ...baseEntry, requires: [], id: 'client_portal_enabled', label: 'Client portal enabled', section: 'client_portal',
      type: 'boolean', default: false, allowed: [true, false] };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, locked_keys: [], catalog: [...catalog, portal],
      effective: { ...version, client_portal_enabled: true, options: { ...version.options, client_portal: { employee_lifecycle_mode: 'client_managed' } } },
      employee_lifecycle_preflight: { ...pendingChecks, lifecycle_mode_activation_status: status } });
    open();
    expect((await screen.findByRole('button', { name: 'Client portal' })).textContent).toContain(words);
  });

  it('shows a blocked switch but no retry or revert during Sign in as', async () => {
    setClerkImpersonating(true);
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, locked_keys: [], employee_lifecycle_preflight: pendingChecks });
    open();
    expect(await screen.findByRole('heading', { name: 'Scheduled employee lifecycle switch blocked' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Retry activation' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Revert to Cornerstone approval' })).toBeNull();
  });

  it('explains by Save why the selected mode cannot be saved', async () => {
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, locked_keys: [], employee_lifecycle_preflight: {
      ...pendingChecks, lifecycle_mode_activation_status: 'inactive',
    } });
    open();
    await part('Client portal');
    fireEvent.change(screen.getByRole('combobox', { name: 'Employee lifecycle mode' }), { target: { value: 'client_managed' } });
    fireEvent.change(screen.getByLabelText('Starts on'), { target: { value: '2026-11-16' } });
    fireEvent.change(screen.getByLabelText('Reason for change'), { target: { value: 'They keep their own records' } });
    const save = screen.getByRole('button', { name: 'Save changes' });
    expect(save).toHaveProperty('disabled', true);
    expect(within(save.closest('form')!).getByText(/Resolve the employee lifecycle preflight checks above/)).toBeTruthy();
  });

  it('reverts the blocked scheduled version using its effective date, reason and lock token', async () => {
    lifecycleMocks.revert.mockResolvedValue({ ...fixture, employee_lifecycle_preflight: { ...pendingChecks, lifecycle_mode_activation_status: 'inactive' } });
    vi.mocked(operatingProfileApi.get).mockResolvedValue({ ...fixture, lock_version: 4, locked_keys: [], employee_lifecycle_preflight: pendingChecks });
    open();
    fireEvent.click(await screen.findByRole('button', { name: 'Revert to Cornerstone approval' }));
    fireEvent.change(screen.getByLabelText('Reason for reverting'), { target: { value: 'Keep current employee approvals.' } });
    fireEvent.click(screen.getByRole('button', { name: 'Revert mode' }));
    await screen.findByText('The scheduled switch was reverted.');
    expect(lifecycleMocks.revert).toHaveBeenCalledWith(34, {
      effective_on: '2026-11-16', lock_version: 4, reason: 'Keep current employee approvals.',
    });
  });

  it('rebases untouched settings from the activation response while preserving local edits', async () => {
    const serverChanged = {
      ...version,
      id: 11,
      version: 2,
      hours_source: 'connected_app',
      options: { tips: { default: 'paid_in_check' }, client_portal: { employee_lifecycle_mode: 'client_managed' } },
    };
    const activatedResponse: OperatingProfileResponse = {
      ...fixture,
      lock_version: 2,
      locked_keys: [],
      effective: serverChanged,
      history: [serverChanged, version],
      employee_lifecycle_preflight: { ...pendingChecks, lifecycle_mode_activation_status: 'active' },
    };
    const saved = {
      ...serverChanged,
      id: 12,
      version: 3,
      effective_on: '2026-11-16',
      options: { tips: { default: 'already_paid_out' }, client_portal: { employee_lifecycle_mode: 'client_managed' } },
    };
    lifecycleMocks.retry.mockResolvedValue(activatedResponse);
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture,
      lock_version: 1,
      locked_keys: [],
      employee_lifecycle_preflight: pendingChecks,
    });
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...activatedResponse, lock_version: 3, effective: saved, history: [saved, serverChanged], saved });

    open();
    await part(FILES);
    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Tips default' }), 'already_paid_out');
    await user.click(screen.getByRole('button', { name: 'Retry activation' }));
    await screen.findByText('Client-managed mode is active.');

    expect((screen.getByRole('combobox', { name: 'Hours source' }) as HTMLSelectElement).value).toBe('connected_app');
    expect((screen.getByRole('combobox', { name: 'Tips default' }) as HTMLSelectElement).value).toBe('already_paid_out');

    fireEvent.change(screen.getByLabelText('Starts on'), { target: { value: '2026-11-16' } });
    await user.type(screen.getByLabelText('Reason for change'), 'Preserve local tips edit without overwriting hours source');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, {
      effective_on: '2026-11-16',
      reason: 'Preserve local tips edit without overwriting hours source',
      lock_version: 2,
      changes: { 'tips.default': 'already_paid_out' },
    });
  });

  it('lets an authorized user select client_managed when preflights pass and enforces mode-change capability', async () => {
    const readyPreflight = {
      ...pendingChecks,
      pending_non_address_change_requests_count: 0,
      active_intake_window: false,
      qualifying_staff_notification_recipients_count: 2,
      ready: true,
      lifecycle_mode_activation_status: 'inactive' as const,
      lifecycle_mode_activation_blockers: {},
      scheduled_effective_on: null,
    };
    const saved = {
      ...version, id: 13, version: 2, effective_on: '2026-11-16', client_portal_enabled: true,
      options: { tips: { default: 'paid_in_check' }, client_portal: { employee_lifecycle_mode: 'client_managed' } },
    };
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture,
      effective: { ...version, client_portal_enabled: true },
      history: [{ ...version, client_portal_enabled: true }],
      locked_keys: ['employee_portal_enabled'],
      employee_lifecycle_preflight: readyPreflight,
    });
    vi.mocked(operatingProfileApi.update).mockResolvedValue({
      ...fixture,
      locked_keys: ['employee_portal_enabled'],
      effective: saved,
      history: [saved, version],
      lock_version: 1,
      employee_lifecycle_preflight: { ...readyPreflight, lifecycle_mode_activation_status: 'active' },
      saved,
    });

    open();
    await part('Client portal');
    const user = userEvent.setup();
    const modeSelect = await screen.findByRole('combobox', { name: 'Employee lifecycle mode' }) as HTMLSelectElement;
    expect(modeSelect.disabled).toBe(false);
    expect(modeSelect.value).toBe('approval_first');
    expect(screen.getByText('No pending employee change requests')).toBeTruthy();
    expect(screen.getByText('2 staff notification recipients configured')).toBeTruthy();

    await user.selectOptions(modeSelect, 'client_managed');
    fireEvent.change(screen.getByLabelText('Starts on'), { target: { value: '2026-11-16' } });
    await user.type(screen.getByLabelText('Reason for change'), 'Enable client-managed mode after preflights');
    await user.click(screen.getByRole('button', { name: 'Save changes' }));

    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, {
      effective_on: '2026-11-16',
      reason: 'Enable client-managed mode after preflights',
      lock_version: 0,
      changes: { [lifecycle]: 'client_managed' },
    });

    cleanup();

    // Without mode-change capability (e.g., manager), the unlocked selector stays disabled while preflights remain visible.
    vi.mocked(operatingProfileApi.get).mockResolvedValue({
      ...fixture,
      locked_keys: ['employee_portal_enabled'],
      editable_keys: fixture.editable_keys.filter(key => key !== lifecycle),
      employee_lifecycle_preflight: readyPreflight,
    });
    open();
    await part('Client portal');
    const readOnlySelect = screen.getByRole('combobox', { name: 'Employee lifecycle mode' }) as HTMLSelectElement;
    expect(readOnlySelect.disabled).toBe(true);
    expect(screen.getByText('No pending employee change requests')).toBeTruthy();
  });
});
