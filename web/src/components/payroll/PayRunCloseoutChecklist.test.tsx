// @vitest-environment jsdom
import { cleanup, render as rtlRender, screen, within, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { closeoutChecklistsApi, type RunChecklist, type RunChecklistItem } from '@/services/closeout-checklists';
import { PayRunCloseoutChecklist } from './PayRunCloseoutChecklist';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });

vi.mock('@/services/closeout-checklists', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/closeout-checklists')>(),
  closeoutChecklistsApi: { getRun: vi.fn(), updateRunItem: vi.fn() },
}));
const actor = vi.hoisted(() => ({ operations: true, viewAs: false, clientConfiguration: true, company: { id: 7, name: 'Example Client', payroll_environment: 'live' } as Record<string, unknown> }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useOptionalSelectedCompanyCapability: () => actor.clientConfiguration }));
vi.mock('@/support/grant', () => ({ get supportToken() { return actor.viewAs ? 'a'.repeat(43) : null; } }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({
  hasCapability: (capability: string) => (capability === 'payroll_operations' ? actor.operations : true),
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: actor.company }) }));

const item = (overrides: Partial<RunChecklistItem> = {}): RunChecklistItem => ({
  id: 1, item_key: 'confirm_eftps_deposit', label: 'Confirm EFTPS deposit', category: 'tax_remittance', status: 'pending', assignee: null,
  due_on: '2026-12-12', proof_required: true, proof_notes: null, completed_at: null, completed_by_id: null, completed_by_name: null,
  auto_check_signal: 'eftps_recorded', editable: true, signal_status: 'not_met',
  signal_hint: 'No EFTPS payment to the United States Treasury is recorded for this pay run yet.', ...overrides,
});
const run = (items: RunChecklistItem[], editable = true): RunChecklist => ({ pay_period_id: 55, editable, items });

function open(voided = false) {
  return render(<MemoryRouter><PayRunCloseoutChecklist companyId={7} payPeriodId={55} voided={voided} /></MemoryRouter>);
}

beforeEach(() => {
  vi.resetAllMocks();
  Object.assign(actor, { operations: true, viewAs: false, clientConfiguration: true, company: { id: 7, name: 'Example Client', payroll_environment: 'live' } });
});
afterEach(cleanup);

