// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError, authApi } from '@/services/api';
import { firmConfigDefaultsApi, type FirmConfigDefaults, type FirmDefaultOption } from '@/services/firm-config-defaults';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { organizationAccess, type OrganizationLock, type OrganizationRole } from './access';
import { FirmDefaultsPanel } from './FirmDefaultsPanel';

vi.mock('@/services/firm-config-defaults', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/firm-config-defaults')>(),
  firmConfigDefaultsApi: { get: vi.fn(), update: vi.fn() },
}));
const clock = vi.hoisted(() => ({ today: '2026-12-07' }));
vi.mock('@/lib/payrollBusinessDate', () => ({ guamBusinessDate: () => clock.today }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeCompany: { id: 7, name: 'Example Client', organization_id: 1, active: true, payroll_environment: 'live' },
}) }));

const setting = (key: string, label: string, type: 'enum' | 'boolean' | 'integer', allowed: FirmDefaultOption['settings'][number]['allowed'], platform_default: string | number | boolean) =>
  ({ key, label, type, allowed, platform_default });
const options: FirmDefaultOption[] = [
  { key: 'tips.default', keys: ['tips.default'], owning_module: 'core.payroll', pay_calc: true, validation: '', help_text: 'How imported tips default.',
    settings: [setting('tips.default', 'Default tip treatment', 'enum', ['paid_in_check', 'already_paid_out'], 'paid_in_check')] },
  { key: 'overtime.mode+workweek.alignment', keys: ['overtime.mode', 'workweek.alignment'], owning_module: 'core.payroll', pay_calc: true, validation: '',
    help_text: 'How overtime is determined.', settings: [
      setting('overtime.mode', 'Overtime calculation mode', 'enum', ['source_reports', 'weekly_split', 'total_as_regular_warn_over_80', 'daily_records'], 'weekly_split'),
      setting('workweek.alignment', 'Workweek alignment policy', 'enum', ['aligned', 'warn_if_offset'], 'aligned'),
    ] },
  { key: 'client_portal.sensitive_documents_visible', keys: ['client_portal.sensitive_documents_visible'], owning_module: 'company.portals_and_hr', pay_calc: false,
    validation: '', help_text: 'Whether client portal users can see sensitive documents.',
    settings: [setting('client_portal.sensitive_documents_visible', 'Sensitive documents visible to client users', 'boolean', [true, false], false)] },
  { key: 'employee_portal.former_access_years', keys: ['employee_portal.former_access_years'], owning_module: 'company.portals_and_hr', pay_calc: false,
    validation: '', help_text: 'How many years former employees keep access.',
    settings: [setting('employee_portal.former_access_years', 'Former employee portal access window (years)', 'integer', { min: 1, max: 10 }, 2)] },
];

const version = (overrides: Partial<NonNullable<FirmConfigDefaults['effective']>> = {}) => ({
  id: 41, version: 3, effective_on: '2026-12-01', ends_on: null, superseded_at: null, lock_version: 0,
  options: { 'tips.default': 'paid_in_check' }, changed_by_id: 2, reason: 'First defaults', created_at: null, ...overrides,
});
const defaults = (overrides: Partial<FirmConfigDefaults> = {}): FirmConfigDefaults => ({
  organization_id: 1, organization_name: 'Example Firm', as_of: '2026-12-07', current_version: 3, effective: version(), scheduled: [], history: [version()],
  catalog: { version: 1, options, provenance_labels: [] }, inheriting_company_count: 4, ...overrides,
});

function open({ role = 'org_admin', lock = null }: { role?: OrganizationRole; lock?: OrganizationLock | null } = {}) {
  const access = organizationAccess({ organizationId: 1, organizationName: 'Example Firm', role, userId: 2, lock });
  return render(<MemoryRouter><FirmDefaultsPanel access={access} /></MemoryRouter>);
}

