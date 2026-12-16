// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { OperationCycle, OperationTask, OperationTemplate } from '@/services/tax-practice-work';
import { TaxOperations } from './TaxOperations';

const mocks = vi.hoisted(() => ({
  api: {
    listOperationTasks: vi.fn(), listOperationCycles: vi.fn(), getOperationCycle: vi.fn(), listOperationTemplates: vi.fn(),
    getOperationTemplate: vi.fn(), listOperationAssignments: vi.fn(), generateOperationCycle: vi.fn(), completeOperationTask: vi.fn(),
    reopenOperationTask: vi.fn(), updateOperationTask: vi.fn(), createOperationTemplate: vi.fn(),
  },
  authUser: { role: 'org_admin' as string },
}));
vi.mock('@/services/tax-practice-work', () => ({ taxWorkApi: mocks.api }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: { listClients: vi.fn() } }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ user: mocks.authUser }) }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4 };

const task = (overrides: Partial<OperationTask>): OperationTask => ({
  id: 1, practice_operation_cycle_id: 21, practice_operation_template_task_id: 1, title: 'Reconcile bank accounts', description: null,
  position: 0, dependency_task_ids: [], due_on: '2026-12-10', assigned_to_id: 3, status: 'not_started', started_at: null, completed_at: null,
  completed_by_id: null, evidence_required: false, evidence_note: null, proof_url: null, notes: null, linked_time_entry_id: null,
  legacy_time_entry_id: null, legacy_readonly: false, ...overrides,
});

const cycle = (overrides: Partial<OperationCycle>): OperationCycle => ({
  id: 21, tax_client_id: 12, tax_client_name: 'Example Trading LLC', practice_operation_template_id: 5, practice_client_operation_assignment_id: 8,
  category: 'bookkeeping', cycle_label: 'December 2026 close', period_start: '2026-12-01', period_end: '2026-12-31', period_key: '2026-12',
  due_on: '2027-01-10', status: 'active', generation_mode: 'manual', generated_at: null, generated_by_id: 3, legacy_readonly: false, ...overrides,
});

const template: OperationTemplate = {
  id: 5, name: 'Monthly GRT and bookkeeping', description: null, category: 'bookkeeping', recurrence_type: 'monthly', recurrence_interval: null,
  auto_generate: false, is_active: true, legacy_readonly: false, created_by_id: 3, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
};

