// @vitest-environment jsdom
import { act, cleanup, fireEvent, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { FulfillmentChecklist } from './FulfillmentChecklist';
import { PayRunFulfillmentPanel } from './PayRunFulfillmentPanel';
import { fulfillmentView, proofDocument, step } from './fulfillmentFixtures';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

const mocks = vi.hoisted(() => ({
  get: vi.fn(), update: vi.fn(), initialize: vi.fn(), uploadProof: vi.fn(), linkProof: vi.fn(),
  linkableDocuments: vi.fn(), downloadProof: vi.fn(), updateCustomItem: vi.fn(),
}));
vi.mock('@/services/fulfillmentSteps', async original => ({ ...await original<object>(), fulfillmentStepsApi: mocks }));

beforeEach(() => {
  Object.values(mocks).forEach(mock => mock.mockReset());
  mocks.get.mockResolvedValue(fulfillmentView());
});
afterEach(cleanup);

function renderChecklist(onChanged = vi.fn(), onOpenLink = vi.fn()) {
  render(<MemoryRouter><FulfillmentChecklist companyId={7} payPeriodId={41} onChanged={onChanged} onOpenLink={onOpenLink} /></MemoryRouter>);
  return { onChanged, onOpenLink };
}

async function card(stepKey: string): Promise<HTMLElement> {
  return screen.findByTestId(`fulfillment-step-${stepKey}`);
}

// Controls stay disabled until the last save settles; clicking one sooner does nothing.
async function enabledButton(container: () => HTMLElement | Promise<HTMLElement>, name: string | RegExp): Promise<HTMLButtonElement> {
  return waitFor(async () => {
    const button = within(await container()).getByRole('button', { name }) as HTMLButtonElement;
    expect(button.disabled).toBe(false);
    return button;
  });
}

it('shows combined progress, owners, calendar warnings and live Payroll status for the run', async () => {
  const { onOpenLink } = renderChecklist();

  expect((await screen.findByTestId('fulfillment-progress')).textContent).toBe('3 of 5');
  expect(mocks.get).toHaveBeenCalledWith(7, 41);
  const drop = await card('drop_tax_checks');
  expect(within(drop).getByText('Guam holidays for 2028 are not loaded yet.')).toBeTruthy();
  expect(within(drop).getByText('Proof required')).toBeTruthy();
  expect(within(await card('deliver_payroll_checks')).getAllByText('Former staff member').length).toBeGreaterThan(0);

  const live = screen.getByTestId('fulfillment-live-signals');
  expect(within(live).getByText('2 checks · 1 printed · 0 paid')).toBeTruthy();
  expect(within(live).getByText('3 paper · 3 printed · 1 delivered')).toBeTruthy();
  expect(within(live).getByTestId('auto-check-eftps_recorded').textContent).toContain('EFTPS payment');
  fireEvent.click(within(live).getByRole('button', { name: 'Open Guam Form 500' }));
  expect(onOpenLink).toHaveBeenCalledWith('/pay-periods/41/form-500');
});

it('holds a dependent step until its prerequisite is done and blocks reopening a prerequisite in use', async () => {
  mocks.get.mockResolvedValue(fulfillmentView({
    steps: [
      step({ id: 1, step_key: 'prep_tax_checks', label: 'Prepare tax checks', position: 1, status: 'in_progress' }),
      step({ id: 2, step_key: 'drop_tax_checks', label: 'Drop off tax checks', position: 2,
        prerequisite: { step_key: 'prep_tax_checks', label: 'Prepare tax checks', satisfied: false } }),
      step({ id: 3, step_key: 'prep_payroll_checks', label: 'Prepare payroll checks', position: 3, status: 'done', reopen_blocked_by: 'Deliver payroll checks' }),
    ],
  }));
  renderChecklist();

  const drop = await card('drop_tax_checks');
  expect(within(drop).getByText('Waits for “Prepare tax checks” to be done.')).toBeTruthy();
  expect((within(drop).getByRole('button', { name: 'Start' }) as HTMLButtonElement).disabled).toBe(true);
  expect((within(drop).getByRole('button', { name: /Mark done/ }) as HTMLButtonElement).disabled).toBe(true);
  const prepPayroll = await card('prep_payroll_checks');
  expect((within(prepPayroll).getByRole('button', { name: 'Reopen' }) as HTMLButtonElement).disabled).toBe(true);
  expect(within(prepPayroll).getByText('Reopen “Deliver payroll checks” first.')).toBeTruthy();
});

it('requires proof or a receipt reference before a proof-required step can be marked done', async () => {
  mocks.update.mockResolvedValue(fulfillmentView());
  const initialLoad = Promise.resolve(fulfillmentView());
  mocks.get.mockReturnValue(initialLoad);
  const { onChanged } = renderChecklist();

  // Flush the initial load and mount effects before interacting with the receipt field.
  await act(async () => { await initialLoad; });
  const drop = screen.getByTestId('fulfillment-step-drop_tax_checks');
  const markDone = within(drop).getByRole('button', { name: /Mark done/ }) as HTMLButtonElement;
  expect(markDone.disabled).toBe(true);
  expect(within(drop).getByText('Attach proof or enter a receipt reference to mark this step done.')).toBeTruthy();

  fireEvent.change(within(drop).getByLabelText('Receipt reference'), { target: { value: 'Treasurer receipt 4410' } });
  expect(markDone.disabled).toBe(false);
  fireEvent.click(markDone);

  await waitFor(() => expect(mocks.update).toHaveBeenCalledWith(7, 41, expect.objectContaining({ id: 2, lock_version: 0 }),
    { status: 'done', proof_note: 'Treasurer receipt 4410' }));
  expect((await screen.findByRole('status')).textContent).toContain('marked done');
  expect(onChanged).toHaveBeenCalled();
});

it('blocks a step with a reason, uploads proof, and links an existing staff-only file', async () => {
  mocks.update.mockResolvedValue(fulfillmentView());
  mocks.uploadProof.mockResolvedValue(fulfillmentView());
  mocks.linkProof.mockResolvedValue(fulfillmentView());
  mocks.linkableDocuments.mockResolvedValue({ data: [{ id: 88, title: 'Signed delivery slip', file_name: 'slip.pdf', category: 'misc', created_at: '2026-12-05T00:00:00Z' }] });
  renderChecklist();

  const deliver = await card('deliver_payroll_checks');
  fireEvent.click(within(deliver).getByRole('button', { name: 'Block' }));
  const save = within(deliver).getByRole('button', { name: 'Save blocker' }) as HTMLButtonElement;
  expect(save.disabled).toBe(true);
  fireEvent.change(within(deliver).getByLabelText('Why is this step blocked?'), { target: { value: 'Client office closed' } });
  fireEvent.click(save);
  await waitFor(() => expect(mocks.update).toHaveBeenCalledWith(7, 41, expect.objectContaining({ id: 4 }), { status: 'blocked', blocker_reason: 'Client office closed' }));

  const file = new File(['receipt'], 'receipt.pdf', { type: 'application/pdf' });
  fireEvent.change(screen.getByTestId('proof-file-deliver_payroll_checks'), { target: { files: [file] } });
  await waitFor(() => expect(mocks.uploadProof).toHaveBeenCalledWith(7, 41, expect.objectContaining({ id: 4 }), file));

  fireEvent.click(await enabledButton(() => card('deliver_payroll_checks'), /Link staff file/));
  const select = await within(await card('deliver_payroll_checks')).findByLabelText('Staff-only file');
  await waitFor(() => expect(within(select).getByRole('option', { name: 'Signed delivery slip' })).toBeTruthy());
  fireEvent.change(select, { target: { value: '88' } });
  fireEvent.click(within(await card('deliver_payroll_checks')).getByRole('button', { name: 'Link file' }));
  await waitFor(() => expect(mocks.linkProof).toHaveBeenCalledWith(7, 41, expect.objectContaining({ id: 4 }), 88));
});

it('reloads the latest steps when a change was made somewhere else', async () => {
  mocks.update.mockRejectedValue(new ApiError('This step changed since you opened it. Reload to see the latest and try again.', 409));
  renderChecklist();

  fireEvent.click(within(await card('deliver_payroll_checks')).getByRole('button', { name: 'Block' }));
  fireEvent.change(screen.getByLabelText('Why is this step blocked?'), { target: { value: 'Waiting on courier' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save blocker' }));

  expect((await screen.findByRole('alert')).textContent).toContain('changed since you opened it');
  expect(mocks.get).toHaveBeenCalledTimes(2);
});

it('offers close-out hints as suggestions with an explicit manual confirmation', async () => {
  mocks.updateCustomItem.mockResolvedValue({ item: {} });
  renderChecklist();

  const met = await screen.findByTestId('custom-item-federal_deposit');
  expect(within(met).getByTestId('signal-hint-federal_deposit').textContent).toContain('Confirm it yourself');
  const unmet = screen.getByTestId('custom-item-guam_withholding');
  expect(within(unmet).getByTestId('signal-hint-guam_withholding').textContent).toContain('You can still complete it');

  fireEvent.click(within(unmet).getByRole('button', { name: 'Mark complete anyway' }));
  await waitFor(() => expect(mocks.updateCustomItem).toHaveBeenCalledWith(7, 41, 52, { status: 'completed' }));
  fireEvent.click(await enabledButton(() => screen.getByTestId('custom-item-federal_deposit'), 'Confirm complete'));
  await waitFor(() => expect(mocks.updateCustomItem).toHaveBeenCalledWith(7, 41, 51, { status: 'completed' }));
});

it('keeps history and proof downloads readable when the switch is off, with no edit controls', async () => {
  const proof = proofDocument();
  const readOnly = fulfillmentView({
    firm_ops_enabled: false,
    editable: false,
    eligible_assignees: [],
    steps: fulfillmentView().steps.map(item => ({ ...item, editable: false, proof_document: item.id === 2 ? proof : null })),
    custom_items: fulfillmentView().custom_items.map(item => ({ ...item, editable: false })),
  });
  mocks.get.mockResolvedValue(readOnly);
  mocks.downloadProof.mockResolvedValue({ blob: new Blob(['x']), filename: 'receipt.pdf' });
  const createObjectURL = vi.fn(() => 'blob:proof');
  Object.assign(URL, { createObjectURL, revokeObjectURL: vi.fn() });
  renderChecklist();

  expect(await screen.findByText(/Run deadlines & cycle reminders is off/)).toBeTruthy();
  expect(screen.getByTestId('fulfillment-read-only').textContent).toBe('Read-only');
  expect(screen.queryByRole('button', { name: /Mark done/ })).toBeNull();
  expect(screen.queryByRole('button', { name: /Upload proof/ })).toBeNull();
  expect(screen.queryByRole('button', { name: 'Mark complete anyway' })).toBeNull();
  expect(screen.getAllByText(/History \(1\)/).length).toBe(4);

  fireEvent.click(screen.getByRole('button', { name: 'Download proof for Drop off tax checks' }));
  await waitFor(() => expect(mocks.downloadProof).toHaveBeenCalledWith(7, proof));
});

it('reports step results as toasts so actions never move the controls (UI-07) and keeps touch targets at 44px', async () => {
  renderChecklist();
  expect(screen.queryByTestId('fulfillment-feedback')).toBeNull();
  const buttons = within(await card('drop_tax_checks')).getAllByRole('button');
  buttons.forEach(button => expect(button.className).toMatch(/min-h-11/));
});

it('starts steps on a recent run committed before the switch was on, and hides the pay-run panel when there is nothing to track', async () => {
  mocks.get.mockResolvedValueOnce(fulfillmentView({ steps: [], custom_items: [], can_initialize: true, progress: { done: 0, applicable: 0, label: '0 of 0', complete: true, open_step_count: 0, open_item_count: 0 } }));
  mocks.initialize.mockResolvedValue({ created_step_keys: ['prep_tax_checks'] });
  render(<MemoryRouter><PayRunFulfillmentPanel companyId={7} payPeriodId={41} /></MemoryRouter>);

  const panel = screen.getByTestId('pay-run-fulfillment-panel');
  await waitFor(() => expect(panel.hidden).toBe(false));
  fireEvent.click(await screen.findByRole('button', { name: 'Initialize fulfillment steps' }));
  await waitFor(() => expect(mocks.initialize).toHaveBeenCalledWith(7, 41));
  await waitFor(() => expect(mocks.get).toHaveBeenCalledTimes(2));
  cleanup();

  mocks.get.mockResolvedValue(fulfillmentView({ steps: [], custom_items: [], can_initialize: false, firm_ops_enabled: false, editable: false }));
  render(<MemoryRouter><PayRunFulfillmentPanel companyId={7} payPeriodId={42} /></MemoryRouter>);
  await waitFor(() => expect(mocks.get).toHaveBeenCalledWith(7, 42));
  expect(screen.getByTestId('pay-run-fulfillment-panel').hidden).toBe(true);
});

it('says "Steps read-only" when the switch is off but close-out items can still be completed', async () => {
  // The backend payload with payroll.firm_ops off: steps locked, #1026 items still editable.
  const base = fulfillmentView();
  mocks.get.mockResolvedValue({
    ...base,
    firm_ops_enabled: false,
    editable: false,
    eligible_assignees: [],
    steps: base.steps.map(item => ({ ...item, editable: false })),
    custom_items_editable: true,
  });
  renderChecklist();

  expect((await screen.findByTestId('fulfillment-read-only')).textContent).toBe('Steps read-only');
  expect(screen.queryByRole('button', { name: /Mark done/ })).toBeNull();
  expect(screen.getByRole('button', { name: 'Mark complete anyway' })).toBeTruthy();
});

it('refuses proof that failed its safety check and shows a pending check plainly', async () => {
  const base = fulfillmentView();
  mocks.get.mockResolvedValue({
    ...base,
    steps: base.steps.map(item => {
      if (item.step_key === 'drop_tax_checks') return { ...item, proof_document: proofDocument({ scan_status: 'infected', available: false }) };
      if (item.step_key === 'deliver_payroll_checks') return { ...item, proof_document: proofDocument({ id: 6, scan_status: 'pending', available: false }) };
      return item;
    }),
  });
  renderChecklist();

  const drop = await card('drop_tax_checks');
  expect(within(drop).getByTestId('proof-scan-drop_tax_checks').textContent).toBe('Failed safety check — replace proof');
  const markDone = within(drop).getByRole('button', { name: /Mark done/ }) as HTMLButtonElement;
  expect(markDone.disabled).toBe(true);
  expect(within(drop).getByText(/failed its safety check. Attach a replacement/)).toBeTruthy();
  expect(within(drop).queryByRole('button', { name: /Download proof/ })).toBeNull();
  fireEvent.change(within(drop).getByLabelText('Receipt reference'), { target: { value: 'Treasurer receipt 7781' } });
  await enabledButton(() => card('drop_tax_checks'), /Mark done/);

  const deliver = await card('deliver_payroll_checks');
  expect(within(deliver).getByTestId('proof-scan-deliver_payroll_checks').textContent).toBe('Safety check in progress');
  expect((within(deliver).getByRole('button', { name: /Mark done/ }) as HTMLButtonElement).disabled).toBe(false);
});

it('treats an error scan like a failed one', async () => {
  const base = fulfillmentView();
  mocks.get.mockResolvedValue({
    ...base,
    steps: base.steps.map(item => item.step_key === 'drop_tax_checks' ? { ...item, proof_document: proofDocument({ scan_status: 'error', available: false }) } : item),
  });
  renderChecklist();

  const drop = await card('drop_tax_checks');
  expect(within(drop).getByTestId('proof-scan-drop_tax_checks').textContent).toBe('Failed safety check — replace proof');
  expect((within(drop).getByRole('button', { name: /Mark done/ }) as HTMLButtonElement).disabled).toBe(true);
});

it('downloads replaced proof from the history after switch-off and labels files that cannot be read', async () => {
  const replaced = proofDocument({ id: 7, file_name: 'first-receipt.pdf' });
  const quarantined = proofDocument({ id: 8, file_name: 'bad-scan.pdf', scan_status: 'infected', available: false });
  const base = fulfillmentView();
  mocks.get.mockResolvedValue({
    ...base,
    firm_ops_enabled: false,
    editable: false,
    eligible_assignees: [],
    steps: base.steps.map(item => item.step_key !== 'drop_tax_checks' ? { ...item, editable: false } : {
      ...item,
      editable: false,
      proof_document: proofDocument(),
      events: [
        ...item.events,
        { id: 201, event_type: 'proof_attached', from_status: 'not_started', to_status: 'not_started', note: 'First receipt', occurred_at: '2026-12-05T01:00:00Z', actor: { id: 3, name: 'Sample Preparer' }, document: replaced },
        { id: 202, event_type: 'proof_replaced', from_status: 'not_started', to_status: 'not_started', note: 'Bad scan', occurred_at: '2026-12-05T02:00:00Z', actor: { id: 3, name: 'Sample Preparer' }, document: quarantined },
      ],
    }),
  });
  mocks.downloadProof.mockResolvedValue({ blob: new Blob(['x']), filename: 'first-receipt.pdf' });
  Object.assign(URL, { createObjectURL: vi.fn(() => 'blob:proof'), revokeObjectURL: vi.fn() });
  renderChecklist();

  const drop = await card('drop_tax_checks');
  fireEvent.click(within(drop).getByText('History (3)'));
  const button = within(drop).getByRole('button', { name: 'Download first-receipt.pdf from history' });
  expect(button.className).toContain('min-h-11');
  fireEvent.click(button);
  await waitFor(() => expect(mocks.downloadProof).toHaveBeenCalledWith(7, replaced));
  expect(within(drop).queryByRole('button', { name: 'Download bad-scan.pdf from history' })).toBeNull();
  expect(within(drop).getByText('Failed safety check — replace proof')).toBeTruthy();
});

it('toggles the staff file picker and recovers cleanly when the file list cannot load', async () => {
  mocks.linkableDocuments.mockRejectedValueOnce(new Error('Could not load staff files right now.'))
    .mockResolvedValueOnce({ data: [{ id: 88, title: 'Signed delivery slip', file_name: 'slip.pdf', category: 'misc', created_at: '2026-12-05T00:00:00Z' }] });
  renderChecklist();

  const deliver = await card('deliver_payroll_checks');
  const toggle = within(deliver).getByRole('button', { name: /Link staff file/ });
  fireEvent.click(toggle);
  expect((await within(deliver).findByRole('alert')).textContent).toBe('Could not load staff files right now.');
  expect(within(deliver).queryByText('Loading files…')).toBeNull();
  expect(within(deliver).getByRole('option', { name: 'Files could not be loaded' })).toBeTruthy();

  fireEvent.click(toggle);
  expect(toggle.getAttribute('aria-expanded')).toBe('false');
  expect(within(deliver).queryByLabelText('Staff-only file')).toBeNull();

  fireEvent.click(toggle);
  expect(await within(deliver).findByRole('option', { name: 'Signed delivery slip' })).toBeTruthy();
  expect(within(deliver).queryByRole('alert')).toBeNull();
});

it('keeps cancelled steps and their proof visible on a run reopened unpaid', async () => {
  const base = fulfillmentView();
  mocks.get.mockResolvedValue({
    ...base,
    editable: false,
    can_initialize: false,
    eligible_assignees: [],
    run: { ...base.run, status: 'calculated' },
    custom_items_editable: false,
    custom_items: base.custom_items.map(item => ({ ...item, status: 'cancelled' as const, editable: false })),
    steps: base.steps.map(item => ({
      ...item,
      editable: false,
      status: item.status === 'done' ? 'done' as const : 'cancelled' as const,
      proof_document: item.step_key === 'drop_tax_checks' ? proofDocument() : null,
    })),
  });
  render(<MemoryRouter><PayRunFulfillmentPanel companyId={7} payPeriodId={41} /></MemoryRouter>);

  const panel = screen.getByTestId('pay-run-fulfillment-panel');
  await waitFor(() => expect(panel.hidden).toBe(false));
  const drop = await card('drop_tax_checks');
  expect(within(drop).getByText('Cancelled')).toBeTruthy();
  expect(within(drop).getByRole('button', { name: /Download proof/ })).toBeTruthy();
  expect(screen.getByTestId('fulfillment-read-only').textContent).toBe('Read-only');
});

it('keeps the pay-run fulfillment panel hidden without crashing on an unrecognized payload', async () => {
  mocks.get.mockResolvedValue({ data: [], meta: { total_pages: 1 } });
  render(<MemoryRouter><PayRunFulfillmentPanel companyId={7} payPeriodId={41} /></MemoryRouter>);
  await waitFor(() => expect(mocks.get).toHaveBeenCalledWith(7, 41));
  expect(screen.getByTestId('pay-run-fulfillment-panel').hidden).toBe(true);
});

it('reveals the pay-run fulfillment panel with Retry when initial load fails with a 500', async () => {
  mocks.get.mockRejectedValueOnce(new Error('Server unavailable'));
  render(<MemoryRouter><PayRunFulfillmentPanel companyId={7} payPeriodId={41} /></MemoryRouter>);
  const panel = screen.getByTestId('pay-run-fulfillment-panel');
  await waitFor(() => expect(panel.hidden).toBe(false));
  expect(within(panel).getByRole('alert').textContent).toContain('Server unavailable');
  expect(within(panel).getByRole('button', { name: 'Retry' })).toBeTruthy();
});

it('shows inline refresh errors, saved custom proof notes, per-check tax signals, and staff file search', async () => {
  const view = fulfillmentView({
    custom_items: [
      { ...fulfillmentView().custom_items[0], status: 'completed', editable: false, proof_required: true, proof_notes: 'EFTPS #99102' },
    ],
    live_signals: {
      ...fulfillmentView().live_signals,
      tax_checks: {
        count: 1, printed_count: 0, paid_count: 0, link: '/companies/7/pay-runs/41/checks',
        items: [{ id: 81, check_type: 'tax_deposit', fit_deposit: true, payable_to: 'Treasurer of Guam', amount: '450.00', check_number: '2041', status: 'prepared', printed_at: null, paid_at: null }],
      },
    },
  });
  mocks.get.mockResolvedValueOnce(view).mockRejectedValueOnce(new Error('Temporary refresh failure'));
  mocks.linkableDocuments.mockResolvedValue({ data: [{ id: 90, title: 'DRT Receipt Oct', file_name: 'drt-oct.pdf', created_at: '2026-10-01T00:00:00Z' }] });
  renderChecklist();

  expect(await screen.findByText('Proof: EFTPS #99102')).toBeTruthy();
  expect(screen.getByText(/Treasurer of Guam \(#2041\) — prepared/)).toBeTruthy();

  const drop = await card('drop_tax_checks');
  fireEvent.click(within(drop).getByRole('button', { name: /Link staff file/ }));
  await waitFor(() => expect(mocks.linkableDocuments).toHaveBeenCalledWith(7, 41, undefined));
  fireEvent.change(within(drop).getByLabelText('Search staff-only files'), { target: { value: 'DRT' } });
  fireEvent.click(within(drop).getByRole('button', { name: 'Search files' }));
  await waitFor(() => expect(mocks.linkableDocuments).toHaveBeenCalledWith(7, 41, 'DRT'));

  fireEvent.click(screen.getByRole('button', { name: 'Refresh' }));
  expect((await screen.findByRole('alert')).textContent).toContain('Temporary refresh failure');
});
