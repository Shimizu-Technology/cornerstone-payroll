// @vitest-environment jsdom
import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { operatingProfileApi, type LayeredSetting, type OperatingProfileResponse } from '@/services/operating-profile';
import { ProvenanceChangeDialog } from './ProvenanceChangeDialog';

vi.mock('@/services/operating-profile', () => ({ operatingProfileApi: { update: vi.fn(), get: vi.fn() } }));
const clock = vi.hoisted(() => ({ today: '2026-12-07' }));
vi.mock('@/lib/payrollBusinessDate', () => ({ guamBusinessDate: () => clock.today }));

const setting = (overrides: Partial<LayeredSetting>): LayeredSetting => ({
  key: 'client_portal.sensitive_documents_visible', label: 'Sensitive documents visible to client users', option_key: 'client_portal.sensitive_documents_visible',
  owning_module: 'company.portals_and_hr', pay_calc: false, value: true, provenance: 'Client override', provenance_key: 'client', explicit_override: true,
  inherits: false, firm_default_value: null, inherited_value: false, ...overrides,
});
const tips = setting({ key: 'tips.default', label: 'Default tip treatment', option_key: 'tips.default', owning_module: 'core.payroll', pay_calc: true,
  value: 'already_paid_out', inherited_value: 'paid_in_check', firm_default_value: 'paid_in_check' });
const version = { id: 9, effective_on: '2026-11-01', ends_on: null, version: 2, persisted: true, reason: null, offering: 'payroll_service', hours_source: 'manual',
  intake_adapter: null, client_portal_enabled: false, employee_portal_enabled: false, options: {} };
const profile = (overrides: Partial<OperatingProfileResponse> = {}): OperatingProfileResponse => ({
  client_name: 'Example Client B', as_of: '2026-12-07', lock_version: 3, effective: version, history: [version], catalog: [], editable_keys: [], locked_keys: [],
  available_effective_dates: ['2026-12-14'], offering_presets: {}, connected_source_active: false,
  layered_settings: { legacy_pinned: false, intake_format: null, firm_default: null, settings: [setting({}), tips] },
  ...overrides,
});

function open(key: string, data = profile()) {
  render(<ProvenanceChangeDialog change={{ kind: 'reset', key }} profile={data} companyId={34} onClose={vi.fn()} onDone={vi.fn()} />);
}

beforeEach(() => {
  vi.resetAllMocks();
  clock.today = '2026-12-07';
});
afterEach(cleanup);

