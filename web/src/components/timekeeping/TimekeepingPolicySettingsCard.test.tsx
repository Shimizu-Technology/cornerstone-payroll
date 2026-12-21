// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { TimekeepingPolicySettingsCard } from './TimekeepingPolicySettingsCard';
import { ApiError } from '@/services/api';
import {
  timekeepingPolicySettingsApi,
  type TimekeepingPolicySettingsResponse,
} from '@/services/timekeeping-policy-settings';

vi.mock('@/services/timekeeping-policy-settings', () => ({
  timekeepingPolicySettingsApi: {
    get: vi.fn(),
    update: vi.fn(),
    recordWordingApproval: vi.fn(),
  },
}));

const UNAVAILABLE = 'Unpaid until reviewed isn’t available yet. Long breaks stay paid until a manager reviews them.';

const defaults = {
  rest_break_minutes: 15,
  minimum_unpaid_meal_minutes: 30,
  long_break_pay_policy: 'paid_until_reviewed' as const,
  long_meal_threshold_minutes: 90,
  long_rest_threshold_minutes: 30,
  stale_shift_hours: 14,
  stale_shift_post_schedule_hours: 3,
  unscheduled_long_shift_hours: 12,
  late_delivery_review_seconds: 120,
  meal_pay_reporting_mode: 'separate' as const,
};

function response(overrides: Partial<TimekeepingPolicySettingsResponse> = {}): TimekeepingPolicySettingsResponse {
  return {
    break_types: ['paid_rest', 'unpaid_meal'],
    settings: { ...defaults },
    defaults: { ...defaults },
    bounds: {
      long_meal_threshold_minutes: { min: 60, max: 180, unit: 'minutes' },
      long_rest_threshold_minutes: { min: 20, max: 60, unit: 'minutes' },
      stale_shift_hours: { min: 13, max: 24, unit: 'hours' },
      stale_shift_post_schedule_hours: { min: 1, max: 8, unit: 'hours' },
      unscheduled_long_shift_hours: { min: 8, max: 23, unit: 'hours' },
      late_delivery_review_seconds: { min: 60, max: 600, unit: 'seconds' },
    },
    long_break_pay_policy_options: [
      { value: 'paid_until_reviewed', available: true, unavailable_reason: null },
      { value: 'unpaid_until_reviewed', available: false, unavailable_reason: UNAVAILABLE },
    ],
    meal_pay_reporting_modes: ['separate', 'combined'],
    version: 1,
    persisted: false,
    updated_at: null,
    updated_by: null,
    kiosk_wording: {
      approved: false,
      approved_at: null,
      approved_by: null,
      approved_revision: null,
      note: null,
      revision: 'revision-6',
      required_for_switch_on: true,
      can_manage: true,
    },
    ...overrides,
  };
}

async function renderCard(initial = response()) {
  vi.mocked(timekeepingPolicySettingsApi.get).mockResolvedValueOnce(initial);
  render(<TimekeepingPolicySettingsCard companyId={7} />);
  await waitFor(() => expect(screen.getByText('When a break runs past its limit')).toBeTruthy());
}

function field(label: RegExp) {
  return screen.getByLabelText(label) as HTMLInputElement;
}

