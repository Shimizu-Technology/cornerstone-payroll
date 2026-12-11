// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxWorkflowStage } from '@/services/tax-practice';
import { TaxWorkflowStages } from './TaxWorkflowStages';

const mocks = vi.hoisted(() => ({
  api: {
    listWorkflowStages: vi.fn(), createWorkflowStage: vi.fn(), updateWorkflowStage: vi.fn(), activateWorkflowStage: vi.fn(),
    deactivateWorkflowStage: vi.fn(), seedDefaultWorkflowStages: vi.fn(), reorderWorkflowStages: vi.fn(),
  },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4 };

const stage = (overrides: Partial<TaxWorkflowStage>): TaxWorkflowStage => ({
  id: 1, name: 'In Preparation', slug: 'in_preparation', description: null, color: '#3B82F6', position: 0, notify_client: false,
  is_active: true, requires_signature_before_entry: false, requests_signature_on_entry: false, is_terminal: false,
  portal_action_kind: 'none', platform_default_key: 'in_preparation', ...overrides,
});
const filing = stage({ id: 2, name: 'Filing', slug: 'filing', position: 10, requires_signature_before_entry: true, platform_default_key: 'filing' });

function renderStages(role: 'admin' | 'employee') {
  return render(
    <MemoryRouter>
      <TaxPracticeContextProvider value={{ ...context, tax_role: role }}>
        <TaxWorkflowStages />
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  mocks.api.listWorkflowStages.mockResolvedValue([stage({}), filing]);
});
afterEach(cleanup);

describe('Workflow stage settings', () => {
  it('shows Tax staff how stages work, read-only, and sends no change', async () => {
    renderStages('employee');
    expect(await screen.findByText('Filing')).toBeTruthy();
    expect(screen.getByText('Signature needed first')).toBeTruthy();
    expect(screen.getByText(/Only Tax admins can add, change, reorder or turn off stages/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Add a stage/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Edit Filing/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Turn off/ })).toBeNull();
    expect(mocks.api.updateWorkflowStage).not.toHaveBeenCalled();
  });

  it('hides the internal code field and auto-generates a code when adding a stage while keeping signature rules on edit', async () => {
    mocks.api.createWorkflowStage.mockResolvedValue(stage({ id: 9, name: 'Waiting on Client', slug: 'waiting_on_client', position: 20 }));
    mocks.api.updateWorkflowStage.mockResolvedValue({ ...filing, name: 'Ready to File' });
    renderStages('admin');

    await userEvent.click(await screen.findByRole('button', { name: /Add a stage/ }));
    const addDialog = screen.getByRole('dialog', { name: 'Add a stage' });
    expect(within(addDialog).queryByLabelText(/Code/)).toBeNull();
    await userEvent.type(within(addDialog).getByLabelText('Stage name'), 'Waiting on Client');
    await userEvent.click(within(addDialog).getByRole('button', { name: 'Add stage' }));
    await waitFor(() => expect(mocks.api.createWorkflowStage).toHaveBeenCalledWith(expect.objectContaining({
      name: 'Waiting on Client', slug: 'waiting_on_client',
    })));

    await userEvent.click(screen.getByRole('button', { name: 'Edit Filing' }));
    const dialog = screen.getByRole('dialog', { name: 'Edit Filing' });
    expect(within(dialog).queryByLabelText(/Code/)).toBeNull();
    const nameInput = within(dialog).getByLabelText('Stage name');
    await userEvent.clear(nameInput);
    await userEvent.type(nameInput, 'Ready to File');
    expect((within(dialog).getByRole('checkbox', { name: /Needs the taxpayer’s signature before a return can enter/ }) as HTMLInputElement).checked).toBe(true);
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save stage' }));
    await waitFor(() => expect(mocks.api.updateWorkflowStage).toHaveBeenCalledWith(2, expect.objectContaining({
      name: 'Ready to File', requires_signature_before_entry: true,
    })));
    expect(mocks.api.updateWorkflowStage.mock.calls[0][1]).not.toHaveProperty('slug');
    expect(await screen.findByText('Ready to File was saved.')).toBeTruthy();
  });

  it('explains a duplicate stage name plainly without slug jargon', async () => {
    mocks.api.createWorkflowStage.mockRejectedValue(new ApiError('Validation failed', 422, undefined, {
      code: 'workflow_stage_invalid',
      errors: ['Slug has already been taken'],
    }));
    renderStages('admin');
    await userEvent.click(await screen.findByRole('button', { name: /Add a stage/ }));
    const dialog = screen.getByRole('dialog', { name: 'Add a stage' });
    await userEvent.type(within(dialog).getByLabelText('Stage name'), 'In Preparation');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Add stage' }));
    expect(await within(dialog).findByText('A stage with that name already exists. Choose another name. Nothing was changed.')).toBeTruthy();
    expect(dialog.textContent).not.toMatch(/\bslug\b/i);
  });

  it('explains plainly when the signature rule can’t be turned on yet', async () => {
    mocks.api.updateWorkflowStage.mockRejectedValue(new ApiError('Returns in this stage still need a signed or waived signature', 422, undefined, { code: 'stage_has_unsigned_returns' }));
    renderStages('admin');
    await userEvent.click(await screen.findByRole('button', { name: 'Edit In Preparation' }));
    const dialog = screen.getByRole('dialog', { name: 'Edit In Preparation' });
    await userEvent.click(within(dialog).getByRole('checkbox', { name: /Needs the taxpayer’s signature before a return can enter/ }));
    await userEvent.click(within(dialog).getByRole('button', { name: 'Save stage' }));
    expect(await within(dialog).findByText(/Some returns already in this stage don’t have a signed or waived signature yet/)).toBeTruthy();
  });

  it('warns before an admin drops the signature rule', async () => {
    renderStages('admin');
    await userEvent.click(await screen.findByRole('button', { name: 'Edit Filing' }));
    const dialog = screen.getByRole('dialog', { name: 'Edit Filing' });
    await userEvent.click(within(dialog).getByRole('checkbox', { name: /Needs the taxpayer’s signature before a return can enter/ }));
    expect(within(dialog).getByText(/returns could reach this stage before the taxpayer signs/)).toBeTruthy();
  });

  it('reorders with every stage listed once, and turns a stage off', async () => {
    mocks.api.reorderWorkflowStages.mockResolvedValue([filing, stage({ position: 10 })]);
    mocks.api.deactivateWorkflowStage.mockResolvedValue({ ...filing, is_active: false });
    renderStages('admin');
    await userEvent.click(await screen.findByRole('button', { name: 'Move Filing up' }));
    expect(mocks.api.reorderWorkflowStages).toHaveBeenCalledWith([2, 1]);
    expect(await screen.findByText('Filing moved up.')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Turn off Filing' }));
    expect(await screen.findByText(/Filing is turned off. Returns already in it stay there/)).toBeTruthy();
    expect(screen.getByText('Turned off')).toBeTruthy();
  });

  it('offers the standard stages to an empty practice', async () => {
    mocks.api.listWorkflowStages.mockResolvedValue([]);
    mocks.api.seedDefaultWorkflowStages.mockResolvedValue({ seeded_count: 2, workflow_stages: [stage({}), filing] });
    renderStages('admin');
    await userEvent.click(await screen.findByRole('button', { name: /Add the standard stages/ }));
    expect(await screen.findByText('Added 2 standard stages.')).toBeTruthy();
    expect(screen.getByText('Filing')).toBeTruthy();
  });
});
