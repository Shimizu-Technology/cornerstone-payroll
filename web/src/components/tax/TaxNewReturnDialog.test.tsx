// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { TaxWorkflowStage } from '@/services/tax-practice';
import { TaxNewReturnDialog } from './TaxNewReturnDialog';
import { TaxPracticeContextProvider } from './TaxPracticeContext';

const mocks = vi.hoisted(() => ({ api: { startReturn: vi.fn(), listClients: vi.fn(), listWorkflowStages: vi.fn() } }));
vi.mock('@/services/tax-practice', async (original) => ({ ...(await original<object>()), taxPracticeApi: mocks.api }));

const DRAFT = 'tax-practice:3:1:start-return-draft';
const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };
const stages = [
  { id: 1, name: 'Intake Received', position: 0, is_active: true, portal_action_kind: 'none' },
  { id: 2, name: 'Documents Pending', position: 10, is_active: true, portal_action_kind: 'documents_needed' },
] as TaxWorkflowStage[];
const started = { return: { id: 99 }, client: {}, document_requests: [], client_email: null, repeated: false };
const refused = (status: number, code: string, extra: object = {}, message = 'Validation failed') => new ApiError(message, status, undefined, { code, ...extra });

const onStarted = vi.fn();
const onClose = vi.fn();
function open(props: Partial<Parameters<typeof TaxNewReturnDialog>[0]> = {}) {
  const view = render(
    <MemoryRouter>
      <TaxPracticeContextProvider value={context}>
        <TaxNewReturnDialog open stages={stages} onClose={onClose} onStarted={onStarted} {...props} />
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
  return { ...view, dialog: within(screen.getByRole('dialog', { name: 'New return' })) };
}
const value = (label: string) => screen.getByLabelText<HTMLInputElement>(label).value;
const sent = (call = 0) => mocks.api.startReturn.mock.calls[call][0];
async function typePerson() {
  await userEvent.type(screen.getByLabelText('First name'), 'Mina');
  await userEvent.type(screen.getByLabelText('Last name'), 'Demo');
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.api.startReturn.mockResolvedValue(started);
  mocks.api.listClients.mockResolvedValue({
    items: [
      { id: 5, display_name: 'Rosa Demo', business_name: null, phone: '671-555-0100', client_type: 'individual' },
      { id: 6, display_name: 'Rosa Demo', business_name: 'Demo Bakery', phone: '671-555-0199', client_type: 'individual' },
    ], page: 1, perPage: 8, total: 2,
  });
});
afterEach(cleanup);

