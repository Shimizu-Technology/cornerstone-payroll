// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { FulfillmentStepDefaultsResponse } from '@/services/fulfillmentSteps';
import { FulfillmentStepDefaultsCard } from './FulfillmentStepDefaultsCard';

const mocks = vi.hoisted(() => ({ defaults: vi.fn(), updateDefaults: vi.fn() }));
vi.mock('@/services/fulfillmentSteps', async original => ({ ...await original<object>(), fulfillmentStepsApi: mocks }));

function defaults(overrides: Partial<FulfillmentStepDefaultsResponse> = {}): FulfillmentStepDefaultsResponse {
  return {
    company_id: 7,
    firm_ops_enabled: true,
    steps: [
      { step_key: 'prep_tax_checks', label: 'Prepare tax checks', enabled: true, due_offset_days_from_payday: 0, proof_required: false, default_assignee_id: null, default_assignee: null, source: 'platform' },
      { step_key: 'drop_tax_checks', label: 'Drop off tax checks', enabled: true, due_offset_days_from_payday: 1, proof_required: true, default_assignee_id: 3, default_assignee: { id: 3, name: 'Sample Preparer', eligible: true }, source: 'company' },
      { step_key: 'prep_payroll_checks', label: 'Prepare payroll checks', enabled: true, due_offset_days_from_payday: 0, proof_required: false, default_assignee_id: 12, default_assignee: { id: 12, name: null, eligible: false }, source: 'organization' },
      { step_key: 'deliver_payroll_checks', label: 'Deliver payroll checks', enabled: true, due_offset_days_from_payday: 0, proof_required: true, default_assignee_id: null, default_assignee: null, source: 'platform' },
    ],
    eligible_assignees: [{ id: 3, name: 'Sample Preparer' }, { id: 4, name: 'Example Reviewer' }],
    catalog: { step_keys: ['prep_tax_checks', 'drop_tax_checks', 'prep_payroll_checks', 'deliver_payroll_checks'], due_offset_range: [-7, 14] },
    ...overrides,
  };
}

beforeEach(() => {
  mocks.defaults.mockReset().mockResolvedValue(defaults());
  mocks.updateDefaults.mockReset().mockResolvedValue(defaults());
});
afterEach(cleanup);

it('edits owners, due offsets, enabled and proof settings and saves only the changed steps', async () => {
  render(<FulfillmentStepDefaultsCard companyId={7} canEdit />);

  const prep = await screen.findByTestId('defaults-prep_tax_checks');
  expect(mocks.defaults).toHaveBeenCalledWith(7);
  const save = screen.getByRole('button', { name: 'Save step defaults' }) as HTMLButtonElement;
  expect(save.disabled).toBe(true);

  fireEvent.change(within(prep).getByLabelText('Default owner'), { target: { value: '4' } });
  fireEvent.click(within(prep).getByLabelText('Proof required'));
  const offset = within(prep).getByLabelText('Due (days from payday)') as HTMLSelectElement;
  expect(Array.from(offset.options).map(option => Number(option.value))).toEqual(Array.from({ length: 22 }, (_, index) => index - 7));
  expect(within(offset).getByRole('option', { name: '7 days before payday' })).toBeTruthy();
  fireEvent.change(offset, { target: { value: '2' } });
  fireEvent.click(within(screen.getByTestId('defaults-deliver_payroll_checks')).getByLabelText('Use this step'));
  fireEvent.click(within(screen.getByTestId('defaults-drop_tax_checks')).getByRole('button', { name: 'Use the firm default' }));
  expect(save.disabled).toBe(false);
  fireEvent.click(save);

  await waitFor(() => expect(mocks.updateDefaults).toHaveBeenCalledWith([
    { step_key: 'prep_tax_checks', enabled: true, due_offset_days_from_payday: 2, proof_required: true, default_assignee_id: 4 },
    { step_key: 'drop_tax_checks', inherit: true },
    { step_key: 'deliver_payroll_checks', enabled: false, due_offset_days_from_payday: 0, proof_required: true, default_assignee_id: null },
  ], 7));
  await waitFor(() => expect(screen.getByRole('status').textContent).toContain('apply to pay runs committed from now on'));
});

it('labels a saved owner who is no longer eligible and never shows names it was not given', async () => {
  render(<FulfillmentStepDefaultsCard companyId={7} canEdit />);
  const payroll = await screen.findByTestId('defaults-prep_payroll_checks');
  expect(within(payroll).getByRole('option', { name: 'Former staff member (no longer eligible)' })).toBeTruthy();
  expect(within(payroll).getByText('Firm default')).toBeTruthy();
});

it('stays read-only while the switch is off and keeps status space reserved (UI-07)', async () => {
  mocks.defaults.mockResolvedValue(defaults({ firm_ops_enabled: false }));
  render(<FulfillmentStepDefaultsCard companyId={7} canEdit />);

  expect(await screen.findByText(/Turn on Run deadlines & cycle reminders/)).toBeTruthy();
  expect((screen.getByRole('group', { name: 'Fulfillment step defaults' }) as HTMLFieldSetElement).disabled).toBe(true);
  expect((screen.getByRole('button', { name: 'Save step defaults' }) as HTMLButtonElement).disabled).toBe(true);
  const status = screen.getByRole('status');
  expect(status.className).toContain('min-h-6');
  expect(screen.getByRole('button', { name: 'Save step defaults' }).className).toContain('min-h-11');
});

it('stays hidden without crashing when the response lacks fulfillment step defaults', async () => {
  mocks.defaults.mockResolvedValue({ data: [] } as unknown as FulfillmentStepDefaultsResponse);
  const { container } = render(<FulfillmentStepDefaultsCard companyId={7} canEdit />);
  await waitFor(() => expect(mocks.defaults).toHaveBeenCalledWith(7));
  expect(container.firstChild).toBeNull();
});

it('hides superseded company controls while inheritance is pending and allows keeping client settings', async () => {
  render(<FulfillmentStepDefaultsCard companyId={7} canEdit />);
  const drop = await screen.findByTestId('defaults-drop_tax_checks');
  expect(within(drop).getByLabelText('Use this step')).toBeTruthy();

  fireEvent.click(within(drop).getByRole('button', { name: 'Use the firm default' }));
  expect(within(drop).queryByLabelText('Use this step')).toBeNull();
  expect(within(drop).getByText('This step will revert to the firm default when you save.')).toBeTruthy();

  fireEvent.click(within(drop).getByRole('button', { name: 'Keep client settings' }));
  expect(within(drop).getByLabelText('Use this step')).toBeTruthy();
});