function renderPage(path: string, role: 'admin' | 'employee' = 'employee') {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={{ ...context, tax_role: role }}>
        <TaxOperations />
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

const page = <T,>(items: T[]) => ({ items, page: 1, perPage: 50, total: items.length });

beforeEach(() => {
  vi.resetAllMocks();
  mocks.authUser.role = 'org_admin';
  mocks.api.listOperationTasks.mockResolvedValue(page([task({})]));
  mocks.api.listOperationCycles.mockResolvedValue(page([cycle({})]));
  mocks.api.listOperationTemplates.mockResolvedValue({ operation_templates: [template], active_categories: ['bookkeeping'], recurrences: ['monthly'] });
  mocks.api.listOperationAssignments.mockResolvedValue(page([]));
});
afterEach(cleanup);

describe('Operations Boards', () => {
  it('says plainly that Operations Boards aren’t available yet when the server doesn’t have them', async () => {
    mocks.api.listOperationTasks.mockRejectedValue(new ApiError('Not Found', 404, undefined, {}));
    renderPage('/tax/operations');
    expect(await screen.findByRole('heading', { name: 'Operations Boards aren’t available yet' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Checklists' })).toBeNull();
  });

  it('shows my tasks with their client and checklist, links to the Payroll Run Board, and asks for the firm’s on request', async () => {
    renderPage('/tax/operations');
    expect(screen.getByRole('heading', { name: 'Recurring work' })).toBeTruthy();
    expect(screen.getByRole('link', { name: /Open Payroll Run Board/ }).getAttribute('href')).toBe('/app/client-inbox?view=runs');
    const list = await screen.findByRole('list', { name: 'Operations tasks' });
    expect(within(list).getByText('Reconcile bank accounts')).toBeTruthy();
    expect(within(list).getByRole('link', { name: 'Example Trading LLC' })).toBeTruthy();
    expect(within(list).getByRole('link', { name: 'December 2026 close' }).getAttribute('href')).toBe('/tax/operations?view=checklists&cycle=21');
    expect(mocks.api.listOperationTasks).toHaveBeenCalledWith(expect.objectContaining({ assignee: 'me', status: 'open' }), expect.anything());
    await userEvent.click(screen.getByRole('button', { name: 'Firm tasks' }));
    await waitFor(() => expect(mocks.api.listOperationTasks).toHaveBeenLastCalledWith(expect.objectContaining({ assignee: undefined }), expect.anything()));
  });

  it('keeps a task that waits on an unfinished one from being completed, and names the earlier task', async () => {
    mocks.api.getOperationCycle.mockResolvedValue(cycle({
      tasks: [task({}), task({ id: 2, title: 'File the GRT return', dependency_task_ids: [1], position: 10 })],
    }));
    renderPage('/tax/operations?view=checklists&cycle=21');
    const list = await screen.findByRole('list', { name: 'Checklist tasks' });
    const second = within(list).getAllByRole('listitem')[1];
    expect(within(second).getByText('Waits on: Reconcile bank accounts')).toBeTruthy();
    expect(within(second).getByText('Finish Reconcile bank accounts first; then this task can be completed.')).toBeTruthy();
    expect((within(second).getByRole('option', { name: 'Done (finish earlier steps first)' }) as HTMLOptionElement).disabled).toBe(true);
    expect(within(second).queryByRole('button', { name: 'Complete' })).toBeNull();
  });

  it('asks for proof before completing a task that needs it, then completes it', async () => {
    const proofTask = task({ evidence_required: true });
    mocks.api.getOperationCycle.mockResolvedValue(cycle({ tasks: [proofTask] }));
    mocks.api.completeOperationTask.mockResolvedValue({
      operation_task: { ...proofTask, status: 'done', evidence_note: 'Statement reconciled' }, cycle_status: 'completed',
    });
    renderPage('/tax/operations?view=checklists&cycle=21');
    await userEvent.selectOptions(await screen.findByLabelText('Status of Reconcile bank accounts'), 'done');
    const dialog = screen.getByRole('dialog', { name: 'Complete Reconcile bank accounts' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Mark complete' }));
    expect(within(dialog).getByText('Add a note about the proof, or a link to it.')).toBeTruthy();
    expect(mocks.api.completeOperationTask).not.toHaveBeenCalled();
    await userEvent.type(within(dialog).getByLabelText('Link to the proof (optional)'), 'http://example.test/proof');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Mark complete' }));
    expect(within(dialog).getByText('The proof link must start with https:// and have no spaces.')).toBeTruthy();
    await userEvent.type(within(dialog).getByLabelText('Proof note'), 'Statement reconciled');
    await userEvent.clear(within(dialog).getByLabelText('Link to the proof (optional)'));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Mark complete' }));
    await waitFor(() => expect(mocks.api.completeOperationTask).toHaveBeenCalledWith(1, { evidence_note: 'Statement reconciled', proof_url: null }));
    expect(await screen.findByText('Proof: Statement reconciled')).toBeTruthy();
    expect(screen.getByText('Complete')).toBeTruthy();
  });

  it('shows migrated payroll history read-only with its time-entry links and no actions', async () => {
    mocks.api.getOperationCycle.mockResolvedValue(cycle({
      category: 'payroll', legacy_readonly: true, generation_mode: 'legacy_import', status: 'completed',
      tasks: [task({ legacy_readonly: true, status: 'done', linked_time_entry_id: 4401, legacy_time_entry_id: 'L-77' })],
    }));
    renderPage('/tax/operations?view=checklists&cycle=21');
    expect(await screen.findByText(/moved from the old system and stays read-only/)).toBeTruthy();
    expect(screen.getByText(/Payroll runs now live on the Payroll Run Board/)).toBeTruthy();
    expect(screen.getByText('Time entry #4401 · old system entry L-77')).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Complete|Reopen/ })).toBeNull();
    expect(screen.queryByRole('combobox', { name: /Status of/ })).toBeNull();
  });

  it('explains that payroll checklists can’t be generated here', async () => {
    mocks.api.listOperationAssignments.mockResolvedValue(page([{
      id: 8, tax_client_id: 12, tax_client_name: 'Example Trading LLC', practice_operation_template_id: 5, cadence_type: null, cadence_interval: null,
      cadence_anchor: null, excluded_template_task_ids: [], active_from: '2026-12-01', active_until: null, is_active: true, auto_generate: false,
      legacy_readonly: false, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
    }]));
    mocks.api.generateOperationCycle.mockRejectedValue(new ApiError('Refused', 422, undefined, { code: 'payroll_category_refused' }));
    renderPage('/tax/operations?view=assignments', 'admin');
    await userEvent.click(await screen.findByRole('button', { name: 'Generate' }));
    expect(await screen.findByText(/Payroll runs stay on the Payroll Run Board, so a payroll checklist can’t be created, assigned or generated here/)).toBeTruthy();
  });

  it('shows a missing checklist or template as not found, with the way back, instead of closing Operations', async () => {
    mocks.api.getOperationCycle.mockRejectedValue(new ApiError('Not Found', 404, undefined, {}));
    renderPage('/tax/operations?view=checklists&cycle=999');
    expect(await screen.findByRole('heading', { name: 'Checklist not found' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Operations Boards aren’t available yet' })).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'All checklists' }));
    expect((await screen.findAllByText('December 2026 close')).length).toBeGreaterThan(0);
    cleanup();

    mocks.api.getOperationTemplate.mockRejectedValue(new ApiError('Not Found', 404, undefined, {}));
    renderPage('/tax/operations?view=templates&template=777', 'admin');
    expect(await screen.findByRole('heading', { name: 'Template not found' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Operations Boards aren’t available yet' })).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: 'All templates' }));
    expect(await screen.findByText('Monthly GRT and bookkeeping')).toBeTruthy();
  });

  it('treats a checklist or template id that isn’t a positive whole number as not found, without asking the server', async () => {
    renderPage('/tax/operations?view=checklists&cycle=1.5');
    expect(await screen.findByRole('heading', { name: 'Checklist not found' })).toBeTruthy();
    cleanup();
    renderPage('/tax/operations?view=templates&template=-4', 'admin');
    expect(await screen.findByRole('heading', { name: 'Template not found' })).toBeTruthy();
    expect(mocks.api.getOperationCycle).not.toHaveBeenCalled();
    expect(mocks.api.getOperationTemplate).not.toHaveBeenCalled();
  });

  it('reaches client assignments past the first page with Load more', async () => {
    const assignment = (id: number) => ({
      id, tax_client_id: 100 + id, tax_client_name: `Example Client ${id}`, practice_operation_template_id: 5, cadence_type: null, cadence_interval: null,
      cadence_anchor: null, excluded_template_task_ids: [], active_from: '2026-12-01', active_until: null, is_active: true, auto_generate: false,
      legacy_readonly: false, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
    });
    mocks.api.listOperationAssignments
      .mockResolvedValueOnce({ items: [assignment(1), assignment(2)], page: 1, perPage: 200, total: 3 })
      .mockResolvedValueOnce({ items: [assignment(3)], page: 2, perPage: 200, total: 3 });
    renderPage('/tax/operations?view=assignments', 'admin');
    expect(await screen.findByText('Showing 2 of 3 assignments.')).toBeTruthy();
    expect(mocks.api.listOperationAssignments).toHaveBeenCalledWith(expect.objectContaining({ page: 1, per_page: 200 }), expect.anything());
    await userEvent.click(screen.getByRole('button', { name: 'Load more' }));
    expect(await screen.findByRole('link', { name: 'Example Client 3' })).toBeTruthy();
    expect(mocks.api.listOperationAssignments).toHaveBeenLastCalledWith(expect.objectContaining({ page: 2, per_page: 200 }), expect.anything());
    expect(screen.queryByRole('button', { name: 'Load more' })).toBeNull();
    expect(screen.getAllByRole('link', { name: /Example Client \d/ })).toHaveLength(3);
  });

  it('opens only an https proof link, and forgets a refused completion once the dialog is cancelled', async () => {
    const proofTask = task({ id: 2, evidence_required: true });
    mocks.api.getOperationCycle.mockResolvedValue(cycle({ tasks: [
      task({ status: 'done', proof_url: 'javascript:alert(1)' }), proofTask,
    ] }));
    renderPage('/tax/operations?view=checklists&cycle=21');
    expect(await screen.findByText('Proof link (not opened, it isn’t https): javascript:alert(1)')).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Open proof link' })).toBeNull();

    await userEvent.selectOptions(screen.getByLabelText('Status of Reconcile bank accounts'), 'done');
    let dialog = screen.getByRole('dialog', { name: 'Complete Reconcile bank accounts' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Mark complete' }));
    expect(within(dialog).getByText('Add a note about the proof, or a link to it.')).toBeTruthy();
    await userEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    await userEvent.selectOptions(screen.getByLabelText('Status of Reconcile bank accounts'), 'done');
    dialog = screen.getByRole('dialog', { name: 'Complete Reconcile bank accounts' });
    expect(within(dialog).queryByText('Add a note about the proof, or a link to it.')).toBeNull();
  });

  it('shows Tax employees only Tasks and Checklists, never the admin Templates or Client assignments', async () => {
    renderPage('/tax/operations?view=templates');
    expect(await screen.findByRole('list', { name: 'Operations tasks' })).toBeTruthy();
    const views = screen.getByRole('group', { name: 'Recurring work views' });
    expect(within(views).getByRole('button', { name: 'Tasks' })).toBeTruthy();
    expect(within(views).getByRole('button', { name: 'Checklists' })).toBeTruthy();
    expect(within(views).queryByRole('button', { name: 'Templates' })).toBeNull();
    expect(within(views).queryByRole('button', { name: 'Client assignments' })).toBeNull();
    expect(mocks.api.listOperationTemplates).not.toHaveBeenCalled();
  });

  it('shows Tax admins the Templates and Client assignments views', async () => {
    renderPage('/tax/operations?view=templates', 'admin');
    expect(await screen.findByText('Monthly GRT and bookkeeping')).toBeTruthy();
    const views = screen.getByRole('group', { name: 'Recurring work views' });
    expect(within(views).getByRole('button', { name: 'Client assignments' })).toBeTruthy();
  });

  it('tells tax_only staff where payroll runs live instead of a link they can’t open', async () => {
    mocks.authUser.role = 'tax_only';
    renderPage('/tax/operations');
    await screen.findByRole('list', { name: 'Operations tasks' });
    expect(screen.queryByRole('link', { name: /Open Payroll Run Board/ })).toBeNull();
    expect(screen.getByRole('note').textContent).toContain('Payroll runs are managed in Cornerstone Payroll by your payroll admin');
  });
});
