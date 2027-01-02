// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { FulfillmentStepDefaultsResponse } from '@/services/fulfillmentSteps';
import { FulfillmentStepDefaultsCard } from './FulfillmentStepDefaultsCard';

const mocks = vi.hoisted(() => ({ defaults: vi.fn(), updateDefaults: vi.fn() }));
const actor = vi.hoisted(() => ({ isAdmin: true }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isAdmin: actor.isAdmin, hasCapability: () => actor.isAdmin }) }));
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
  render(<FulfillmentStepDefaultsCard companyId={7} companyName="Example Client" canEdit />);

  const prep = await screen.findByTestId('defaults-prep_tax_checks');
  expect(mocks.defaults).toHaveBeenCalledWith(7);
  const save = screen.getByRole('button', { name: 'Save standard steps' }) as HTMLButtonElement;
  expect(save.disabled).toBe(true);

  fireEvent.change(within(prep).getByLabelText('Who does it'), { target: { value: '4' } });
  fireEvent.click(within(prep).getByLabelText('Proof required'));
  const offset = within(prep).getByLabelText('Due') as HTMLSelectElement;
  expect(Array.from(offset.options).map(option => Number(option.value))).toEqual(Array.from({ length: 22 }, (_, index) => index - 7));
  expect(within(offset).getByRole('option', { name: '7 days before payday' })).toBeTruthy();
  fireEvent.change(offset, { target: { value: '2' } });
  fireEvent.click(within(screen.getByTestId('defaults-deliver_payroll_checks')).getByLabelText('Use this step'));
  fireEvent.click(within(screen.getByTestId('defaults-drop_tax_checks')).getByRole('button', { name: 'Match your firm again' }));
  expect(save.disabled).toBe(false);
  fireEvent.click(save);

  await waitFor(() => expect(mocks.updateDefaults).toHaveBeenCalledWith([
    { step_key: 'prep_tax_checks', enabled: true, due_offset_days_from_payday: 2, proof_required: true, default_assignee_id: 4 },
    { step_key: 'drop_tax_checks', inherit: true },
    { step_key: 'deliver_payroll_checks', enabled: false, due_offset_days_from_payday: 0, proof_required: true, default_assignee_id: null },
  ], 7));
  await waitFor(() => expect(screen.getByRole('status').textContent).toContain('apply to payrolls you finish from now on'));
});

it('labels a saved owner who is no longer eligible and never shows names it was not given', async () => {
  render(<FulfillmentStepDefaultsCard companyId={7} companyName="Example Client" canEdit />);
  const payroll = await screen.findByTestId('defaults-prep_payroll_checks');
  expect(within(payroll).getByRole('option', { name: 'Former staff member (no longer eligible)' })).toBeTruthy();
  expect(within(payroll).getByText('Same as your firm')).toBeTruthy();
});

it('while the switch is off, lists the steps and gives one way to turn them on, with nothing greyed out', async () => {
  mocks.defaults.mockResolvedValue(defaults({ firm_ops_enabled: false }));
  const card = (firmOff = false) => <MemoryRouter><FulfillmentStepDefaultsCard companyId={7} companyName="Example Client" canEdit firmOff={firmOff} /></MemoryRouter>;
  actor.isAdmin = true;
  render(card());
  expect(await screen.findByText('The standard steps are off for Example Client')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Go to the switch' }).getAttribute('href')).toBe('/companies/7/package#company-modules');
  expect(within(screen.getByRole('list', { name: 'Standard steps' })).getAllByRole('listitem').map(item => item.textContent)).toContain('Drop off tax checks1 day after payday');
  expect(screen.queryByRole('button')).toBeNull();
  expect(screen.queryByRole('checkbox')).toBeNull();
  cleanup();

  // Someone who can't turn it on gets an email to send, naming the client and the switch.
  actor.isAdmin = false;
  render(card());
  const ask = (await screen.findByRole('link', { name: 'Ask an admin' })).getAttribute('href')!;
  expect(ask.startsWith('mailto:?subject=')).toBe(true);
  expect(decodeURIComponent(ask)).toContain('/companies/7/package#company-modules');
  cleanup();

  // The page already asks for the firm's switch: no second button here.
  render(card(true));
  expect(await screen.findByText(/These steps are off for Example Client too/)).toBeTruthy();
  expect(screen.queryByRole('link')).toBeNull();
  actor.isAdmin = true;
});

it('stays hidden without crashing when the response lacks fulfillment step defaults', async () => {
  mocks.defaults.mockResolvedValue({ data: [] } as unknown as FulfillmentStepDefaultsResponse);
  const { container } = render(<FulfillmentStepDefaultsCard companyId={7} companyName="Example Client" canEdit />);
  await waitFor(() => expect(mocks.defaults).toHaveBeenCalledWith(7));
  expect(container.firstChild).toBeNull();
});

it('hides superseded company controls while inheritance is pending and allows keeping client settings', async () => {
  render(<FulfillmentStepDefaultsCard companyId={7} companyName="Example Client" canEdit />);
  const drop = await screen.findByTestId('defaults-drop_tax_checks');
  expect(within(drop).getByLabelText('Use this step')).toBeTruthy();

  fireEvent.click(within(drop).getByRole('button', { name: 'Match your firm again' }));
  expect(within(drop).queryByLabelText('Use this step')).toBeNull();
  expect(within(drop).getByText('This step will match your firm again when you save.')).toBeTruthy();

  fireEvent.click(within(drop).getByRole('button', { name: 'Keep this client’s own' }));
  expect(within(drop).getByLabelText('Use this step')).toBeTruthy();
});