describe('TaxNewReturnDialog', () => {
  it('adds someone new, their return, fee and papers with one button that says so', async () => {
    const { dialog } = open();
    expect(dialog.getByText('Social Security numbers stay in your tax software, not here.')).toBeTruthy();
    await typePerson();
    await userEvent.type(screen.getByLabelText('Our fee (optional)'), '175');
    await userEvent.click(dialog.getByRole('button', { name: 'W-2' }));
    await userEvent.type(screen.getByLabelText('Another paper (optional)'), 'Bank statement{Enter}');
    expect(mocks.api.startReturn).not.toHaveBeenCalled();
    expect(dialog.getByRole('button', { name: 'Bank statement' }).getAttribute('aria-pressed')).toBe('true');
    expect(dialog.getByText('· Starts in Documents Pending')).toBeTruthy();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    await waitFor(() => expect(onStarted).toHaveBeenCalledWith({ id: 99 }));
    expect(mocks.api.startReturn).toHaveBeenCalledTimes(1);
    expect(sent()).toMatchObject({
      client: { first_name: 'Mina', last_name: 'Demo' }, tax_return: { base_fee_cents: 17500, assigned_to_id: null, tax_workflow_stage_id: 2 },
      requests: [{ label: 'W-2', category: 'w2' }, { label: 'Bank statement', category: 'other' }],
    });
    expect(sessionStorage.getItem(DRAFT)).toBeNull();
  });

  it('puts the cursor on the first problem and sends nothing', async () => {
    const { dialog } = open();
    await userEvent.type(screen.getByLabelText('First name'), 'Mina');
    await userEvent.type(screen.getByLabelText('Our fee (optional)'), 'lots');
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Last name')));
    expect(dialog.getByText('Enter a last name.')).toBeTruthy();
    expect(dialog.getByText('Enter an amount like 175 or 175.00.')).toBeTruthy();
    expect(mocks.api.startReturn).not.toHaveBeenCalled();
  });

  it('offers the client we have, and starts for them without touching their record', async () => {
    const match = { id: 8, name: 'Mina Demo', client_type: 'business', business_name: null, phone: '671-555-0123', archived: false };
    mocks.api.startReturn.mockRejectedValueOnce(refused(409, 'tax_client_exists', { matches: [match] }, 'We already have a Mina Demo.'));
    const { dialog } = open();
    await typePerson();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    const known = within(await dialog.findByRole('list', { name: 'Clients we have' }));
    expect(dialog.getByText('We already have a Mina Demo.')).toBeTruthy();
    expect(known.getByText('671-555-0123')).toBeTruthy();
    await userEvent.click(known.getByRole('button', { name: 'Use this client' }));
    expect(dialog.queryByRole('list', { name: 'Clients we have' })).toBeNull();
    expect(value('Form')).toBe(''); // a business: nobody guesses its form
    await userEvent.selectOptions(screen.getByLabelText('Form'), '1120');
    await userEvent.click(dialog.getByRole('button', { name: 'Start the return' }));
    await waitFor(() => expect(onStarted).toHaveBeenCalled());
    expect(sent(1).tax_client_id).toBe(8);
    expect(sent(1)).not.toHaveProperty('client');
  });

  it('adds another person with the same name only after staff have seen every match', async () => {
    const match = (id: number, archived = false) => ({ id, name: 'Mina Demo', client_type: 'individual', business_name: null, phone: null, archived });
    mocks.api.startReturn
      .mockRejectedValueOnce(refused(409, 'tax_client_exists', { matches: [match(8, true)] }, 'We already have a Mina Demo.'))
      .mockRejectedValueOnce(refused(409, 'tax_client_exists', { matches: [match(12)] }, 'We already have a Mina Demo.'));
    const { dialog } = open();
    await typePerson();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    expect((await dialog.findByRole('link', { name: 'Open to make active' })).getAttribute('href')).toBe('/tax/clients/8');
    expect(dialog.queryByRole('button', { name: 'Use this client' })).toBeNull();
    await userEvent.click(dialog.getByRole('button', { name: /Add another Mina Demo/ }));
    await dialog.findByRole('button', { name: 'Use this client' });
    expect(sent(1).confirmed_client_ids).toEqual([8]);
    await userEvent.click(dialog.getByRole('button', { name: /Add another Mina Demo/ }));
    await waitFor(() => expect(onStarted).toHaveBeenCalled());
    expect(sent(2).confirmed_client_ids).toEqual([8, 12]);
    expect(new Set([0, 1, 2].map((call) => sent(call).request_key)).size).toBe(1);
  });

  it('asks again about someone else once the name or phone changes', async () => {
    const match = { id: 8, name: 'Mina Demo', client_type: 'individual', business_name: null, phone: '671-555-0123', archived: false };
    mocks.api.startReturn
      .mockRejectedValueOnce(refused(409, 'tax_client_exists', { matches: [match] }, 'We already have a Mina Demo.'))
      .mockRejectedValueOnce(refused(422, 'tax_client_invalid', { errors: ['Phone is invalid'] }));
    const { dialog } = open();
    await typePerson();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    await userEvent.click(await dialog.findByRole('button', { name: /Add another Mina Demo/ }));
    await dialog.findByText('Phone is invalid. Nothing was saved.');
    await userEvent.type(screen.getByLabelText('Phone (optional)'), '671-555-0123');
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    await waitFor(() => expect(mocks.api.startReturn).toHaveBeenCalledTimes(3));
    expect([1, 2].map((call) => sent(call).confirmed_client_ids)).toEqual([[8], []]);
  });

  it('loads the stages before starting when the page has none, and saves nothing when it can’t', async () => {
    mocks.api.listWorkflowStages.mockRejectedValueOnce(new ApiError('Offline', 0)).mockResolvedValue(stages);
    const { dialog } = open({ stages: [] });
    await typePerson();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    expect(await dialog.findByText(/We couldn’t load your stages, so nothing was saved/)).toBeTruthy();
    expect(mocks.api.startReturn).not.toHaveBeenCalled();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    await waitFor(() => expect(onStarted).toHaveBeenCalled());
    expect(sent().tax_return.tax_workflow_stage_id).toBe(1);
  });

  it('loads the saved stage before starting a restored draft', async () => {
    const selectedStage = stages[1];
    sessionStorage.setItem(DRAFT, JSON.stringify({
      first_name: 'Mina', last_name: 'Demo', stage_id: String(selectedStage.id),
    }));
    mocks.api.listWorkflowStages.mockResolvedValue(stages);
    const { dialog } = open({ stages: [] });
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    await waitFor(() => expect(onStarted).toHaveBeenCalled());
    expect(mocks.api.listWorkflowStages).toHaveBeenCalled();
    expect(sent().tax_return.tax_workflow_stage_id).toBe(selectedStage.id);
  });

  it('starts nothing when they leave while the stages are still loading', async () => {
    let answer: (result: typeof stages) => void = () => undefined;
    mocks.api.listWorkflowStages.mockImplementation(() => new Promise((resolve) => { answer = resolve; }));
    const { dialog, unmount } = open({ stages: [] });
    await typePerson();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    await waitFor(() => expect(mocks.api.listWorkflowStages).toHaveBeenCalled());
    unmount();
    answer(stages);
    await new Promise((resolve) => { setTimeout(resolve, 0); });
    expect(mocks.api.startReturn).not.toHaveBeenCalled();
    expect(onStarted).not.toHaveBeenCalled();
    expect(sessionStorage.getItem(DRAFT)).toContain('Mina');
  });

  it('guesses no form until the client whose page it opened from has loaded', async () => {
    const { dialog } = open({ clientId: 5 });
    expect(value('Form')).toBe('');
    await userEvent.click(dialog.getByRole('button', { name: 'Start the return' }));
    expect(await dialog.findByText('Choose the form.')).toBeTruthy();
    expect(mocks.api.startReturn).not.toHaveBeenCalled();
  });

  it('keeps the key across a reload when a save with nothing typed was lost, and an agency staff chose', async () => {
    mocks.api.startReturn.mockRejectedValueOnce(new ApiError('Offline', 0));
    const rosa = { clientId: 5, client: { id: 5, name: 'Rosa Demo', type: 'individual' as const } };
    const first = open(rosa);
    await userEvent.click(first.dialog.getByRole('button', { name: 'Start the return' }));
    await first.dialog.findByText(/Try again: it won’t be added twice/);
    first.unmount();
    const { dialog } = open(rosa);
    await userEvent.selectOptions(screen.getByLabelText('Agency'), 'federal');
    await userEvent.selectOptions(screen.getByLabelText('Form'), '1120');
    await userEvent.click(dialog.getByRole('button', { name: 'Start the return' }));
    await waitFor(() => expect(onStarted).toHaveBeenCalled());
    expect(sent(1).request_key).toBe(sent(0).request_key);
    expect(sent(1).tax_return).toMatchObject({ form_type: '1120', jurisdiction: 'federal' });
  });

  it('says so when the chosen client is archived', async () => {
    mocks.api.startReturn.mockRejectedValueOnce(refused(422, 'tax_client_archived'));
    const { dialog } = open({ clientId: 5, client: { id: 5, name: 'Rosa Demo', type: 'individual' } });
    await userEvent.click(dialog.getByRole('button', { name: 'Start the return' }));
    const alert = await dialog.findByText(/This client is archived. Make them active on their page/);
    await waitFor(() => expect(document.activeElement).toBe(alert));
  });

  it('finds a client we have by phone and tells two people with one name apart', async () => {
    const { dialog } = open();
    await userEvent.click(dialog.getByRole('radio', { name: 'A client we have' }));
    await userEvent.type(screen.getByLabelText('Client'), '555-0199');
    await waitFor(() => expect(mocks.api.listClients).toHaveBeenLastCalledWith(expect.objectContaining({ q: '555-0199' }), expect.anything()));
    await userEvent.click(await dialog.findByRole('button', { name: /Demo Bakery · 671-555-0199/ }));
    await userEvent.click(dialog.getByRole('button', { name: 'Start the return' }));
    await waitFor(() => expect(sent().tax_client_id).toBe(6));
  });

  it('names a return the client already has on the form, keeping what was typed', async () => {
    mocks.api.startReturn.mockRejectedValueOnce(refused(422, 'tax_return_duplicate'));
    const { dialog } = open({ clientId: 5, client: { id: 5, name: 'Rosa Demo', type: 'individual' } });
    await userEvent.type(screen.getByLabelText('Our fee (optional)'), '250');
    await userEvent.click(dialog.getByRole('button', { name: 'Start the return' }));
    expect(await dialog.findByText(/Rosa Demo already has a \d{4} individual return on Form 1040/)).toBeTruthy();
    await waitFor(() => expect(document.activeElement).toBe(screen.getByLabelText('Form')));
    expect(value('Our fee (optional)')).toBe('250');
    await userEvent.type(screen.getByLabelText('Tax year'), '{Backspace}0');
    expect(dialog.queryByText(/already has a/)).toBeNull();
  });

  it('retries a save whose answer was lost with the same key, and opens the return if it had saved', async () => {
    mocks.api.startReturn
      .mockRejectedValueOnce(new ApiError('Offline', 0))
      .mockRejectedValueOnce(refused(409, 'start_already_saved', { return: { id: 77 } }));
    const { dialog } = open();
    await typePerson();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    expect(await dialog.findByText(/Try again: it won’t be added twice/)).toBeTruthy();
    expect(value('Last name')).toBe('Demo');
    await userEvent.type(screen.getByLabelText('Our fee (optional)'), '10');
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    await userEvent.click(await dialog.findByRole('button', { name: 'Open the return' }));
    expect(onStarted).toHaveBeenCalledWith({ id: 77 });
    expect(sent(1).request_key).toBe(sent(0).request_key);
  });

  it('says what the server refused and that nothing was saved', async () => {
    mocks.api.startReturn.mockRejectedValueOnce(refused(422, 'tax_client_invalid', { errors: ['Email is invalid'] }));
    const { dialog } = open();
    await typePerson();
    await userEvent.click(dialog.getByRole('button', { name: 'Add Mina and start' }));
    const alert = await dialog.findByText('Email is invalid. Nothing was saved.');
    await waitFor(() => expect(document.activeElement).toBe(alert));
  });

  it('starts once when the button is tapped twice', async () => {
    let answer: (result: typeof started) => void = () => undefined;
    mocks.api.startReturn.mockImplementation(() => new Promise((resolve) => { answer = resolve; }));
    const { dialog } = open();
    await typePerson();
    await userEvent.dblClick(dialog.getByRole('button', { name: 'Add Mina and start' }));
    expect(mocks.api.startReturn).toHaveBeenCalledTimes(1);
    answer(started);
    await waitFor(() => expect(onStarted).toHaveBeenCalledTimes(1));
  });

  it('keeps what was typed across a reload, without the birth date, until it is cancelled', async () => {
    const first = open();
    await typePerson();
    await userEvent.type(screen.getByLabelText('Birth date (optional)'), '1990-01-02');
    expect(JSON.parse(sessionStorage.getItem(DRAFT) ?? '{}')).not.toHaveProperty('date_of_birth');
    first.unmount();
    const { dialog } = open();
    expect(dialog.getByText(/We kept the return you were starting/)).toBeTruthy();
    expect(value('First name')).toBe('Mina');
    expect(value('Birth date (optional)')).toBe('');
    await userEvent.click(dialog.getByRole('button', { name: 'Cancel' }));
    expect(onClose).toHaveBeenCalled();
    expect(sessionStorage.getItem(DRAFT)).toBeNull();
  });

  it('never carries what was typed for someone else over to the client whose page it opened from', async () => {
    const first = open();
    await typePerson();
    first.unmount();
    const { dialog } = open({ clientId: 5, client: { id: 5, name: 'Rosa Demo', type: 'business' } });
    expect(dialog.queryByText(/We kept the return/)).toBeNull();
    expect(dialog.getByText('Rosa Demo')).toBeTruthy();
    expect(value('Form')).toBe('');
    expect(sessionStorage.getItem(DRAFT)).toBeNull();
  });
});