describe('Reset to inherited and Adopt firm defaults dialog', () => {
  it('explains that a draft pay period is needed when a pay change has none to start at', () => {
    open('tips.default', profile({ available_effective_dates: [] }));
    expect(screen.getByText('Create the next draft pay period first.')).toBeTruthy();
    expect(screen.queryByLabelText('Effective date · Guam (ChST)')).toBeNull();
    expect(screen.getByRole('button', { name: 'Reset to inherited' })).toHaveProperty('disabled', true);
  });

  it('needs a draft pay period after a scheduled version, even for a portal preference', () => {
    const scheduled = { ...version, version: 3, effective_on: '2026-12-21' };
    open('client_portal.sensitive_documents_visible', profile({ available_effective_dates: [], history: [scheduled, version] }));
    expect(screen.getByText(/A change is already scheduled for Dec 21, 2026/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Reset to inherited' })).toHaveProperty('disabled', true);
  });

  it('offers and submits an open draft pay period that started before today', async () => {
    // On Dec 7 the open Dec 1–14 draft starts Dec 1, and payroll accepts that date.
    vi.mocked(operatingProfileApi.update).mockResolvedValue({ ...profile(), saved: version } as never);
    open('tips.default', profile({ available_effective_dates: ['2026-12-01', '2026-12-15'] }));
    const date = screen.getByLabelText('Effective date · Guam (ChST)');
    expect(date).toHaveProperty('value', '2026-12-01');
    expect(screen.getByRole('option', { name: 'Draft pay period starting Dec 1, 2026' })).toBeTruthy();
    const user = userEvent.setup();
    await user.type(screen.getByLabelText('Reason for this change'), 'Follow the firm');
    await user.click(screen.getByRole('button', { name: 'Reset to inherited' }));
    expect(operatingProfileApi.update).toHaveBeenCalledWith(34, expect.objectContaining({ effective_on: '2026-12-01', reset_override_keys: ['tips.default'] }));
  });

  it('keeps a chosen past-start draft date across Guam midnight', async () => {
    open('tips.default', profile({ available_effective_dates: ['2026-12-01'] }));
    const date = screen.getByLabelText('Effective date · Guam (ChST)');
    clock.today = '2026-12-08';
    act(() => { window.dispatchEvent(new Event('focus')); });
    await waitFor(() => expect(screen.queryByRole('option', { name: /^Today/ })).toBeTruthy());
    expect(date).toHaveProperty('value', '2026-12-01');
  });

  it('keeps a date payroll suggested in the list after its message is dismissed', async () => {
    vi.mocked(operatingProfileApi.update).mockRejectedValueOnce(new ApiError('This would change pay settings payroll already uses from today. Choose the start of the next draft pay period (2026-12-21).', 422));
    open('client_portal.sensitive_documents_visible', profile({ available_effective_dates: ['2026-12-14'] }));
    const user = userEvent.setup();
    await user.type(screen.getByLabelText('Reason for this change'), 'Use the platform value');
    await user.click(screen.getByRole('button', { name: 'Reset to inherited' }));
    await user.click(await screen.findByRole('button', { name: 'Schedule for Dec 21, 2026' }));
    expect(screen.queryByRole('alert')).toBeNull();
    expect(screen.getByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-21');
    expect(screen.getByRole('option', { name: 'Draft pay period starting Dec 21, 2026' })).toBeTruthy();
  });

  it('shows what each setting inherits on a later effective date', async () => {
    // On Dec 14 a new firm default (Already paid out) is in effect, so that is what tips would inherit then.
    vi.mocked(operatingProfileApi.get).mockResolvedValue(profile({ as_of: '2026-12-14', layered_settings: { legacy_pinned: false, intake_format: null, firm_default: null,
      settings: [setting({}), { ...tips, value: 'paid_in_check', inherited_value: 'already_paid_out', firm_default_value: 'already_paid_out' }] } }));
    open('tips.default');
    expect(screen.getByLabelText('Effective date · Guam (ChST)')).toHaveProperty('value', '2026-12-14');
    await waitFor(() => expect(operatingProfileApi.get).toHaveBeenCalledWith(34, expect.any(AbortSignal), '2026-12-14'));
    const row = await screen.findByRole('row', { name: /Default tip treatment/ });
    await waitFor(() => expect(row.querySelectorAll('td')[1].textContent).toBe('Already paid outFirm default'));
    expect(screen.getByText('“After” shows what it inherits on Dec 14, 2026.')).toBeTruthy();
  });

  it('keeps today’s preview when the dated lookup fails', async () => {
    vi.mocked(operatingProfileApi.get).mockRejectedValue(new ApiError('Not found', 404));
    open('tips.default');
    await waitFor(() => expect(operatingProfileApi.get).toHaveBeenCalled());
    const row = screen.getByRole('row', { name: /Default tip treatment/ });
    expect(row.querySelectorAll('td')[1].textContent).toBe('Paid on the checkFirm default');
    expect(screen.getByText('Checking what it inherits on Dec 14, 2026…')).toBeTruthy();
  });

  it('does not claim nothing was saved when the request never got an answer', async () => {
    vi.mocked(operatingProfileApi.update).mockRejectedValue(new TypeError('Failed to fetch'));
    open('client_portal.sensitive_documents_visible');
    const user = userEvent.setup();
    await user.type(screen.getByLabelText('Reason for this change'), 'Use the platform value');
    await user.click(screen.getByRole('button', { name: 'Reset to inherited' }));
    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toBe('Payroll couldn’t confirm whether this change saved. Close this and reload the page to see where it stands before trying again.');
    expect(alert.textContent).not.toContain('Failed to fetch');
  });

  it('shows a refusal from payroll as nothing saved', async () => {
    vi.mocked(operatingProfileApi.update).mockRejectedValue(new ApiError('You do not have permission to change Default tip treatment.', 403));
    open('tips.default');
    const user = userEvent.setup();
    await user.type(screen.getByLabelText('Reason for this change'), 'Follow the firm');
    await user.click(screen.getByRole('button', { name: 'Reset to inherited' }));
    expect((await screen.findByRole('alert')).textContent).toBe('You do not have permission to change Default tip treatment. Nothing was saved.');
  });

  it('moves a today date to the new Guam day when left open past midnight', async () => {
    open('client_portal.sensitive_documents_visible', profile({ available_effective_dates: ['2026-12-14'] }));
    const date = screen.getByLabelText('Effective date · Guam (ChST)');
    expect(date).toHaveProperty('value', '2026-12-07');
    clock.today = '2026-12-08';
    act(() => { window.dispatchEvent(new Event('focus')); });
    await waitFor(() => expect(date).toHaveProperty('value', '2026-12-08'));
    expect(screen.queryByRole('option', { name: 'Today, Dec 7, 2026' })).toBeNull();
  });
});