beforeEach(() => {
  vi.resetAllMocks();
  window.sessionStorage.clear();
  clock.today = '2026-12-07';
  vi.mocked(firmConfigDefaultsApi.get).mockResolvedValue(defaults());
});
afterEach(() => { cleanup(); setClerkImpersonating(false); });

// Typing-heavy journeys; leave room on a busy CI runner.
describe('Firm configuration defaults', { timeout: 15_000 }, () => {
  it('shows each setting’s value in use once, with two-way links', async () => {
    open();
    // The form shows each value in use once; there is no second list of the same settings above it.
    const tips = await screen.findByRole('region', { name: 'Are tips on an imported payroll paid on the check?' });
    expect(within(tips).getByRole('combobox', { name: 'Default tip treatment' })).toHaveProperty('value', 'paid_in_check');
    const overtime = screen.getByRole('region', { name: 'How is overtime worked out?' });
    expect(overtime.textContent).toContain('Used now: Weekly split, Aligned (standard setting)');
    expect(within(overtime).queryByRole('combobox')).toBeNull();
    expect(screen.queryByRole('table')).toBeNull();
    expect(screen.getByText('4 clients follow these settings.')).toBeTruthy();
    expect(screen.getByText(/Used since Dec 1, 2026 · Guam \(ChST\) \(version 3\)/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'See what Example Client uses' }).getAttribute('href')).toBe('/companies/7/operating-profile');
    expect(screen.getByRole('link', { name: 'Payday checklist' }).getAttribute('href')).toContain('tab=checklists');
  });

  it('says first that no client follows these settings, and that saving changes none', async () => {
    vi.mocked(firmConfigDefaultsApi.get).mockResolvedValue(defaults({ inheriting_company_count: 0 }));
    open();
    const notice = await screen.findByText('No clients follow these settings right now.');
    expect(notice.compareDocumentPosition(screen.getByRole('form', { name: 'Change firm defaults' })) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    await userEvent.setup().selectOptions(screen.getByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
    expect(screen.getByText('Saving changes 0 clients. It applies once a client follows these settings.')).toBeTruthy();
  });

  it('shows the firm defaults but no form to change them during Sign in as, and says why once', async () => {
    setClerkImpersonating(true);
    open();
    expect(await screen.findByRole('list', { name: 'Used now' })).toBeTruthy();
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('form', { name: 'Change firm defaults' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Save firm defaults' })).toBeNull();
  });

  it('saves all four allowlisted options with a Guam effective date and the current version', async () => {
    vi.mocked(firmConfigDefaultsApi.update).mockResolvedValue(defaults({
      current_version: 4, effective: version({ version: 4, effective_on: '2026-12-07' }), saved: version({ version: 4, effective_on: '2026-12-07' }),
    }));
    open();
    const user = userEvent.setup();
    const form = await screen.findByRole('form', { name: 'Change firm defaults' });
    expect(within(form).getByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-07');
    await user.selectOptions(within(form).getByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
    const overtime = within(form).getByRole('region', { name: 'How is overtime worked out?' });
    await user.click(within(overtime).getByLabelText('Choose for your firm'));
    await user.selectOptions(within(overtime).getByLabelText('Overtime calculation mode'), 'source_reports');
    await user.selectOptions(within(overtime).getByLabelText('Workweek alignment policy'), 'warn_if_offset');
    const sensitive = within(form).getByRole('region', { name: 'Can client users see documents marked sensitive?' });
    await user.click(within(sensitive).getByLabelText('Choose for your firm'));
    await user.selectOptions(within(sensitive).getByRole('combobox', { name: 'Sensitive documents visible to client users' }), 'true');
    const years = within(form).getByRole('region', { name: 'How long can former employees still sign in?' });
    await user.click(within(years).getByLabelText('Choose for your firm'));
    const input = within(years).getByRole('spinbutton', { name: 'Former employee portal access window (years)' });
    await user.clear(input);
    await user.type(input, '5');
    await user.type(within(form).getByLabelText('Reason for this change'), 'Firm policy for 2027');
    await user.click(within(form).getByRole('button', { name: 'Save firm defaults' }));

    expect(firmConfigDefaultsApi.update).toHaveBeenCalledWith(1, {
      effective_on: '2026-12-07', reason: 'Firm policy for 2027', expected_version: 3,
      options: {
        'tips.default': 'already_paid_out', 'overtime.mode': 'source_reports', 'workweek.alignment': 'warn_if_offset',
        'client_portal.sensitive_documents_visible': true, 'employee_portal.former_access_years': 5,
      },
    });
    expect(await screen.findByText(/Firm defaults saved, in effect today \(Dec 7, 2026 · Guam \(ChST\)\)/)).toBeTruthy();
    expect(window.sessionStorage.getItem('firm-defaults-draft:2:1')).toBeNull();
  });

  it('explains the one-week-at-a-time overtime rule in plain words and blocks Warn if offset without Source reports before submit', async () => {
    open();
    const user = userEvent.setup();
    const overtime = await screen.findByRole('region', { name: 'How is overtime worked out?' });
    await user.click(within(overtime).getByLabelText('Choose for your firm'));
    expect(within(overtime).getByText(/Overtime is counted one week at a time/)).toBeTruthy();
    const alignment = within(overtime).getByLabelText('Workweek alignment policy');
    expect(within(alignment).getByRole('option', { name: 'Warn if offset (needs Source reports)' })).toBeTruthy();
    await user.selectOptions(alignment, 'warn_if_offset');
    expect(within(overtime).getByRole('alert').textContent).toContain('Warn if offset only works with Source reports overtime');
    await user.type(screen.getByLabelText('Reason for this change'), 'Try it');
    const save = screen.getByRole('button', { name: 'Save firm defaults' });
    expect(save).toHaveProperty('disabled', true);

    await user.click(within(overtime).getByRole('button', { name: 'Use Source reports overtime' }));
    expect(within(overtime).getByLabelText('Overtime calculation mode')).toHaveProperty('value', 'source_reports');
    expect(within(overtime).queryByRole('alert')).toBeNull();
    expect(save).toHaveProperty('disabled', false);
  });

  it('surfaces a server-side pairing refusal for an inheriting company in plain English', async () => {
    vi.mocked(firmConfigDefaultsApi.update).mockRejectedValue(new ApiError(
      'Harbor Bakery: Warn if offset requires Source reports (29 CFR 778.104). Set Overtime calculation mode to Source reports, or set Workweek alignment policy to Aligned.', 422,
      undefined, { error: 'Harbor Bakery: Warn if offset requires Source reports (29 CFR 778.104).' },
    ));
    open();
    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
    await user.type(screen.getByLabelText('Reason for this change'), 'Change tips');
    await user.click(screen.getByRole('button', { name: 'Save firm defaults' }));
    expect((await screen.findByRole('alert')).textContent).toMatch(/Harbor Bakery: Warn if offset requires Source reports.*Nothing was saved\./);
  });

  it('names the blocking company and earliest safe date on an overlap, and sets that date in one click', async () => {
    vi.mocked(firmConfigDefaultsApi.update).mockRejectedValueOnce(new ApiError('blocked', 422, undefined, {
      error: 'Harbor Bakery has a committed pay period ending 2026-12-13 that inherits this setting. Choose an effective date on or after 2026-12-14.',
      code: 'pay_period_immutable', blocking_company_id: 8, blocking_company_name: 'Harbor Bakery', blocking_pay_period_id: 90,
      earliest_safe_effective_on: '2026-12-14',
    }));
    vi.mocked(firmConfigDefaultsApi.update).mockResolvedValueOnce(defaults({
      current_version: 4, scheduled: [version({ id: 42, version: 4, effective_on: '2026-12-14' })], saved: version({ id: 42, version: 4, effective_on: '2026-12-14' }),
    }));
    open();
    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
    await user.type(screen.getByLabelText('Reason for this change'), 'Change tips');
    await user.click(screen.getByRole('button', { name: 'Save firm defaults' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('Nothing was saved: this would change pay Harbor Bakery already calculated.');
    expect(alert.textContent).toContain('Client in the way: Harbor Bakery');
    expect(alert.textContent).toContain('Earliest date that works: Dec 14, 2026 · Guam (ChST)');
    await user.click(within(alert).getByRole('button', { name: 'Use Dec 14, 2026 as the effective date' }));
    expect(screen.getByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-14');
    await user.click(screen.getByRole('button', { name: 'Save firm defaults' }));
    expect(vi.mocked(firmConfigDefaultsApi.update).mock.calls[1][1]).toMatchObject({ effective_on: '2026-12-14' });
    expect(await screen.findByText(/scheduled to start Dec 14, 2026 · Guam \(ChST\)/)).toBeTruthy();
  });

  it('moves a today effective date forward when the page stays open past Guam midnight', async () => {
    open();
    const input = await screen.findByLabelText('Effective date · Guam (ChST)');
    expect(input).toHaveProperty('value', '2026-12-07');
    expect(input.getAttribute('min')).toBe('2026-12-07');
    clock.today = '2026-12-08';
    act(() => { window.dispatchEvent(new Event('focus')); });
    await waitFor(() => expect(input).toHaveProperty('value', '2026-12-08'));
    expect(input.getAttribute('min')).toBe('2026-12-08');
    expect(screen.getByText('Guam’s date changed, so the effective date moved to today (Dec 8, 2026).')).toBeTruthy();
  });

  it('starts a later save from the scheduled version in effect on its date, so a scheduled change is never undone', async () => {
    const scheduled = version({ id: 42, version: 4, effective_on: '2027-01-01', options: { 'tips.default': 'already_paid_out' }, reason: 'New year tips' });
    vi.mocked(firmConfigDefaultsApi.get).mockResolvedValue(defaults({ current_version: 4, scheduled: [scheduled], history: [scheduled, version()] }));
    vi.mocked(firmConfigDefaultsApi.update).mockResolvedValue(defaults({ current_version: 5, scheduled: [scheduled], saved: version({ id: 43, version: 5, effective_on: '2027-02-01' }) }));
    open();
    const user = userEvent.setup();
    const form = await screen.findByRole('form', { name: 'Change firm defaults' });
    fireEvent.change(within(form).getByLabelText('Effective date · Guam (ChST)'), { target: { value: '2027-02-01' } });
    // The tip default shown is the Jan 1 value the Feb 1 version would start from.
    expect(within(form).getByRole('combobox', { name: 'Default tip treatment' })).toHaveProperty('value', 'already_paid_out');
    const sensitive = within(form).getByRole('region', { name: 'Can client users see documents marked sensitive?' });
    await user.click(within(sensitive).getByLabelText('Choose for your firm'));
    await user.selectOptions(within(sensitive).getByRole('combobox', { name: 'Sensitive documents visible to client users' }), 'true');
    expect(within(form).getByText(/Sensitive documents visible to client users: standard setting → Visible to client users/)).toBeTruthy();
    expect(within(form).queryByText(/Default tip treatment:/)).toBeNull();
    await user.type(within(form).getByLabelText('Reason for this change'), 'Portal policy');
    await user.click(within(form).getByRole('button', { name: 'Save firm defaults' }));
    expect(firmConfigDefaultsApi.update).toHaveBeenCalledWith(1, {
      effective_on: '2027-02-01', reason: 'Portal policy', expected_version: 4,
      options: { 'tips.default': 'already_paid_out', 'client_portal.sensitive_documents_visible': true },
    });
  });

  it('carries only the user’s own edits when the effective date moves across a scheduled version', async () => {
    const scheduled = version({ id: 42, version: 4, effective_on: '2027-01-01', options: { 'tips.default': 'already_paid_out', 'employee_portal.former_access_years': 3 } });
    vi.mocked(firmConfigDefaultsApi.get).mockResolvedValue(defaults({ current_version: 4, scheduled: [scheduled] }));
    open();
    const form = await screen.findByRole('form', { name: 'Change firm defaults' });
    const years = within(form).getByRole('region', { name: 'How long can former employees still sign in?' });
    await userEvent.setup().click(within(years).getByLabelText('Choose for your firm'));
    fireEvent.change(within(years).getByRole('spinbutton', { name: 'Former employee portal access window (years)' }), { target: { value: '7' } });
    fireEvent.change(within(form).getByLabelText('Effective date · Guam (ChST)'), { target: { value: '2027-03-01' } });
    expect(within(form).getByRole('combobox', { name: 'Default tip treatment' })).toHaveProperty('value', 'already_paid_out');
    expect(within(years).getByRole('spinbutton', { name: 'Former employee portal access window (years)' })).toHaveProperty('value', '7');
    expect(within(form).getByText('Former employee portal access window (years): 3 years → 7 years')).toBeTruthy();
  });

  it('does not offer an unchanged save on the exact date of a scheduled version', async () => {
    const scheduled = version({ id: 42, version: 4, effective_on: '2027-01-01', options: { 'tips.default': 'already_paid_out' } });
    vi.mocked(firmConfigDefaultsApi.get).mockResolvedValue(defaults({ current_version: 4, scheduled: [scheduled] }));
    open();
    const form = await screen.findByRole('form', { name: 'Change firm defaults' });
    fireEvent.change(within(form).getByLabelText('Effective date · Guam (ChST)'), { target: { value: '2027-01-01' } });
    fireEvent.change(within(form).getByLabelText('Reason for this change'), { target: { value: 'Nothing new' } });
    expect(within(form).getByText('Nothing to save yet.')).toBeTruthy();
    expect(within(form).getByRole('button', { name: 'Save firm defaults' })).toHaveProperty('disabled', true);
    // A date before it still offers to cancel it.
    fireEvent.change(within(form).getByLabelText('Effective date · Guam (ChST)'), { target: { value: '2026-12-20' } });
    expect(within(form).getByText('No values change; saving cancels the scheduled change.')).toBeTruthy();
  });

  it('records both halves of the overtime pair when one is edited, so moving the date never splits it', async () => {
    const scheduled = version({ id: 42, version: 4, effective_on: '2027-01-01', options: { 'tips.default': 'paid_in_check', 'overtime.mode': 'weekly_split', 'workweek.alignment': 'aligned' } });
    vi.mocked(firmConfigDefaultsApi.get).mockResolvedValue(defaults({ current_version: 4, scheduled: [scheduled] }));
    vi.mocked(firmConfigDefaultsApi.update).mockResolvedValue(defaults({ current_version: 5, saved: version({ version: 5, effective_on: '2026-12-20' }) }));
    open();
    const user = userEvent.setup();
    const form = await screen.findByRole('form', { name: 'Change firm defaults' });
    fireEvent.change(within(form).getByLabelText('Effective date · Guam (ChST)'), { target: { value: '2027-02-01' } });
    const overtime = within(form).getByRole('region', { name: 'How is overtime worked out?' });
    // Only the mode changes; alignment is recorded as it stands (Aligned).
    await user.selectOptions(within(overtime).getByRole('combobox', { name: 'Overtime calculation mode' }), 'daily_records');
    // Back before the scheduled version, where the firm sets no overtime pair: the pair goes out whole, not half.
    fireEvent.change(within(form).getByLabelText('Effective date · Guam (ChST)'), { target: { value: '2026-12-20' } });
    fireEvent.change(within(form).getByLabelText('Reason for this change'), { target: { value: 'Daily records' } });
    await user.click(within(form).getByRole('button', { name: 'Save firm defaults' }));
    expect(vi.mocked(firmConfigDefaultsApi.update).mock.calls[0][1].options).toMatchObject({ 'overtime.mode': 'daily_records', 'workweek.alignment': 'aligned' });
  });

  it('never treats typing in the date box as Guam’s date changing', async () => {
    open();
    const input = await screen.findByLabelText('Effective date · Guam (ChST)');
    // A keyboard edit passes through partial years like 0002 on the way to a real date.
    fireEvent.change(input, { target: { value: '0002-12-07' } });
    expect(input).toHaveProperty('value', '0002-12-07');
    expect(screen.queryByText(/Guam’s date changed/)).toBeNull();
    expect(screen.getByText('Choose today (Dec 7, 2026) or a later date.')).toBeTruthy();
    fireEvent.change(input, { target: { value: '2026-12-20' } });
    expect(input).toHaveProperty('value', '2026-12-20');
    expect(screen.queryByText(/Guam’s date changed/)).toBeNull();
  });

  it('moves a restored draft dated before today to today once, and says so', async () => {
    window.sessionStorage.setItem('firm-defaults-draft:2:1', JSON.stringify({ base: 3, edits: { 'tips.default': 'already_paid_out' }, effectiveOn: '2026-12-05', reason: 'Left open' }));
    open();
    expect(await screen.findByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-07');
    expect(screen.getByText('Guam’s date changed, so the effective date moved to today (Dec 7, 2026).')).toBeTruthy();
    expect(screen.getByRole('combobox', { name: 'Default tip treatment' })).toHaveProperty('value', 'already_paid_out');
  });

  it('never says nothing was saved when the answer was lost (status 0) or the server failed', async () => {
    for (const status of [0, 500]) {
      vi.mocked(firmConfigDefaultsApi.update).mockRejectedValueOnce(new ApiError('Network request failed', status));
      open();
      const user = userEvent.setup();
      await user.selectOptions(await screen.findByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
      fireEvent.change(screen.getByLabelText('Reason for this change'), { target: { value: 'Change tips' } });
      await user.click(screen.getByRole('button', { name: 'Save firm defaults' }));
      const alert = await screen.findByRole('alert');
      expect(alert.textContent).toBe('Payroll couldn’t confirm whether the firm defaults saved. Reload them to see where they stand before trying again.');
      cleanup();
      window.sessionStorage.clear();
    }
  });

  it('fetches the defaults again at Guam midnight while keeping an unsaved draft on screen', async () => {
    open();
    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
    // A version scheduled for Dec 8 takes effect at midnight.
    vi.mocked(firmConfigDefaultsApi.get).mockResolvedValue(defaults({
      as_of: '2026-12-08', effective: version({ id: 42, effective_on: '2026-12-08', options: { 'tips.default': 'paid_in_check', 'employee_portal.former_access_years': 4 } }),
    }));
    clock.today = '2026-12-08';
    act(() => { window.dispatchEvent(new Event('focus')); });
    await waitFor(() => expect(firmConfigDefaultsApi.get).toHaveBeenCalledTimes(2));
    expect(await screen.findByText(/Used since Dec 8, 2026/)).toBeTruthy();
    expect(screen.getByRole('spinbutton', { name: 'Former employee portal access window (years)' })).toHaveProperty('value', '4');
    expect(screen.getByRole('combobox', { name: 'Default tip treatment' })).toHaveProperty('value', 'already_paid_out');
  });

  it('rejects an out-of-range former access window before submit', async () => {
    open();
    const user = userEvent.setup();
    const years = await screen.findByRole('region', { name: 'How long can former employees still sign in?' });
    await user.click(within(years).getByLabelText('Choose for your firm'));
    const input = within(years).getByRole('spinbutton', { name: 'Former employee portal access window (years)' });
    fireEvent.change(input, { target: { value: '12' } });
    expect(within(years).getByRole('alert').textContent).toBe('Enter a whole number from 1 to 10.');
    await user.type(screen.getByLabelText('Reason for this change'), 'Longer access');
    expect(screen.getByRole('button', { name: 'Save firm defaults' })).toHaveProperty('disabled', true);
  });

  it('keeps an unsaved draft across a remount and clears it on logout', async () => {
    const first = open();
    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
    await user.type(screen.getByLabelText('Reason for this change'), 'Draft reason');
    first.unmount();

    open();
    expect(await screen.findByText('We kept your unsaved changes from before.')).toBeTruthy();
    expect(screen.getByRole('combobox', { name: 'Default tip treatment' })).toHaveProperty('value', 'already_paid_out');
    expect(window.sessionStorage.getItem('firm-defaults-draft:2:1')).toContain('Draft reason');
    authApi.logout();
    expect(window.sessionStorage.getItem('firm-defaults-draft:2:1')).toBeNull();
  });

  it('asks for a reload after a concurrent change and keeps the draft to review', async () => {
    vi.mocked(firmConfigDefaultsApi.update).mockRejectedValue(new ApiError('The firm defaults changed.', 409, undefined, { code: 'config_defaults_conflict' }));
    open();
    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
    await user.type(screen.getByLabelText('Reason for this change'), 'Change tips');
    await user.click(screen.getByRole('button', { name: 'Save firm defaults' }));
    expect((await screen.findByRole('alert')).textContent).toContain('Someone changed the firm defaults since this page loaded');
    expect(screen.getByRole('button', { name: 'Save firm defaults' })).toHaveProperty('disabled', true);
    vi.mocked(firmConfigDefaultsApi.get).mockResolvedValue(defaults({ current_version: 4 }));
    await user.click(screen.getByRole('button', { name: 'Reload firm defaults' }));
    expect(await screen.findByText(/someone changed the firm defaults since. Check them before saving/)).toBeTruthy();
    expect(screen.getByRole('combobox', { name: 'Default tip treatment' })).toHaveProperty('value', 'already_paid_out');
  });

  it('disables Discard while a save is in flight', async () => {
    let resolve: (value: FirmConfigDefaults) => void = () => undefined;
    vi.mocked(firmConfigDefaultsApi.update).mockReturnValue(new Promise((done) => { resolve = done; }));
    open();
    const user = userEvent.setup();
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Default tip treatment' }), 'already_paid_out');
    await user.type(screen.getByLabelText('Reason for this change'), 'Change tips');
    await user.click(screen.getByRole('button', { name: 'Save firm defaults' }));
    expect(screen.getByRole('button', { name: 'Discard changes' })).toHaveProperty('disabled', true);
    await act(async () => { resolve(defaults({ current_version: 4, saved: version({ version: 4, effective_on: '2026-12-07' }) })); });
  });

  it('explains the lock to a plain admin without calling the API', async () => {
    open({ role: 'admin' });
    expect(screen.getByText(/only organization admins and platform administrators can see and change them/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'See what Example Client uses' })).toBeTruthy();
    expect(firmConfigDefaultsApi.get).not.toHaveBeenCalled();
  });

  it('shows the defaults read only while a demo or practice client is selected', async () => {
    open({ lock: { kind: 'contained', companyName: 'Demo Diner', liveCompany: null } });
    expect(await screen.findByRole('list', { name: 'Used now' })).toBeTruthy();
    expect(screen.queryByRole('form', { name: 'Change firm defaults' })).toBeNull();
    expect(screen.getByText('Firm defaults can be reviewed here. To change them, switch to a live client first.')).toBeTruthy();
  });

  it('does not load anything in a support view', () => {
    open({ lock: { kind: 'view_as' } });
    expect(firmConfigDefaultsApi.get).not.toHaveBeenCalled();
  });
});
