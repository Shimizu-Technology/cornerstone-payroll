// @vitest-environment jsdom

import { act, cleanup, fireEvent, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { NonEmployeeCheck } from '@/types';
import { NonEmployeeChecksPanel } from './NonEmployeeChecksPanel';
import { currentFilePurpose } from '@/lib/file-purpose';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { MemoryRouter } from 'react-router';
import type { ReactNode } from 'react';
function Providers({ children }: { children: ReactNode }) {
  return <MemoryRouter><FeedbackProvider>{children}</FeedbackProvider></MemoryRouter>;
}
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: Providers, ...options });

const api = vi.hoisted(() => ({
  list: vi.fn(), create: vi.fn(), voidCheck: vi.fn(), delete: vi.fn(), nextCheckNumber: vi.fn(),
  updateCheckNumbers: vi.fn(), generateFitCheck: vi.fn(), company: vi.fn(), checkPdf: vi.fn(),
}));
vi.mock('@/services/api', () => ({
  nonEmployeeChecksApi: { list: api.list, create: api.create, voidCheck: api.voidCheck, delete: api.delete, nextCheckNumber: api.nextCheckNumber, checkPdf: api.checkPdf },
  checksApi: { updateCheckNumbers: api.updateCheckNumbers },
  payPeriodsApi: { generateFitCheck: api.generateFitCheck },
  companiesApi: { get: api.company },
}));
vi.mock('./NonEmployeeCheckEditModal', () => ({ NonEmployeeCheckEditModal: () => null }));
vi.mock('./NonEmployeeCheckHistory', () => ({ NonEmployeeCheckHistory: () => null }));
vi.mock('@/components/form500/Form500EditorModal', () => ({ Form500EditorModal: () => null }));
vi.mock('@/components/documents/PdfPreview', () => ({ PdfPreview: () => null }));

const check: NonEmployeeCheck = {
  id: 42, pay_period_id: 8, company_id: 1, payable_to: 'Synthetic vendor', amount: 100,
  check_type: 'vendor', check_number: '8101', payment_period_type: 'pay_period', payment_method: 'check',
  line_items: [], print_count: 0, voided: false, check_status: 'unprinted',
  created_at: '2026-10-15T00:00:00Z', updated_at: '2026-10-15T00:00:00Z', version: '2026-10-15T00:00:00.000000Z',
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: Error) => void;
  const promise = new Promise<T>((success, failure) => { resolve = success; reject = failure; });
  return { promise, resolve, reject };
}

const mutations = [
  {
    name: 'create', api: api.create,
    perform: () => {
      fireEvent.click(screen.getByRole('button', { name: 'Add a check' }));
      fireEvent.change(screen.getByPlaceholderText('Payable To *'), { target: { value: 'New synthetic vendor' } });
      fireEvent.change(screen.getByPlaceholderText('Amount *'), { target: { value: '25' } });
      fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    },
  },
  {
    name: 'void', api: api.voidCheck,
    perform: () => {
      fireEvent.click(screen.getByRole('button', { name: 'Void' }));
      fireEvent.change(screen.getByPlaceholderText('Reason...'), { target: { value: 'Synthetic replacement' } });
      fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));
    },
  },
  {
    name: 'delete', api: api.delete,
    perform: () => {
      fireEvent.click(screen.getByRole('button', { name: 'Delete' }));
      fireEvent.click(screen.getByRole('button', { name: 'Delete check' }));
    },
  },
  {
    name: 'check-number update', api: api.updateCheckNumbers,
    perform: () => {
      fireEvent.change(screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '8102' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
    },
  },
  {
    name: 'FIT generation', api: api.generateFitCheck,
    perform: () => { fireEvent.click(screen.getByRole('button', { name: 'Make income tax check' })); },
  },
];

async function renderChecks(loaded: NonEmployeeCheck[] = [check]) {
  const onChecksLoaded = vi.fn();
  const onChecksChanged = vi.fn();
  const view = render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed"
    onChecksLoaded={onChecksLoaded} onChecksChanged={onChecksChanged} />);
  await screen.findByText('Synthetic vendor');
  await waitFor(() => expect(onChecksLoaded).toHaveBeenLastCalledWith(loaded));
  onChecksLoaded.mockClear();
  return { ...view, onChecksLoaded, onChecksChanged };
}