describe('TimekeepingPolicySettingsCard', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  afterEach(() => {
    cleanup();
  });

  it('shows every default and allowed range, and keeps unpaid until reviewed off with its reason', async () => {
    await renderCard();

    expect(timekeepingPolicySettingsApi.get).toHaveBeenCalledWith(7, expect.any(AbortSignal));
    expect(field(/meal break counts as long after/i).value).toBe('90');
    expect(screen.getByText('Default 90 minutes · allowed 60–180 minutes.')).toBeTruthy();
    expect(screen.getByText('Default 30 minutes · allowed 20–60 minutes.')).toBeTruthy();
    expect(screen.getByText('Default 14 hours · allowed 13–24 hours.')).toBeTruthy();
    expect(screen.getByText('Default 3 hours · allowed 1–8 hours.')).toBeTruthy();
    expect(screen.getByText('Default 12 hours · allowed 8–23 hours. Must be less than the “still working” hours.')).toBeTruthy();
    expect(screen.getByText('Default 120 seconds · allowed 60–600 seconds.')).toBeTruthy();

    const paid = screen.getByRole('radio', { name: /Keep it paid until a manager reviews it \(default\)/ }) as HTMLInputElement;
    const unpaid = screen.getByRole('radio', { name: /Unpaid until reviewed/ }) as HTMLInputElement;
    expect(paid.checked).toBe(true);
    expect(unpaid.disabled).toBe(true);
    expect(screen.getByText(`Not available yet. ${UNAVAILABLE}`)).toBeTruthy();
    expect(screen.getByText(/How breaks are paid under federal and Guam rules/)).toBeTruthy();
    expect((screen.getByRole('radio', { name: /Separate lines \(default\)/ }) as HTMLInputElement).checked).toBe(true);
  });

  it('blocks out-of-range values and an unscheduled limit at or above the still-working hours', async () => {
    await renderCard();
    const save = screen.getByRole('button', { name: 'Save policy' }) as HTMLButtonElement;
    expect(save.disabled).toBe(true);

    fireEvent.change(field(/meal break counts as long after/i), { target: { value: '45' } });
    expect(screen.getAllByText('Enter a whole number from 60 to 180.').length).toBe(1);
    expect(save.disabled).toBe(true);

    fireEvent.change(field(/meal break counts as long after/i), { target: { value: '120' } });
    fireEvent.change(field(/Flag an unscheduled shift/i), { target: { value: '14' } });
    expect(screen.getByText('Must be less than the “still working” hours.', { selector: 'p.text-danger-600' })).toBeTruthy();
    expect(save.disabled).toBe(true);

    fireEvent.change(field(/Flag an unscheduled shift/i), { target: { value: '13' } });
    expect(save.disabled).toBe(false);
  });

  it('saves only changed settings with the loaded version and reports in a reserved line below the buttons', async () => {
    await renderCard();
    vi.mocked(timekeepingPolicySettingsApi.update).mockResolvedValueOnce(response({
      settings: { ...defaults, long_meal_threshold_minutes: 120, meal_pay_reporting_mode: 'combined' },
      version: 2,
      persisted: true,
    }));

    fireEvent.change(field(/meal break counts as long after/i), { target: { value: '120' } });
    fireEvent.click(screen.getByRole('radio', { name: /One combined line/ }));
    const save = screen.getByRole('button', { name: 'Save policy' });
    const statusRegion = screen.getByTestId('policy-settings-status');
    expect(statusRegion.className).toContain('min-h-12');
    expect(save.getAttribute('type')).toBe('button');

    fireEvent.click(save);

    await waitFor(() => expect(statusRegion.textContent).toContain('Timekeeping policy saved.'));
    expect(timekeepingPolicySettingsApi.update).toHaveBeenCalledWith(
      { long_meal_threshold_minutes: 120, meal_pay_reporting_mode: 'combined' },
      1,
      7,
    );
    expect(field(/meal break counts as long after/i).value).toBe('120');
    // The status line sits after the buttons, so the tapped button never moves.
    expect(save.compareDocumentPosition(statusRegion) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('offers a reload after someone else changed the policy', async () => {
    await renderCard();
    vi.mocked(timekeepingPolicySettingsApi.update).mockRejectedValueOnce(
      new ApiError('Someone else changed the timekeeping policy. Reload it and try again.', 409),
    );
    vi.mocked(timekeepingPolicySettingsApi.get).mockResolvedValueOnce(response({ version: 3, persisted: true }));

    fireEvent.change(field(/rest break counts as long after/i), { target: { value: '45' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save policy' }));

    const reload = await screen.findByRole('button', { name: 'Reload policy' });
    expect(screen.getByText('Someone else changed the timekeeping policy. Reload it and try again.')).toBeTruthy();
    fireEvent.click(reload);
    await waitFor(() => expect(timekeepingPolicySettingsApi.get).toHaveBeenCalledTimes(2));
  });

  it('resets the form to the defaults without saving', async () => {
    await renderCard(response({ settings: { ...defaults, stale_shift_hours: 20 }, version: 4, persisted: true }));
    expect(field(/Are you still working/i).value).toBe('20');

    fireEvent.click(screen.getByRole('button', { name: 'Use the defaults' }));

    expect(field(/Are you still working/i).value).toBe('14');
    expect(timekeepingPolicySettingsApi.update).not.toHaveBeenCalled();
    expect((screen.getByRole('button', { name: 'Use the defaults' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('records and withdraws the client wording approval without reshaping the buttons', async () => {
    const onChange = vi.fn();
    vi.mocked(timekeepingPolicySettingsApi.get).mockResolvedValueOnce(response());
    render(<TimekeepingPolicySettingsCard companyId={7} onWordingApprovalChange={onChange} />);
    await waitFor(() => expect(screen.getByText('When a break runs past its limit')).toBeTruthy());
    expect(screen.getByText('Needed')).toBeTruthy();
    expect(screen.getByTestId('wording-approval-status').textContent).toContain('Needed before this company’s kiosk or phone clock can be turned on');
    const record = screen.getByRole('button', { name: 'Record client approval' });
    const withdraw = screen.getByRole('button', { name: 'Withdraw approval' }) as HTMLButtonElement;
    expect(withdraw.disabled).toBe(true);

    vi.mocked(timekeepingPolicySettingsApi.recordWordingApproval).mockResolvedValueOnce(response({
      version: 2,
      persisted: true,
      kiosk_wording: {
        approved: true,
        approved_at: '2026-12-07T05:00:00Z',
        approved_by: { id: 3, name: 'Dafne Reyes' },
        approved_revision: 'revision-6',
        note: 'Confirmed by phone',
        revision: 'revision-6',
        required_for_switch_on: true,
        can_manage: true,
      },
    }));
    fireEvent.change(screen.getByLabelText('Approval note (optional)'), { target: { value: '  Confirmed by phone ' } });
    fireEvent.click(record);

    await waitFor(() => expect(screen.getByText('Approved')).toBeTruthy());
    expect(timekeepingPolicySettingsApi.recordWordingApproval).toHaveBeenCalledWith(
      { approved: true, note: 'Confirmed by phone', expectedVersion: 1, expectedWordingRevision: 'revision-6' },
      7,
    );
    expect(screen.getByTestId('wording-approval-status').textContent).toContain('Approved by Dafne Reyes');
    expect(onChange).toHaveBeenCalledTimes(1);
    // Same label, same element: the tapped control keeps its size.
    expect(screen.getByRole('button', { name: 'Record client approval' })).toBe(record);
    expect(withdraw.disabled).toBe(false);

    vi.mocked(timekeepingPolicySettingsApi.recordWordingApproval).mockResolvedValueOnce(response({ version: 3, persisted: true }));
    fireEvent.click(withdraw);
    await waitFor(() => expect(screen.getByText('Needed')).toBeTruthy());
    expect(timekeepingPolicySettingsApi.recordWordingApproval).toHaveBeenLastCalledWith(
      { approved: false, note: undefined, expectedVersion: 2, expectedWordingRevision: undefined },
      7,
    );
    expect(onChange).toHaveBeenCalledTimes(2);
  });

  it('keeps the approval readout below the buttons, so tapping them never moves them', async () => {
    await renderCard();
    const record = screen.getByRole('button', { name: 'Record client approval' });
    const withdraw = screen.getByRole('button', { name: 'Withdraw approval' });
    const readout = screen.getByTestId('wording-approval-status');

    expect(record.compareDocumentPosition(readout) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(withdraw.compareDocumentPosition(readout) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(screen.getByText(/doesn’t turn off a phone clock that is already on/)).toBeTruthy();
    expect(screen.getByText(/doesn’t turn off a phone clock that is already on/)
      .compareDocumentPosition(record) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it('shows the approval read-only to staff who can’t record it', async () => {
    await renderCard(response({
      kiosk_wording: {
        approved: true,
        approved_at: '2026-12-07T05:00:00Z',
        approved_by: { id: 3, name: 'Dafne Reyes' },
        approved_revision: 'revision-6',
        note: null,
        revision: 'revision-6',
        required_for_switch_on: true,
        can_manage: false,
      },
    }));

    expect(screen.getByText('Approved')).toBeTruthy();
    expect(screen.getByTestId('wording-approval-status').textContent).toContain('Approved by Dafne Reyes');
    expect(screen.getByTestId('wording-approval-read-only').textContent).toContain('Only an organization admin');
    expect(screen.queryByRole('button', { name: 'Record client approval' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Withdraw approval' })).toBeNull();
    expect(screen.queryByLabelText('Approval note (optional)')).toBeNull();
  });

  it('lets the caller narrow the approval to read-only with canApprove', async () => {
    vi.mocked(timekeepingPolicySettingsApi.get).mockResolvedValueOnce(response());
    render(<TimekeepingPolicySettingsCard companyId={7} canApprove={false} />);
    await waitFor(() => expect(screen.getByText('When a break runs past its limit')).toBeTruthy());

    expect(screen.queryByRole('button', { name: 'Record client approval' })).toBeNull();
    expect(screen.getByTestId('wording-approval-read-only')).toBeTruthy();
  });

  it('says an approval of an earlier wording no longer counts, and still lets it be withdrawn', async () => {
    await renderCard(response({
      version: 2,
      persisted: true,
      kiosk_wording: {
        approved: false,
        approved_at: '2026-12-07T05:00:00Z',
        approved_by: { id: 3, name: 'Dafne Reyes' },
        approved_revision: 'revision-5',
        note: 'Confirmed by phone',
        revision: 'revision-6',
        required_for_switch_on: true,
        can_manage: true,
      },
    }));

    expect(screen.getByText('Needed')).toBeTruthy();
    const status = screen.getByTestId('wording-approval-status').textContent ?? '';
    expect(status).toContain('was for wording revision-5');
    expect(status).toContain('The wording is now revision-6');
    expect(status).toContain('Record it again');
    expect((screen.getByRole('button', { name: 'Withdraw approval' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('offers a reload button when recording approval returns 409 because the wording revision changed', async () => {
    await renderCard(response({
      kiosk_wording: {
        approved: false,
        approved_at: null,
        approved_by: null,
        approved_revision: null,
        note: null,
        revision: 'revision-5',
        required_for_switch_on: true,
        can_manage: true,
      },
    }));

    vi.mocked(timekeepingPolicySettingsApi.recordWordingApproval).mockRejectedValueOnce(
      new ApiError(
        'The time clock wording changed before your approval was saved. Reload the timekeeping policy, confirm the current wording with the client, and try again.',
        409,
        undefined,
        { code: 'wording_revision_changed' },
      ),
    );
    fireEvent.click(screen.getByRole('button', { name: 'Record client approval' }));

    await waitFor(() => expect(screen.getByRole('button', { name: 'Reload policy' })).toBeTruthy());
    expect(timekeepingPolicySettingsApi.recordWordingApproval).toHaveBeenCalledWith(
      { approved: true, note: undefined, expectedVersion: 1, expectedWordingRevision: 'revision-5' },
      7,
    );
    expect(screen.getByTestId('policy-settings-status').textContent).toContain('The time clock wording changed before your approval was saved.');

    vi.mocked(timekeepingPolicySettingsApi.get).mockResolvedValueOnce(response());
    fireEvent.click(screen.getByRole('button', { name: 'Reload policy' }));
    await waitFor(() => expect(timekeepingPolicySettingsApi.get).toHaveBeenCalledTimes(2));
  });

  it('shows the server’s per-field messages beside the fields after a 422', async () => {
    await renderCard();
    vi.mocked(timekeepingPolicySettingsApi.update).mockRejectedValueOnce(
      new ApiError('Stale shift hours must be less than 25.', 422, undefined, {
        code: 'invalid_policy_settings',
        error: 'Stale shift hours must be less than 25.',
        errors: { stale_shift_hours: [ 'must be in 13..24' ], long_break_pay_policy: [ UNAVAILABLE ] },
      }),
    );

    fireEvent.change(field(/Are you still working/i), { target: { value: '20' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save policy' }));

    await waitFor(() => expect(screen.getByText('must be in 13..24')).toBeTruthy());
    expect(screen.getByTestId('policy-settings-status').textContent).toContain('Stale shift hours must be less than 25.');
    expect(screen.getByRole('alert').textContent).toBe(UNAVAILABLE);
    expect(field(/Are you still working/i).getAttribute('aria-invalid')).toBe('true');

    // Editing the field clears its server message.
    fireEvent.change(field(/Are you still working/i), { target: { value: '21' } });
    expect(screen.queryByText('must be in 13..24')).toBeNull();
  });

  it('tells a demo company the approval is not required to switch on', async () => {
    await renderCard(response({
      kiosk_wording: {
        approved: false, approved_at: null, approved_by: null, approved_revision: null, note: null, revision: 'revision-6',
        required_for_switch_on: false, can_manage: true,
      },
    }));

    expect(screen.getByText('Not required')).toBeTruthy();
    expect(screen.getByTestId('wording-approval-status').textContent).toContain('Not needed for this company');
  });

  it('shows a retry when the policy cannot load', async () => {
    vi.mocked(timekeepingPolicySettingsApi.get).mockRejectedValueOnce(new Error('Network down'));
    vi.mocked(timekeepingPolicySettingsApi.get).mockResolvedValueOnce(response());
    render(<TimekeepingPolicySettingsCard />);

    fireEvent.click(await screen.findByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(screen.getByText('When a break runs past its limit')).toBeTruthy());
    expect(timekeepingPolicySettingsApi.get).toHaveBeenLastCalledWith(undefined, expect.any(AbortSignal));
  });
});
