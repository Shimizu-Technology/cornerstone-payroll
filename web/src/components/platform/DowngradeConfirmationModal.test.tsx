// @vitest-environment jsdom
import { act, cleanup, render, renderHook, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { EntitlementConflicts, EntitlementDryRun, OrganizationEntitlement } from '@/services/platform-entitlements';
import { DowngradeConfirmationModal } from './DowngradeConfirmationModal';
import { useEntitlementChange } from './useEntitlementChange';

vi.mock('@/lib/useOptionalStepUpRequest', () => ({
  useOptionalStepUpRequest: (request: (token: string, ...args: unknown[]) => Promise<Response>) =>
    (...args: unknown[]) => request('', ...args),
}));

const none: EntitlementConflicts = {
  has_conflicts: false, has_blocking_conflicts: false, requires_confirmation: false, confirmation_flags_required: [],
  confirmation_payload: { organization_switch_ids: [], company_switch_ids: [], employee_app_activation_ids: [], client_portal_profile_ids: [] },
  organization_switches: [], company_switches: [], employee_app_activations: [], operating_profiles: [], firm_ops_usage: [], limit_conflicts: [],
};
const organizationDowngrade: EntitlementConflicts = {
  ...none, has_conflicts: true, has_blocking_conflicts: true, requires_confirmation: true, confirmation_flags_required: ['confirm_downgrade'],
  confirmation_payload: { ...none.confirmation_payload, organization_switch_ids: [5] },
  organization_switches: [
    { id: 5, key: 'filing_corrections', label: 'Filing corrections and notices', owning_module: 'org.firm_ops', turned_on_at: '2026-11-02T00:00:00Z', blocking: true },
    { id: null, key: 'tax_staff_shared_login', label: 'Tax staff shared login', owning_module: 'org.tax_practice', turned_on_at: null, blocking: true, active_grants_count: 2, legacy_flag_only: true },
  ],
  firm_ops_usage: [{ surface: 'open_invoices', count: 3, module_key: 'org.firm_ops', enforced: true, blocking: false, message: '3 draft or open invoices' }],
};
const lowerLimit: EntitlementConflicts = {
  ...none, has_conflicts: true, requires_confirmation: true, confirmation_flags_required: ['confirm_limit_below_current'],
  limit_conflicts: [{ limit_key: 'client_limit', current_count: 6, proposed_limit: 4, requires_confirmation: true, message: 'Organization has 6...' }],
};

afterEach(cleanup);

function renderModal(conflicts: EntitlementConflicts, overrides: Partial<Parameters<typeof DowngradeConfirmationModal>[0]> = {}) {
  const props = { subject: 'Example Firm', conflicts, busy: false, failure: null, onConfirm: vi.fn(), onRetry: vi.fn(), onCancel: vi.fn(), ...overrides };
  render(<DowngradeConfirmationModal {...props} />);
  return { props, dialog: within(screen.getByRole('dialog')) };
}

describe('DowngradeConfirmationModal', () => {
  it('lists organization switches, including staff grants that end and the legacy Tax login flag', () => {
    const { dialog } = renderModal(organizationDowngrade);
    const surface = within(dialog.getByRole('region', { name: /Organization switches/ }));
    expect(surface.getByText('Filing corrections and notices')).toBeTruthy();
    expect(surface.getByText('Tax staff shared login')).toBeTruthy();
    expect(surface.getByText(/2 active staff grants end/)).toBeTruthy();
    expect(dialog.getByText(/kept, not turned off/)).toBeTruthy();
    expect(dialog.getByText('3 draft or open invoices')).toBeTruthy();
    expect(dialog.getByRole('heading', { name: 'Turn off 2 items for Example Firm?' })).toBeTruthy();
  });

  it('confirms a lower client limit on its own in plain English', async () => {
    const user = userEvent.setup();
    const { dialog, props } = renderModal(lowerLimit);
    expect(dialog.getByRole('heading', { name: 'Confirm a lower client limit for Example Firm?' })).toBeTruthy();
    expect(dialog.getByText(/new limit 4\. Existing clients stay as they are/)).toBeTruthy();
    expect(dialog.queryByText(/confirm_limit_below_current/)).toBeNull();
    await user.click(dialog.getByLabelText(/no more clients can be added or reactivated/));
    await user.type(dialog.getByLabelText('Reason for this change'), 'Smaller contract');
    await user.click(dialog.getByRole('button', { name: 'Confirm and save' }));
    expect(props.onConfirm).toHaveBeenCalledWith('Smaller contract');
  });

  it('retries a lock conflict with the reason as it reads now, and only while acknowledged', async () => {
    const user = userEvent.setup();
    const { dialog, props } = renderModal(organizationDowngrade, {
      initialReason: 'Firm closing', failure: { kind: 'lock_conflict', message: 'Someone else is changing this account right now.' },
    });
    const retry = dialog.getByRole('button', { name: 'Try again' }) as HTMLButtonElement;
    expect(retry.disabled).toBe(true);
    await user.click(dialog.getByLabelText(/I understand these 2 items turn off/));
    // Any edit after the refusal switches back to the normal confirm, so nothing stale is resent.
    expect(dialog.queryByRole('button', { name: 'Try again' })).toBeNull();
    await user.type(dialog.getByLabelText('Reason for this change'), ' this month');
    await user.click(dialog.getByRole('button', { name: 'Turn off 2 and save' }));
    expect(props.onConfirm).toHaveBeenCalledWith('Firm closing this month');
    expect(props.onRetry).not.toHaveBeenCalled();
  });
});

describe('useEntitlementChange confirmations', () => {
  const dryRun = (conflicts: EntitlementConflicts) => ({
    dry_run: true, can_apply: false, requires_confirmation: true, confirmation_flags_required: conflicts.confirmation_flags_required,
    confirmation_payload: conflicts.confirmation_payload, current: {}, proposed: {}, conflicts,
  }) as unknown as EntitlementDryRun<OrganizationEntitlement>;

  async function confirmWith(conflicts: EntitlementConflicts) {
    const sendRequest = vi.fn(async () => Response.json({ organization_id: 3, conflicts: none }));
    const { result } = renderHook(() => useEntitlementChange<{ enforcement_mode: 'enforced' }, OrganizationEntitlement>({
      previewRequest: async () => dryRun(conflicts), sendRequest, onSaved: vi.fn(),
    }));
    await act(() => result.current.save({ enforcement_mode: 'enforced' }, 'Tighten the plan'));
    expect(result.current.confirmation?.conflicts).toBe(conflicts);
    expect(sendRequest).not.toHaveBeenCalled();
    await act(() => result.current.confirm('Tighten the plan'));
    return (sendRequest.mock.calls[0] as unknown as [string, Record<string, unknown>])[1];
  }

  it('sends confirm_limit_below_current alone for a lower client limit', async () => {
    const write = await confirmWith(lowerLimit);
    expect(write).toEqual({ enforcement_mode: 'enforced', reason: 'Tighten the plan', confirm_limit_below_current: true });
  });

  it('sends both confirmations when a change turns things off and lowers the limit', async () => {
    const write = await confirmWith({ ...organizationDowngrade, limit_conflicts: lowerLimit.limit_conflicts });
    expect(write).toMatchObject({ confirm_downgrade: organizationDowngrade.confirmation_payload, confirm_limit_below_current: true });
  });

  it('opens the confirmation when the server asks for the lower-limit flag', async () => {
    const sendRequest = vi.fn(async () => Response.json({ code: 'client_limit_below_current', error: 'Pass confirm_limit_below_current: true', conflicts: lowerLimit }, { status: 409 }));
    const { result } = renderHook(() => useEntitlementChange<{ enforcement_mode: 'enforced' }, OrganizationEntitlement>({
      previewRequest: async () => dryRun(none), sendRequest, onSaved: vi.fn(),
    }));
    await act(() => result.current.save({ enforcement_mode: 'enforced' }, 'Tighten the plan'));
    expect(result.current.confirmation?.conflicts).toEqual(lowerLimit);
    expect(result.current.saving).toBe(false);
  });
});