describe('NonEmployeeChecksPanel saved mutation invalidation', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    api.list.mockResolvedValue({ non_employee_checks: [check] });
    api.company.mockResolvedValue({ company: { id: 1, name: 'Synthetic company' } });
    for (const mutation of mutations) mutation.api.mockResolvedValue({});
    vi.stubGlobal('confirm', vi.fn(() => true));
  });
  afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

  it.each(mutations)('invalidates after $name succeeds, even while its list reload fails, and recovers without replaying the mutation', async mutation => {
    const { onChecksLoaded, onChecksChanged } = await renderChecks();
    const reload = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    api.list.mockReturnValueOnce(reload.promise);
    mutation.perform();
    await waitFor(() => expect(onChecksChanged).toHaveBeenCalledOnce());
    expect(mutation.api).toHaveBeenCalledOnce();
    expect(api.list).toHaveBeenCalledTimes(2);
    expect(onChecksLoaded).not.toHaveBeenCalled();
    await act(async () => reload.reject(new Error('Synthetic list outage')));
    expect((await screen.findByRole('alert')).textContent).toContain('Saved changes are retained');
    expect(screen.queryByText('Synthetic vendor')).toBeNull();
    expect(screen.queryByText('No non-employee checks for this pay period.')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Save check numbers' })).toBeNull();
    expect((screen.getByRole('button', { name: 'Add a check' }) as HTMLButtonElement).disabled).toBe(true);
    expect(onChecksLoaded).not.toHaveBeenCalled();
    expect(onChecksChanged).toHaveBeenCalledOnce();

    const recovered = { ...check, payable_to: 'Current saved vendor', check_number: '8102' };
    api.list.mockResolvedValueOnce({ non_employee_checks: [recovered] });
    fireEvent.click(screen.getByRole('button', { name: 'Reload checks' }));
    expect(await screen.findByText('Current saved vendor')).toBeTruthy();
    await waitFor(() => expect(onChecksLoaded).toHaveBeenLastCalledWith([recovered]));
    expect(screen.queryByRole('alert')).toBeNull();
    expect((screen.getByRole('button', { name: 'Add a check' }) as HTMLButtonElement).disabled).toBe(false);
    expect(mutation.api).toHaveBeenCalledOnce();
    expect(onChecksChanged).toHaveBeenCalledOnce();
  });

  it.each(mutations)('does not report a saved change when $name is rejected', async mutation => {
    const { onChecksLoaded, onChecksChanged } = await renderChecks();
    mutation.api.mockRejectedValueOnce(new Error('Mutation rejected'));
    mutation.perform();
    await waitFor(() => expect(mutation.api).toHaveBeenCalledOnce());
    expect(onChecksChanged).not.toHaveBeenCalled();
    expect(onChecksLoaded).not.toHaveBeenCalled();
    expect(api.list).toHaveBeenCalledOnce();
    expect(screen.getByText('Synthetic vendor')).toBeTruthy();
  });

  it('shows the no-check-needed response and removes the FIT action', async () => {
    api.generateFitCheck.mockResolvedValue({ message: 'No check needed.' });
    await renderChecks();
    fireEvent.click(screen.getByRole('button', { name: 'Make income tax check' }));
    expect(await screen.findByText('No check needed.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Make income tax check' })).toBeNull();
  });

  it('never offers numbering, Preview, Print or Fill in FIT number for an electronic payment', async () => {
    const eftps = {
      ...check, id: 77, check_type: 'tax_deposit',
      auto_generated_type: 'fit_deposit', payment_method: 'eftps', check_number: null,
    } as NonEmployeeCheck;
    api.list.mockResolvedValue({ non_employee_checks: [eftps] });
    await renderChecks([eftps]);
    expect(await screen.findByText('EFTPS · no check number')).toBeTruthy();
    expect(screen.queryByRole('textbox', { name: 'Check number for Synthetic vendor' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Preview' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Print' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Fill in FIT number' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Make income tax check' })).toBeNull();
  });

  it('lets paper check numbers save when an older electronic payment has a stored non-numeric number', async () => {
    const legacyAch = { ...check, id: 78, payable_to: 'Synthetic ACH vendor', payment_method: 'ach', check_number: 'EFT-1001' } as NonEmployeeCheck;
    api.list.mockResolvedValue({ non_employee_checks: [check, legacyAch] });
    await renderChecks([check, legacyAch]);
    fireEvent.change(screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '8105' } });
    expect(screen.getByText('1 unsaved check-number change')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Save check numbers' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('requires a payment release reason and clears the error and fields on Cancel', async () => {
    api.list.mockResolvedValue({ non_employee_checks: [
      { ...check, payment_method: 'ach', remittance_settlement_id: 13, check_number: null },
    ] });
    api.voidCheck.mockRejectedValue(new Error('Synthetic void error'));
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Void payment record' }));
    const confirm = screen.getByRole('button', { name: 'Confirm' }) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);
    fireEvent.change(screen.getByPlaceholderText('Reason...'), { target: { value: 'Incorrect allocation' } });
    fireEvent.change(screen.getByLabelText('What happened to the money?'), { target: { value: 'bookkeeping_reallocation' } });
    fireEvent.click(confirm);
    expect((await screen.findByRole('alert')).textContent).toContain('Synthetic void error');
    expect(api.voidCheck).toHaveBeenCalledWith(check.id, { reason: 'Incorrect allocation', expected_check_number: null, released_reason: 'bookkeeping_reallocation' });
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    fireEvent.click(screen.getByRole('button', { name: 'Void payment record' }));
    expect(screen.queryByRole('alert')).toBeNull();
    expect((screen.getByPlaceholderText('Reason...') as HTMLInputElement).value).toBe('');
    expect((screen.getByLabelText('What happened to the money?') as HTMLSelectElement).value).toBe('');
  });

  it('reports a failed delete instead of ignoring it, and confirms a successful one', async () => {
    await renderChecks();
    api.delete.mockRejectedValueOnce(new Error('This check is already printed.'));
    fireEvent.click(screen.getByRole('button', { name: 'Delete' }));
    fireEvent.click(screen.getByRole('button', { name: 'Delete check' }));
    expect((await screen.findByRole('alert')).textContent).toContain('This check is already printed.');
    api.delete.mockResolvedValueOnce(undefined);
    fireEvent.click(screen.getByRole('button', { name: 'Delete check' }));
    expect((await screen.findByRole('status')).textContent).toContain('Check deleted.');
  });

  it('preserves the loaded-check observer after a successful saved mutation and reload', async () => {
    const { onChecksLoaded, onChecksChanged } = await renderChecks();
    const remaining = { ...check, id: 43, payable_to: 'Remaining vendor' };
    api.list.mockResolvedValueOnce({ non_employee_checks: [remaining] });
    fireEvent.click(screen.getByRole('button', { name: 'Delete' }));
    fireEvent.click(screen.getByRole('button', { name: 'Delete check' }));
    await screen.findByText('Remaining vendor');
    expect(onChecksChanged).toHaveBeenCalledOnce();
    await waitFor(() => expect(onChecksLoaded).toHaveBeenLastCalledWith([remaining]));
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it.each(['success', 'failure'] as const)('ignores an older list %s after the current list succeeds, preserving drafts and observers', async outcome => {
    const { rerender, onChecksLoaded, onChecksChanged } = await renderChecks();
    const older = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    const current = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    api.list.mockReturnValueOnce(older.promise).mockReturnValueOnce(current.promise);
    rerender(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" refreshToken={1}
      onChecksLoaded={onChecksLoaded} onChecksChanged={onChecksChanged} />);
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
    rerender(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" refreshToken={2}
      onChecksLoaded={onChecksLoaded} onChecksChanged={onChecksChanged} />);
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(3));
    const saved = { ...check, payable_to: 'Current saved vendor' };
    await act(async () => current.resolve({ non_employee_checks: [saved] }));
    fireEvent.change(screen.getByRole('textbox', { name: 'Check number for Current saved vendor' }), { target: { value: '8200' } });
    onChecksLoaded.mockClear();
    await act(async () => {
      if (outcome === 'success') older.resolve({ non_employee_checks: [{ ...check, payable_to: 'Obsolete vendor' }] });
      else older.reject(new Error('Obsolete outage'));
    });
    expect(screen.queryByText('Obsolete vendor')).toBeNull();
    expect(screen.queryByRole('alert')).toBeNull();
    expect((screen.getByRole('textbox', { name: 'Check number for Current saved vendor' }) as HTMLInputElement).value).toBe('8200');
    expect(onChecksLoaded).not.toHaveBeenCalled();
    expect(onChecksChanged).not.toHaveBeenCalled();
  });

  it('keeps a newer failed reload unavailable when an older successful response arrives', async () => {
    const { rerender, onChecksLoaded } = await renderChecks();
    const older = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    const current = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    api.list.mockReturnValueOnce(older.promise).mockReturnValueOnce(current.promise);
    rerender(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} refreshToken={1} onChecksLoaded={onChecksLoaded} />);
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
    rerender(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} refreshToken={2} onChecksLoaded={onChecksLoaded} />);
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(3));
    await act(async () => current.reject(new Error('Current outage')));
    expect(await screen.findByRole('alert')).toBeTruthy();
    await act(async () => older.resolve({ non_employee_checks: [check] }));
    expect(screen.getByRole('alert')).toBeTruthy();
    expect(screen.queryByText('Synthetic vendor')).toBeNull();
    expect((screen.getByRole('button', { name: 'Add a check' }) as HTMLButtonElement).disabled).toBe(true);
    expect(onChecksLoaded).not.toHaveBeenCalled();
  });

  it('does not end a current load when the previous pay run responds and ignores responses after unmount', async () => {
    const older = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    const current = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    const onChecksLoaded = vi.fn();
    api.list.mockReturnValueOnce(older.promise).mockReturnValueOnce(current.promise);
    const { rerender, unmount } = render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} onChecksLoaded={onChecksLoaded} />);
    rerender(<NonEmployeeChecksPanel payPeriodId={9} companyId={1} onChecksLoaded={onChecksLoaded} />);
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
    onChecksLoaded.mockClear();
    await act(async () => older.resolve({ non_employee_checks: [check] }));
    expect(screen.getByText('Loading...')).toBeTruthy();
    expect(screen.queryByText('Synthetic vendor')).toBeNull();
    expect((screen.getByRole('button', { name: 'Add a check' }) as HTMLButtonElement).disabled).toBe(true);
    unmount();
    await act(async () => current.resolve({ non_employee_checks: [{ ...check, pay_period_id: 9 }] }));
    expect(onChecksLoaded).not.toHaveBeenCalled();
  });

  it('blocks initial Add and an open Create form during pending or failed reads, then recovers the draft with a read-only reload', async () => {
    const initial = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    api.list.mockReturnValueOnce(initial.promise);
    const view = render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} />);
    fireEvent.click(screen.getByRole('button', { name: 'Add a check' }));
    expect(screen.queryByPlaceholderText('Payable To *')).toBeNull();
    await act(async () => initial.resolve({ non_employee_checks: [check] }));
    fireEvent.click(screen.getByRole('button', { name: 'Add a check' }));
    fireEvent.change(screen.getByPlaceholderText('Payable To *'), { target: { value: 'Retained draft' } });
    fireEvent.change(screen.getByPlaceholderText('Amount *'), { target: { value: '25' } });
    const reload = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    api.list.mockReturnValueOnce(reload.promise);
    view.rerender(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} refreshToken={1} />);
    expect((screen.getByRole('button', { name: 'Create Check' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    expect(api.create).not.toHaveBeenCalled();
    await act(async () => reload.reject(new Error('Current outage')));
    expect((await screen.findByRole('alert')).textContent).toContain('Saved changes are retained');
    expect((screen.getByRole('button', { name: 'Create Check' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    expect(api.create).not.toHaveBeenCalled();
    api.list.mockResolvedValueOnce({ non_employee_checks: [check] });
    fireEvent.click(screen.getByRole('button', { name: 'Reload checks' }));
    await waitFor(() => expect((screen.getByRole('button', { name: 'Create Check' }) as HTMLButtonElement).disabled).toBe(false));
    expect((screen.getByPlaceholderText('Payable To *') as HTMLInputElement).value).toBe('Retained draft');
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledOnce());
  });

  it('blocks new payments for a voided committed payroll while retaining saved payment review', async () => {
    api.list.mockResolvedValue({ non_employee_checks: [{ ...check, voided: true, edit_count: 1 }] });
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" payPeriodVoided />);
    await screen.findByText('Synthetic vendor');

    expect(screen.getByRole('status').textContent).toContain('This payroll is voided');
    const generate = screen.getByRole('button', { name: 'Make income tax check' }) as HTMLButtonElement;
    const add = screen.getByRole('button', { name: 'Add a check' }) as HTMLButtonElement;
    expect(generate.disabled).toBe(true);
    expect(add.disabled).toBe(true);
    fireEvent.click(generate);
    fireEvent.click(add);
    expect(api.generateFitCheck).not.toHaveBeenCalled();
    expect(api.create).not.toHaveBeenCalled();
    expect(screen.queryByPlaceholderText('Payable To *')).toBeNull();
    expect((screen.getByRole('button', { name: 'Preview' }) as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(screen.getByTitle('Show edit history'));
    expect(screen.getByText('Edit History')).toBeTruthy();
  });

  it('preserves an open draft and allows Cancel when the payroll becomes voided', async () => {
    const view = await renderChecks();
    fireEvent.click(screen.getByRole('button', { name: 'Add a check' }));
    fireEvent.change(screen.getByPlaceholderText('Payable To *'), { target: { value: 'Retained draft' } });
    fireEvent.change(screen.getByPlaceholderText('Amount *'), { target: { value: '25' } });

    view.rerender(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" payPeriodVoided />);
    expect((screen.getByPlaceholderText('Payable To *') as HTMLInputElement).value).toBe('Retained draft');
    expect((screen.getByPlaceholderText('Amount *') as HTMLInputElement).value).toBe('25.00');
    const create = screen.getByRole('button', { name: 'Create Check' }) as HTMLButtonElement;
    expect(create.disabled).toBe(true);
    fireEvent.click(create);
    expect(api.create).not.toHaveBeenCalled();
    fireEvent.click(screen.getAllByRole('button', { name: 'Cancel' })[0]);
    expect(screen.queryByPlaceholderText('Payable To *')).toBeNull();
    expect((screen.getByRole('button', { name: 'Add a check' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('supports labeled keyboard entry and keeps the same payment payload after closing a draft', async () => {
    const user = userEvent.setup();
    await renderChecks();
    await user.click(screen.getByRole('button', { name: 'Add a check' }));
    await user.click(screen.getByText('Payable To *', { selector: 'label' }));
    expect(document.activeElement).toBe(screen.getByRole('textbox', { name: 'Payable To *' }));
    await user.keyboard('Synthetic labeled payee');
    await user.tab();
    expect(document.activeElement).toBe(screen.getByRole('textbox', { name: 'Amount *' }));
    await user.keyboard('25.50');
    await user.tab();
    expect(document.activeElement).toBe(screen.getByRole('combobox', { name: 'Check Type' }));
    await user.selectOptions(screen.getByRole('combobox', { name: 'Check Type' }), 'vendor');
    await user.type(screen.getByRole('textbox', { name: 'Check #' }), '8200');
    await user.type(screen.getByRole('textbox', { name: 'Memo' }), 'Labeled memo');
    await user.type(screen.getByRole('textbox', { name: 'Reference #' }), 'SYNTHETIC-LABELS');
    await user.type(screen.getByRole('textbox', { name: 'Description' }), 'Private QA draft');

    await user.click(screen.getAllByRole('button', { name: 'Cancel' })[0]);
    expect(api.create).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: 'Add a check' }));
    expect((screen.getByRole('textbox', { name: 'Payable To *' }) as HTMLInputElement).value).toBe('Synthetic labeled payee');
    expect((screen.getByRole('textbox', { name: 'Description' }) as HTMLTextAreaElement).value).toBe('Private QA draft');
    await user.click(screen.getByRole('button', { name: 'Create Check' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledWith({
      pay_period_id: 8, payable_to: 'Synthetic labeled payee', amount: 25.50, check_type: 'vendor',
      memo: 'Labeled memo', description: 'Private QA draft', reference_number: 'SYNTHETIC-LABELS', check_number: '8200',
    }, {}));
  });

  it('asks in place before deleting, and Keep it deletes nothing', async () => {
    await renderChecks();
    fireEvent.click(screen.getByRole('button', { name: 'Delete' }));
    expect(screen.getByRole('group', { name: 'Delete the check to Synthetic vendor?' })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Keep it' }));
    expect(api.delete).not.toHaveBeenCalled();
    expect(screen.getByRole('button', { name: 'Delete' })).toBeTruthy();
  });
});

describe('NonEmployeeChecksPanel suggested check numbers and duplicates', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    api.list.mockResolvedValue({ non_employee_checks: [check] });
    api.company.mockResolvedValue({ company: { id: 1, name: 'Synthetic company' } });
    api.nextCheckNumber.mockResolvedValue({ suggested_check_number: '3147', next_check_number: 3146 });
  });
  afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

  const fillCheck = async () => {
    fireEvent.click(screen.getByRole('button', { name: 'Add a check' }));
    await waitFor(() => expect((screen.getByRole('textbox', { name: 'Check #' }) as HTMLInputElement).value).toBe('3147'));
    fireEvent.change(screen.getByPlaceholderText('Payable To *'), { target: { value: 'Synthetic payee' } });
    fireEvent.change(screen.getByPlaceholderText('Amount *'), { target: { value: '25' } });
  };

  it('shows the suggested next number before saving and sends it as the accepted suggestion', async () => {
    api.create.mockResolvedValue({});
    await renderChecks();
    await fillCheck();
    expect(screen.getByText(/Suggested next check number/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledWith(expect.objectContaining({ check_number: '3147' }), { suggested_check_number: '3147' }));
  });

  it('saves a cleared number as a draft and says it can’t be printed', async () => {
    api.create.mockResolvedValue({});
    await renderChecks();
    await fillCheck();
    fireEvent.change(screen.getByRole('textbox', { name: 'Check #' }), { target: { value: '' } });
    expect(screen.getByText(/saves as a draft that can’t be printed/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledWith(expect.objectContaining({ check_number: undefined }), {}));
  });

  it('asks again with the new number when the suggestion went stale', async () => {
    api.create.mockRejectedValueOnce(Object.assign(new Error('stale'), { status: 409, data: {
      code: 'check_number_suggestion_changed', error: 'Check number 3147 was just used or is no longer next. The next check number is now 3148.',
      seen_check_number: '3147', suggested_check_number: '3148' } }));
    await renderChecks();
    await fillCheck();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    expect(await screen.findByText(/The next check number is now 3148/)).toBeTruthy();
    expect((screen.getByRole('textbox', { name: 'Check #' }) as HTMLInputElement).value).toBe('3148');
  });

  it('asks before a possible duplicate and creates it anyway only with a reason', async () => {
    api.create.mockRejectedValueOnce(Object.assign(new Error('dup'), { status: 409, data: {
      code: 'possible_duplicate_payment', error: 'A GRT check for November 2026 for $3,156.77 already exists (#03145).',
      existing: { id: 77, check_number: '03145', description: 'GRT check for November 2026', amount: '3156.77',
        link: { path: '/checks-payments?payment=77', label: 'Open it' } }, duplicate_token: 'question-1' } }));
    api.create.mockResolvedValueOnce({});
    await renderChecks();
    await fillCheck();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    expect(await screen.findByText('A GRT check for November 2026 for $3,156.77 already exists (#03145).')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open it' }).getAttribute('href')).toBe('/checks-payments?payment=77');
    const createAnyway = () => screen.getByRole('button', { name: 'Create anyway' }) as HTMLButtonElement;
    expect(createAnyway().disabled).toBe(true);
    fireEvent.change(screen.getByLabelText('Why create another one?'), { target: { value: 'Amended return' } });
    expect((screen.getByLabelText('Why create another one?') as HTMLTextAreaElement).value).toBe('Amended return');
    expect(createAnyway().disabled).toBe(false);
    fireEvent.click(createAnyway());
    await waitFor(() => expect(api.create).toHaveBeenCalledTimes(2));
    expect(api.create).toHaveBeenLastCalledWith(expect.anything(),
      { duplicate_override_reason: 'Amended return', duplicate_override_token: 'question-1', suggested_check_number: '3147' });
  });

  it('asks again with the new matches when another matching payment arrived after the warning', async () => {
    const first = { id: 77, check_number: '03145', description: 'GRT check for November 2026', amount: '3156.77',
      link: { path: '/checks-payments?payment=77', label: 'Open it' } };
    const newer = { ...first, id: 78, check_number: '03146', link: { path: '/checks-payments?payment=78', label: 'Open it' } };
    api.create.mockRejectedValueOnce(Object.assign(new Error('dup'), { status: 409, data: {
      code: 'possible_duplicate_payment', error: 'A GRT check for November 2026 for $3,156.77 already exists (#03145).',
      existing: first, matches: [first], duplicate_token: 'question-1' } }));
    api.create.mockRejectedValueOnce(Object.assign(new Error('dup'), { status: 409, data: {
      code: 'possible_duplicate_payment', asked_again: true, existing: newer, matches: [newer, first], duplicate_token: 'question-2',
      error: 'The possible duplicates changed since you answered. Nothing was saved. A GRT check for November 2026 for $3,156.77 already exists (#03146). 1 more like it exists.' } }));
    api.create.mockResolvedValueOnce({});
    await renderChecks();
    await fillCheck();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    fireEvent.change(await screen.findByLabelText('Why create another one?'), { target: { value: 'Amended return' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create anyway' }));

    expect(await screen.findByText(/The possible duplicates changed since you answered/)).toBeTruthy();
    expect(api.create.mock.calls[1][1]).toEqual(expect.objectContaining({ duplicate_override_token: 'question-1' }));
    await waitFor(() => expect((screen.getByLabelText('Why create another one?') as HTMLTextAreaElement).value).toBe(''));
    expect(screen.getByRole('link', { name: /Open GRT check for November 2026 \(#03145\)/ }).getAttribute('href')).toBe('/checks-payments?payment=77');

    fireEvent.change(screen.getByLabelText('Why create another one?'), { target: { value: 'Amended return again' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create anyway' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledTimes(3));
    expect(api.create.mock.calls[2][1]).toEqual(expect.objectContaining({
      duplicate_override_reason: 'Amended return again', duplicate_override_token: 'question-2' }));
  });

  it('drops a duplicate question about an amount changed while the save was pending', async () => {
    const pending = deferred<never>();
    api.create.mockReturnValueOnce(pending.promise);
    api.create.mockResolvedValueOnce({});
    await renderChecks();
    await fillCheck();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledTimes(1));
    fireEvent.change(screen.getByPlaceholderText('Amount *'), { target: { value: '50' } });
    await act(async () => pending.reject(Object.assign(new Error('dup'), { status: 409, data: {
      code: 'possible_duplicate_payment', error: 'A Vendor check for $25.00 already exists (#03145).',
      existing: { id: 77, check_number: '03145', description: 'Vendor check', amount: '25.0',
        link: { path: '/checks-payments?payment=77', label: 'Open it' } }, duplicate_token: 'question-1' } })));

    expect(await screen.findByText(/The form changed while saving/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Create anyway' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledTimes(2));
    expect(api.create.mock.calls[1][0]).toEqual(expect.objectContaining({ amount: 50 }));
    expect(api.create.mock.calls[1][1]).not.toHaveProperty('duplicate_override_reason');
  });

  it('clears the counter question and its confirmation when the next check number moved after confirming', async () => {
    api.create.mockRejectedValueOnce(Object.assign(new Error('ask'), { status: 409, data: {
      code: 'next_check_number_advance_confirmation_required', current_next_check_number: 3146, proposed_next_check_number: 3201 } }));
    api.create.mockRejectedValueOnce(Object.assign(new Error('moved'), { status: 409, data: {
      code: 'next_check_number_changed', current_next_check_number: 3150,
      error: "This client's next check number changed to 3150 before you confirmed. Your check numbers were not saved—review the updated list and save again." } }));
    api.create.mockResolvedValueOnce({});
    await renderChecks();
    await fillCheck();
    fireEvent.change(screen.getByRole('textbox', { name: 'Check #' }), { target: { value: '3200' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Confirm and save check numbers' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledTimes(2));
    expect(api.create.mock.calls[1][1]).toEqual(expect.objectContaining({ expected_next_check_number: 3146 }));

    expect(await screen.findByText(/next check number changed to 3150/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    await waitFor(() => expect(api.create).toHaveBeenCalledTimes(3));
    expect(api.create.mock.calls[2][1]).toEqual({});
  });

  it('names the record that already uses a number, with a link to it', async () => {
    api.create.mockRejectedValueOnce(Object.assign(new Error('used'), { status: 422, data: {
      code: 'check_number_conflict', error: 'Check number 3147 is already used by the GRT check for November 2026 (#3147). Use a different number.',
      conflict: { number: '3147', kind: 'payment', live: true, description: 'the GRT check for November 2026 (#3147)',
        message: 'Check number 3147 is already used by the GRT check for November 2026 (#3147). Use a different number.',
        link: { path: '/checks-payments?payment=78', label: 'Open that check' } } } }));
    await renderChecks();
    await fillCheck();
    fireEvent.click(screen.getByRole('button', { name: 'Create Check' }));
    expect(await screen.findByText(/already used by the GRT check for November 2026/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open that check' }).getAttribute('href')).toBe('/checks-payments?payment=78');
  });
});

describe('NonEmployeeChecksPanel next check number confirmation', () => {
  const askFirst = () => Object.assign(new Error('Next check number will change from 8102 to 9001. Confirm to save these check numbers.'), {
    status: 409,
    data: { code: 'next_check_number_advance_confirmation_required', current_next_check_number: 8102, proposed_next_check_number: 9001 },
  });

  beforeEach(() => {
    vi.resetAllMocks();
    api.list.mockResolvedValue({ non_employee_checks: [check] });
    api.company.mockResolvedValue({ company: { id: 1, name: 'Synthetic company' } });
  });
  afterEach(cleanup);

  it("asks with the server's numbers before moving the next check number, and an edit drops the question", async () => {
    const user = userEvent.setup();
    api.updateCheckNumbers.mockRejectedValueOnce(askFirst()).mockRejectedValueOnce(askFirst()).mockResolvedValueOnce({ updated_count: 1 });
    await renderChecks();
    const field = screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' });
    await user.clear(field);
    await user.type(field, '9000');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    expect(await screen.findByText('Next check number will change from 8102 to 9001.')).toBeTruthy();
    expect(screen.queryByText(/No changes were applied/)).toBeNull();
    fireEvent.change(field, { target: { value: '90000' } });
    expect(screen.queryByText(/Next check number will change/)).toBeNull();

    fireEvent.change(field, { target: { value: '9000' } });
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
    await user.click(await screen.findByRole('button', { name: 'Confirm and save check numbers' }));

    expect(api.updateCheckNumbers).toHaveBeenCalledTimes(3);
    expect(api.updateCheckNumbers).toHaveBeenLastCalledWith(8, [
      // With the number and saved version the worksheet showed.
      { source_type: 'non_employee_check', source_id: 42, check_number: '9000', expected_check_number: '8101', expected_version: '2026-10-15T00:00:00.000000Z' },
    ], 'Saved from the non-employee Checks worksheet', {
      confirm_next_check_number_advance: true, expected_next_check_number: 8102, confirmed_next_check_number: 9001,
    });
    await waitFor(() => expect(screen.queryByText(/Next check number will change/)).toBeNull());
  });

  it('asks with Cancel focused, Tab goes on to Confirm, and Cancel returns focus to Save', async () => {
    const user = userEvent.setup();
    api.updateCheckNumbers.mockRejectedValue(askFirst());
    await renderChecks();
    fireEvent.change(screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '9000' } });
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    const cancel = await screen.findByRole('button', { name: 'Cancel — review numbers' });
    await waitFor(() => expect(document.activeElement).toBe(cancel));
    await user.tab();
    expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Confirm and save check numbers' }));
    await user.tab({ shift: true });
    await user.keyboard('{Enter}');
    expect(screen.queryByText(/Next check number will change/)).toBeNull();
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Save check numbers' })));
  });

  describe('when the worksheet switches pay runs while a save is in flight', () => {
    const checkB: NonEmployeeCheck = { ...check, id: 77, pay_period_id: 9, payable_to: 'Other run vendor', check_number: '7001' };
    const panel = (props: Partial<Parameters<typeof NonEmployeeChecksPanel>[0]> = {}) => (
      <NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" {...props} />
    );

    it('ignores a stale 409 from run A after switching to run B while run B is saving', async () => {
      const saveA = deferred<{ updated_count: number }>();
      api.list.mockImplementation(async ({ pay_period_id }: { pay_period_id: number }) => ({
        non_employee_checks: [pay_period_id === 9 ? checkB : check],
      }));
      api.updateCheckNumbers
        .mockReturnValueOnce(saveA.promise)
        .mockImplementationOnce(() => new Promise(() => {}));

      const view = render(panel({ payPeriodId: 8 }));
      const fieldA = await screen.findByRole('textbox', { name: 'Check number for Synthetic vendor' });
      fireEvent.change(fieldA, { target: { value: '9000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(api.updateCheckNumbers).toHaveBeenCalledOnce());

      view.rerender(panel({ payPeriodId: 9 }));
      const fieldB = (await screen.findByRole('textbox', { name: 'Check number for Other run vendor' })) as HTMLInputElement;
      await waitFor(() => expect(fieldB.disabled).toBe(false));
      fireEvent.change(fieldB, { target: { value: '7002' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(api.updateCheckNumbers).toHaveBeenCalledTimes(2));
      expect((screen.getByRole('textbox', { name: 'Check number for Other run vendor' }) as HTMLInputElement).disabled).toBe(true);

      await act(async () => { saveA.reject(askFirst()); });
      expect((screen.getByRole('textbox', { name: 'Check number for Other run vendor' }) as HTMLInputElement).disabled).toBe(true);
      expect(screen.getByText('Saving…')).toBeTruthy();
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
    });

    it('ignores a late save success from visit 1 after A → B → A without erasing newly typed numbers or calling A callback', async () => {
      const saveA = deferred<{ updated_count: number }>();
      api.list.mockImplementation(async ({ pay_period_id }: { pay_period_id: number }) => ({
        non_employee_checks: [pay_period_id === 9 ? checkB : check],
      }));
      api.updateCheckNumbers.mockReturnValueOnce(saveA.promise);
      const onA = vi.fn();

      const view = render(panel({ payPeriodId: 8, onChecksChanged: onA }));
      const fieldA = await screen.findByRole('textbox', { name: 'Check number for Synthetic vendor' });
      fireEvent.change(fieldA, { target: { value: '9000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(api.updateCheckNumbers).toHaveBeenCalledOnce());

      view.rerender(panel({ payPeriodId: 9, onChecksChanged: onA }));
      expect(await screen.findByRole('textbox', { name: 'Check number for Other run vendor' })).toBeTruthy();

      view.rerender(panel({ payPeriodId: 8, onChecksChanged: onA }));
      const fieldA2 = (await screen.findByRole('textbox', { name: 'Check number for Synthetic vendor' })) as HTMLInputElement;
      await waitFor(() => expect(fieldA2.disabled).toBe(false));
      fireEvent.change(fieldA2, { target: { value: '9444' } });

      const listCalls = api.list.mock.calls.length;
      await act(async () => { saveA.resolve({ updated_count: 1 }); });
      expect((screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }) as HTMLInputElement).value).toBe('9444');
      expect(api.list.mock.calls.length).toBe(listCalls);
      expect(onA).not.toHaveBeenCalled();
    });

    it("ignores A's late refresh after switching to B: B's pending save stays pending", async () => {
      const refreshA = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
      let listCallsForA = 0;
      api.list.mockImplementation(({ pay_period_id }: { pay_period_id: number }) => {
        if (pay_period_id === 9) return Promise.resolve({ non_employee_checks: [checkB] });
        listCallsForA += 1;
        if (listCallsForA === 1) return Promise.resolve({ non_employee_checks: [check] });
        return refreshA.promise;
      });
      api.updateCheckNumbers
        .mockResolvedValueOnce({ updated_count: 1 })
        .mockImplementationOnce(() => new Promise(() => {}));
      const onA = vi.fn();
      const onB = vi.fn();

      const view = render(panel({ payPeriodId: 8, onChecksChanged: onA }));
      fireEvent.change(await screen.findByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '9000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(listCallsForA).toBe(2));
      expect(onA).toHaveBeenCalledOnce();

      view.rerender(panel({ payPeriodId: 9, onChecksChanged: onB }));
      const fieldB = (await screen.findByRole('textbox', { name: 'Check number for Other run vendor' })) as HTMLInputElement;
      await waitFor(() => expect(fieldB.disabled).toBe(false));
      fireEvent.change(fieldB, { target: { value: '7002' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(api.updateCheckNumbers).toHaveBeenCalledTimes(2));
      expect((screen.getByRole('textbox', { name: 'Check number for Other run vendor' }) as HTMLInputElement).disabled).toBe(true);

      await act(async () => { refreshA.resolve({ non_employee_checks: [{ ...check, check_number: '9000' }] }); });
      expect((screen.getByRole('textbox', { name: 'Check number for Other run vendor' }) as HTMLInputElement).disabled).toBe(true);
      expect(screen.getByText('Saving…')).toBeTruthy();
      expect(onA).toHaveBeenCalledOnce();
      expect(onB).not.toHaveBeenCalled();
    });

    it('clears a check-number refusal when switching to another pay run', async () => {
      const refusal = 'Check number 9000 is already used by another non-employee check';
      api.list.mockImplementation(async ({ pay_period_id }: { pay_period_id: number }) => ({
        non_employee_checks: [pay_period_id === 9 ? checkB : check],
      }));
      api.updateCheckNumbers.mockRejectedValueOnce(new Error(refusal));

      const view = render(panel({ payPeriodId: 8 }));
      fireEvent.change(await screen.findByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '9000' } });
      fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(await screen.findByText(refusal)).toBeTruthy();

      view.rerender(panel({ payPeriodId: 9 }));
      expect(await screen.findByRole('textbox', { name: 'Check number for Other run vendor' })).toBeTruthy();
      expect(screen.queryByText(refusal)).toBeNull();
    });
  });
});

describe('NonEmployeeChecksPanel FIT numbers and late suggestions', () => {
  const fitDraft: NonEmployeeCheck = { ...check, id: 43, payable_to: 'Treasurer of Guam', check_type: 'tax_deposit',
    auto_generated_type: 'fit_deposit', check_number: null, check_status: 'unprinted' } as NonEmployeeCheck;

  beforeEach(() => {
    vi.resetAllMocks();
    api.list.mockResolvedValue({ non_employee_checks: [check] });
    api.company.mockResolvedValue({ company: { id: 1, name: 'Synthetic company' } });
    api.nextCheckNumber.mockResolvedValue({ suggested_check_number: '3147', next_check_number: 3146 });
  });
  afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

  it('fills the suggested number into a new FIT draft without saving it', async () => {
    api.generateFitCheck.mockResolvedValue({ message: 'FIT tax deposit check saved as a draft without a number.', check_id: 43, check_number: null, created: true, number_assigned: false });
    await renderChecks();
    api.list.mockResolvedValue({ non_employee_checks: [check, fitDraft] });
    fireEvent.click(screen.getByRole('button', { name: 'Make income tax check' }));

    const field = await screen.findByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement;
    await waitFor(() => expect(field.value).toBe('3147'));
    expect(screen.getByText('1 unsaved check-number change')).toBeTruthy();
    expect(api.updateCheckNumbers).not.toHaveBeenCalled();
  });

  it('fills in nothing when the stale list asks to generate FIT and the server answers with an existing electronic payment', async () => {
    api.generateFitCheck.mockResolvedValue({ message: 'FIT tax deposit is already recorded as an electronic payment (ACH)', outcome: 'existing', check_id: 43, check_number: null, created: false, number_assigned: false });
    await renderChecks();
    api.list.mockResolvedValue({ non_employee_checks: [check, { ...fitDraft, payment_method: 'ach' }] });
    fireEvent.click(screen.getByRole('button', { name: 'Make income tax check' }));

    expect(await screen.findByText('ACH · no check number')).toBeTruthy();
    expect(api.nextCheckNumber).not.toHaveBeenCalled();
    expect(screen.queryByText(/unsaved check-number change/)).toBeNull();
    expect(api.updateCheckNumbers).not.toHaveBeenCalled();
  });

  it('fills in the number of an existing FIT draft by its id, without asking the server to generate one', async () => {
    api.list.mockResolvedValue({ non_employee_checks: [check, fitDraft] });
    const onChecksChanged = vi.fn();
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" onChecksChanged={onChecksChanged} />);

    fireEvent.click(await screen.findByRole('button', { name: 'Fill in FIT number' }));

    const field = screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement;
    await waitFor(() => expect(field.value).toBe('3147'));
    expect(api.generateFitCheck).not.toHaveBeenCalled();
    expect(api.create).not.toHaveBeenCalled();
    expect(api.updateCheckNumbers).not.toHaveBeenCalled();
    expect(onChecksChanged).not.toHaveBeenCalled();
    expect(api.list).toHaveBeenCalledTimes(1);
  });

  it('fills a manual Treasurer of Guam tax deposit draft in place, never creating a second payment', async () => {
    // Entered by hand, so it has no fit_deposit marker; the server's Generate
    // wouldn't recognize it and would create another check.
    const manualDeposit = { ...fitDraft, id: 44, auto_generated_type: null } as NonEmployeeCheck;
    api.list.mockResolvedValue({ non_employee_checks: [check, manualDeposit] });
    api.generateFitCheck.mockResolvedValue({ message: 'FIT tax deposit check saved as a draft without a number.', check_id: 99, check_number: null, created: true, number_assigned: false });
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);

    fireEvent.click(await screen.findByRole('button', { name: 'Fill in FIT number' }));

    const field = screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement;
    await waitFor(() => expect(field.value).toBe('3147'));
    expect(api.generateFitCheck).not.toHaveBeenCalled();
    expect(screen.getAllByRole('textbox', { name: /^Check number for / }).map((input) => input.getAttribute('aria-label')))
      .toEqual(['Check number for Synthetic vendor', 'Check number for Treasurer of Guam']);

    fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));
    await waitFor(() => expect(api.updateCheckNumbers).toHaveBeenCalledTimes(1));
    expect(api.updateCheckNumbers.mock.calls[0][1]).toEqual([{ source_type: 'non_employee_check', source_id: 44, check_number: '3147',
      expected_check_number: '', expected_version: manualDeposit.version }]);
  });

  it('keeps a filled-in FIT number and another edited row when a late reload arrives', async () => {
    api.list.mockResolvedValue({ non_employee_checks: [check, fitDraft] });
    const view = render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" refreshToken={0} />);
    const other = await screen.findByRole('textbox', { name: 'Check number for Synthetic vendor' }) as HTMLInputElement;
    fireEvent.change(other, { target: { value: '8105' } });

    fireEvent.click(screen.getByRole('button', { name: 'Fill in FIT number' }));
    const fit = screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement;
    await waitFor(() => expect(fit.value).toBe('3147'));

    // The pay run reloads the checks (another panel saved something); its
    // answer arrives after the edits were made.
    const late = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    api.list.mockReturnValueOnce(late.promise);
    view.rerender(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" refreshToken={1} />);
    await act(async () => late.resolve({ non_employee_checks: [check, fitDraft] }));

    expect((screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement).value).toBe('3147');
    expect((screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }) as HTMLInputElement).value).toBe('8105');
    expect(screen.getByText('2 unsaved check-number changes')).toBeTruthy();
  });

  it('keeps edits through the reloads after generating a new FIT draft, even when the suggestion answers late', async () => {
    const suggestion = deferred<{ suggested_check_number: string; next_check_number: number }>();
    const onChecksChanged = vi.fn();
    api.generateFitCheck.mockResolvedValue({ message: 'FIT tax deposit check saved as a draft without a number.', check_id: 43, check_number: null, created: true, number_assigned: false });
    const view = render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" refreshToken={0} onChecksChanged={onChecksChanged} />);
    fireEvent.change(await screen.findByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '8105' } });
    api.list.mockResolvedValue({ non_employee_checks: [check, fitDraft] });
    api.nextCheckNumber.mockReturnValueOnce(suggestion.promise);

    fireEvent.click(screen.getByRole('button', { name: 'Make income tax check' }));
    await screen.findByRole('textbox', { name: 'Check number for Treasurer of Guam' });
    // The pay run asks for its own reload after the save; it lands after ours.
    const parentReload = deferred<{ non_employee_checks: NonEmployeeCheck[] }>();
    api.list.mockReturnValueOnce(parentReload.promise);
    view.rerender(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" refreshToken={1} onChecksChanged={onChecksChanged} />);
    await act(async () => suggestion.resolve({ suggested_check_number: '3147', next_check_number: 3146 }));
    await act(async () => parentReload.resolve({ non_employee_checks: [check, fitDraft] }));

    expect((screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement).value).toBe('3147');
    expect((screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }) as HTMLInputElement).value).toBe('8105');
    expect(api.generateFitCheck).toHaveBeenCalledTimes(1);
  });

  it('does not overwrite a FIT number the person typed while the suggestion was loading', async () => {
    const suggestion = deferred<{ suggested_check_number: string; next_check_number: number }>();
    api.list.mockResolvedValue({ non_employee_checks: [check, fitDraft] });
    api.nextCheckNumber.mockReturnValueOnce(suggestion.promise);
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Fill in FIT number' }));
    const fit = screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement;
    fireEvent.change(fit, { target: { value: '3200' } });

    await act(async () => suggestion.resolve({ suggested_check_number: '3147', next_check_number: 3146 }));

    expect(fit.value).toBe('3200');
  });

  it.each([
    ['typed in, then cleared', (fit: HTMLInputElement) => {
      fireEvent.change(fit, { target: { value: '9' } });
      fireEvent.change(fit, { target: { value: '' } });
    }],
    ['discarded', () => {
      fireEvent.change(screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '8105' } });
      fireEvent.click(screen.getByRole('button', { name: 'Discard' }));
    }],
  ])('does not refill a FIT number the person %s while the suggestion was loading', async (_label, edit) => {
    const suggestion = deferred<{ suggested_check_number: string; next_check_number: number }>();
    api.list.mockResolvedValue({ non_employee_checks: [check, fitDraft] });
    api.nextCheckNumber.mockReturnValueOnce(suggestion.promise);
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);
    fireEvent.click(await screen.findByRole('button', { name: 'Fill in FIT number' }));
    const fit = screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement;
    edit(fit);

    await act(async () => suggestion.resolve({ suggested_check_number: '3147', next_check_number: 3146 }));

    expect(fit.value).toBe('');
    expect(screen.queryByText(/unsaved check-number change/)).toBeNull();
  });

  it('never offers Fill in FIT number for a FIT check that is already paid without a number', async () => {
    const paidFit = { ...fitDraft, printed_at: '2026-11-01T00:00:00Z', paid_at: '2026-11-02T00:00:00Z', check_status: 'paid' } as NonEmployeeCheck;
    api.list.mockResolvedValue({ non_employee_checks: [check, paidFit] });
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);

    await screen.findByRole('textbox', { name: 'Check number for Treasurer of Guam' });
    expect(screen.queryByRole('button', { name: 'Fill in FIT number' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Make income tax check' })).toBeNull();
    const previews = screen.getAllByRole('button', { name: 'Preview' }) as HTMLButtonElement[];
    expect(previews[1].disabled).toBe(true);
    expect(previews[1].title).toBe('Paid without a check number, so there is no check to preview');
  });

  it('previews a FIT check recorded through the paper-check catch-up even without a number', async () => {
    const caughtUp = { ...fitDraft, paid_at: '2026-11-02T00:00:00Z', check_status: 'paid', caught_up: true } as NonEmployeeCheck;
    api.list.mockResolvedValue({ non_employee_checks: [check, caughtUp] });
    api.checkPdf.mockResolvedValue(new Blob(['%PDF-1.4'], { type: 'application/pdf' }));
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);

    await screen.findByRole('textbox', { name: 'Check number for Treasurer of Guam' });
    const previews = screen.getAllByRole('button', { name: 'Preview' }) as HTMLButtonElement[];
    expect(previews[1].disabled).toBe(false);
    expect(previews[1].title).toBe('');
    fireEvent.click(previews[1]);
    // The server renders it with the HISTORICAL RECORD / NOT NEGOTIABLE watermark.
    await waitFor(() => expect(api.checkPdf).toHaveBeenCalledWith(expect.objectContaining({ id: 43, check_number: null, version: expect.any(String) }), undefined));
  });

  it('says a paid FIT check without a number is paid when Generate finds one, and fills nothing in', async () => {
    const paidFit = { ...fitDraft, printed_at: '2026-11-01T00:00:00Z', paid_at: '2026-11-02T00:00:00Z', check_status: 'paid' } as NonEmployeeCheck;
    // The server refuses any paid FIT check (422); this one says it has no number.
    api.generateFitCheck.mockRejectedValue(Object.assign(new Error('refused'), { status: 422, data: {
      error: "This pay run's FIT tax deposit check is already paid without a check number.",
      outcome: 'paid_without_number', check_id: 43, check_number: null, created: false, number_assigned: false } }));
    await renderChecks();
    api.list.mockResolvedValue({ non_employee_checks: [check, paidFit] });

    fireEvent.click(screen.getByRole('button', { name: 'Make income tax check' }));

    expect(await screen.findByText(/already paid without a check number/)).toBeTruthy();
    const fit = await screen.findByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement;
    expect(fit.value).toBe('');
    expect(api.nextCheckNumber).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: 'Fill in FIT number' })).toBeNull();
  });

  it('names and links the record when a saved check number is already used', async () => {
    api.updateCheckNumbers.mockRejectedValueOnce(Object.assign(new Error('used'), { status: 422, data: {
      code: 'check_number_conflict', error: 'Check number 3600 is already used by the GRT check for November 2026 (#03600). Use a different number.',
      conflict: { number: '3600', kind: 'payment', live: true, description: 'the GRT check for November 2026 (#03600)',
        message: 'Check number 3600 is already used by the GRT check for November 2026 (#03600). Use a different number.',
        link: { path: '/checks-payments?payment=78', label: 'Open that check' } } } }));
    await renderChecks();
    fireEvent.change(screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '3600' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save check numbers' }));

    expect(await screen.findByText(/already used by the GRT check for November 2026/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Open that check' }).getAttribute('href')).toBe('/checks-payments?payment=78');
  });

  it('keeps a number the person cleared while the suggestion was still loading', async () => {
    const pending = deferred<{ suggested_check_number: string; next_check_number: number }>();
    api.nextCheckNumber.mockReturnValueOnce(pending.promise);
    await renderChecks();
    fireEvent.click(screen.getByRole('button', { name: 'Add a check' }));
    const field = screen.getByRole('textbox', { name: 'Check #' }) as HTMLInputElement;
    fireEvent.change(field, { target: { value: '9' } });
    fireEvent.change(field, { target: { value: '' } });
    await act(async () => pending.resolve({ suggested_check_number: '3147', next_check_number: 3146 }));

    expect(screen.getByRole('button', { name: 'Use #3147' })).toBeTruthy();
    expect(field.value).toBe('');
  });
});

describe('NonEmployeeChecksPanel printing the checks as reviewed', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    api.list.mockResolvedValue({ non_employee_checks: [check] });
    api.company.mockResolvedValue({ company: { id: 1, name: 'Synthetic company' } });
  });
  afterEach(() => { cleanup(); vi.unstubAllGlobals(); });

  it('turns Print off while a check number is typed but not saved', async () => {
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);
    const print = await screen.findByRole('button', { name: 'Print' }) as HTMLButtonElement;
    expect(print.disabled).toBe(false);

    fireEvent.change(screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }), { target: { value: '8102' } });

    expect(print.disabled).toBe(true);
    expect(print.title).toBe('Save or discard the check-number changes before printing');
    expect((screen.getByRole('button', { name: 'Preview' }) as HTMLButtonElement).disabled).toBe(true);
    expect(api.checkPdf).not.toHaveBeenCalled();
  });

  it('sends the number and version shown, and reloads and names the check when it changed since', async () => {
    const renumbered = { ...check, check_number: '8105', version: '2026-10-16T00:00:00.000001Z' };
    api.list.mockResolvedValueOnce({ non_employee_checks: [check] }).mockResolvedValue({ non_employee_checks: [renumbered] });
    api.checkPdf.mockRejectedValue(Object.assign(new Error('changed'), { status: 409, data: {
      code: 'check_changed', error: 'This check changed.', changed: [{ id: 42, shown_number: '8101', current_number: '8105' }] } }));
    const printWindow = { closed: false, close: vi.fn(), location: { replace: vi.fn() } };
    vi.stubGlobal('open', vi.fn(() => printWindow));
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);

    fireEvent.click(await screen.findByRole('button', { name: 'Print' }));

    await waitFor(() => expect(api.checkPdf).toHaveBeenCalledOnce());
    expect(api.checkPdf.mock.calls[0][0]).toEqual(expect.objectContaining({ id: 42, check_number: '8101', version: '2026-10-15T00:00:00.000000Z' }));
    expect(await screen.findByText(/Check #8101 \(now #8105\) changed after you reviewed it, so nothing was printed/)).toBeTruthy();
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
    await waitFor(() => expect((screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' }) as HTMLInputElement).value).toBe('8105'));
    expect(printWindow.close).toHaveBeenCalledOnce();
    expect(printWindow.location.replace).not.toHaveBeenCalled();
  });

  it('says whether the check was fetched to print or only to look at, and fetches nothing when the window is blocked', async () => {
    const purposes: unknown[] = [];
    api.checkPdf.mockImplementation(async () => { purposes.push(currentFilePurpose()); return new Blob(['%PDF']); });
    const open = vi.fn<() => unknown>(() => null);
    vi.stubGlobal('open', open);
    render(<NonEmployeeChecksPanel payPeriodId={8} companyId={1} payPeriodStatus="committed" />);
    const print = await screen.findByRole('button', { name: 'Print' });

    fireEvent.click(print);
    expect(await screen.findByText(/Pop-up blocked/)).toBeTruthy();
    expect(api.checkPdf).not.toHaveBeenCalled();

    open.mockReturnValue({ closed: true, close: vi.fn() });
    fireEvent.click(print);
    await waitFor(() => expect(purposes).toEqual(['print']));
    await waitFor(() => expect((screen.getByRole('button', { name: 'Preview' }) as HTMLButtonElement).disabled).toBe(false));
    fireEvent.click(screen.getByRole('button', { name: 'Preview' }));
    await waitFor(() => expect(purposes).toEqual(['print', 'view']));
  });
});

describe('NonEmployeeChecksPanel worksheet reviewed state', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    api.company.mockResolvedValue({ company: { id: 1, name: 'Synthetic company' } });
  });
  afterEach(cleanup);

  it('saves nothing over a check renumbered since the worksheet showed it: names it and reloads the saved number', async () => {
    const user = userEvent.setup();
    // A fictional check shown as #8101; someone else saved #8102 since.
    const renumbered = { ...check, check_number: '8102', version: '2026-10-15T00:05:00.000000Z' } as NonEmployeeCheck;
    api.list.mockResolvedValueOnce({ non_employee_checks: [check] }).mockResolvedValue({ non_employee_checks: [renumbered] });
    api.updateCheckNumbers.mockRejectedValueOnce(Object.assign(new Error('Check #8101 (now #8102) changed.'), {
      status: 409, data: { code: 'check_changed', changed: [{ id: 42, shown_number: '8101', current_number: '8102' }] },
    }));
    await renderChecks();
    const field = screen.getByRole('textbox', { name: 'Check number for Synthetic vendor' });
    await user.clear(field);
    await user.type(field, '8200');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    expect(api.updateCheckNumbers.mock.calls[0][1]).toEqual([{ source_type: 'non_employee_check', source_id: 42, check_number: '8200',
      expected_check_number: '8101', expected_version: '2026-10-15T00:00:00.000000Z' }]);
    expect(await screen.findByText(/Check #8101 \(now #8102\) changed after you reviewed it, so nothing was saved/)).toBeTruthy();
    await waitFor(() => expect(api.list).toHaveBeenCalledTimes(2));
  });
});