// Typing-heavy journeys; leave room on a busy CI runner.
describe('Pay-run close-out checklist', { timeout: 15_000 }, () => {
  it('requires proof notes to complete a proof item, then reopens it', async () => {
    const pending = item();
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([pending, item({ id: 2, item_key: 'company_401k', label: '401(k) remittance', proof_required: false, auto_check_signal: 'none', signal_status: 'not_applicable', signal_hint: null, due_on: null })]));
    vi.mocked(closeoutChecklistsApi.updateRunItem)
      .mockResolvedValueOnce({ item: { ...pending, status: 'completed', proof_notes: 'EFTPS 27012345', completed_by_name: 'Example Operator', completed_at: '2026-12-08T00:30:00Z' } })
      .mockResolvedValueOnce({ item: { ...pending, status: 'pending', proof_notes: 'EFTPS 27012345' } });
    open();
    const user = userEvent.setup();
    expect(await screen.findByText('0 of 2 done')).toBeTruthy();
    const eftps = screen.getByRole('listitem', { name: 'Confirm EFTPS deposit' });
    expect(within(eftps).getByText(/No EFTPS payment to the United States Treasury is recorded/)).toBeTruthy();
    expect(within(eftps).getByText('Proof required')).toBeTruthy();
    await user.click(within(eftps).getByRole('button', { name: 'Mark Confirm EFTPS deposit done' }));
    const confirm = within(eftps).getByRole('button', { name: 'Confirm done' });
    expect(confirm).toHaveProperty('disabled', true);
    await user.type(within(eftps).getByLabelText('Proof notes (required)'), 'EFTPS 27012345');
    await user.click(confirm);
    expect(closeoutChecklistsApi.updateRunItem).toHaveBeenCalledWith(7, 55, 1, { status: 'completed', proof_notes: 'EFTPS 27012345' });
    expect(await screen.findByText('1 of 2 done')).toBeTruthy();
    expect(within(eftps).getByText(/Done by Example Operator/)).toBeTruthy();
    expect(within(eftps).getByText('EFTPS 27012345')).toBeTruthy();

    await user.click(within(eftps).getByRole('button', { name: 'Reopen Confirm EFTPS deposit' }));
    expect(closeoutChecklistsApi.updateRunItem).toHaveBeenLastCalledWith(7, 55, 1, { status: 'pending' });
    expect(await screen.findByText('0 of 2 done')).toBeTruthy();
  });

  it('completes an item without proof notes when proof is optional and shows a met status hint', async () => {
    const met = item({ proof_required: false, signal_status: 'met', signal_hint: 'An EFTPS payment to the United States Treasury is recorded for this pay run.' });
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([met]));
    vi.mocked(closeoutChecklistsApi.updateRunItem).mockResolvedValue({ item: { ...met, status: 'completed' } });
    open();
    const user = userEvent.setup();
    const row = await screen.findByRole('listitem', { name: 'Confirm EFTPS deposit' });
    expect(within(row).getByText(/An EFTPS payment .* is recorded/)).toBeTruthy();
    await user.click(within(row).getByRole('button', { name: 'Mark Confirm EFTPS deposit done' }));
    await user.click(within(row).getByRole('button', { name: 'Confirm done' }));
    expect(closeoutChecklistsApi.updateRunItem).toHaveBeenCalledWith(7, 55, 1, { status: 'completed', proof_notes: null });
  });

  it('shows a voided run’s cancelled and completed items read only, in plain English', async () => {
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([
      item({ status: 'cancelled', editable: false }),
      item({ id: 2, label: '401(k) remittance', status: 'completed', editable: false, completed_by_name: 'Example Operator', proof_notes: 'Sent' }),
    ], false));
    open(true);
    expect(await screen.findByText(/This pay run was voided, so its checklist is read only/)).toBeTruthy();
    expect(screen.getByText('1 of 1 done · 1 cancelled')).toBeTruthy();
    expect(screen.getByText(/Cancelled when the pay run was voided or reopened/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Mark|Reopen/ })).toBeNull();
  });

  it('explains a reopened run, and read-only access for staff without payroll operations', async () => {
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([item({ status: 'cancelled', editable: false })], false));
    open();
    expect(await screen.findByText(/This pay run was reopened, so items that were still open were cancelled/)).toBeTruthy();
    cleanup();
    actor.operations = false;
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([item()]));
    open();
    expect(await screen.findByText(/Checking items off needs Payroll operations access/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Mark/ })).toBeNull();
  });

  it('reports a refusal as an error toast and keeps the item open', async () => {
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([item({ proof_required: false })]));
    vi.mocked(closeoutChecklistsApi.updateRunItem).mockRejectedValue(new ApiError('This pay run was voided, so its checklist is read-only.', 422));
    open();
    const user = userEvent.setup();
    const row = await screen.findByRole('listitem', { name: 'Confirm EFTPS deposit' });
    await user.click(within(row).getByRole('button', { name: 'Mark Confirm EFTPS deposit done' }));
    await user.click(within(row).getByRole('button', { name: 'Confirm done' }));
    expect((await screen.findByRole('alert')).textContent).toContain('This pay run was voided, so its checklist is read-only. Nothing was saved.');
    expect(within(row).getByText('Open')).toBeTruthy();
  });

  it('explains a read-only test workspace and links the client checklist only with this client’s grant', async () => {
    actor.company = { id: 7, name: 'Example Practice', test_workspace: true, test_workspace_expired: true };
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([item()]));
    open();
    expect(await screen.findByText('This test workspace has expired. You can review its records; changes are unavailable.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Mark/ })).toBeNull();
    expect(screen.getByRole('link', { name: 'Change this client’s checklist' })).toBeTruthy();
    cleanup();
    actor.clientConfiguration = false;
    open();
    await screen.findByText(/test workspace has expired/);
    expect(screen.queryByRole('link', { name: 'Change this client’s checklist' })).toBeNull();
  });

  it('treats an unexpected response shape as no checklist instead of crashing the pay run', async () => {
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue({ data: [], meta: { total_pages: 1 } } as never);
    const { container } = open();
    await vi.waitFor(() => expect(closeoutChecklistsApi.getRun).toHaveBeenCalled());
    await new Promise((done) => setTimeout(done, 0));
    expect(container.textContent).toBe('');
  });

  it('shows nothing when the checklist isn’t available to this login or run', async () => {
    vi.mocked(closeoutChecklistsApi.getRun).mockRejectedValue(new ApiError('Not found', 404));
    const { container } = open();
    await vi.waitFor(() => expect(closeoutChecklistsApi.getRun).toHaveBeenCalled());
    await new Promise((done) => setTimeout(done, 0));
    expect(container.textContent).toBe('');
  });

  it('keeps a rendering failure inside the checklist card', async () => {
    const error = vi.spyOn(console, 'error').mockImplementation(() => undefined);
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([item({ category: null as unknown as string })]));
    open();
    expect((await screen.findByRole('alert')).textContent).toContain('The close-out checklist couldn’t be shown.');
    error.mockRestore();
  });

  it('asks to check rather than saying nothing was saved when the outcome is unknown', async () => {
    for (const status of [0, 500]) {
      vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([item({ proof_required: false })]));
      vi.mocked(closeoutChecklistsApi.updateRunItem).mockRejectedValueOnce(new ApiError('Failed to fetch', status));
      open();
      const user = userEvent.setup();
      const row = await screen.findByRole('listitem', { name: 'Confirm EFTPS deposit' });
      await user.click(within(row).getByRole('button', { name: 'Mark Confirm EFTPS deposit done' }));
      await user.click(within(row).getByRole('button', { name: 'Confirm done' }));
      expect((await screen.findByRole('alert')).textContent).toContain('Payroll couldn’t confirm whether this saved. Reload the pay run to check before trying again.');
      cleanup();
    }
  });

  it('renders nothing for a run without custom items', async () => {
    vi.mocked(closeoutChecklistsApi.getRun).mockResolvedValue(run([]));
    const { container } = open();
    await vi.waitFor(() => expect(closeoutChecklistsApi.getRun).toHaveBeenCalled());
    expect(container.textContent).toBe('');
  });
});
