// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ApiError } from '@/services/api';
import { SavedPayeesTemplates } from './SavedPayeesTemplates';

const mocks = vi.hoisted(() => ({
  payees: { list: vi.fn(), create: vi.fn(), update: vi.fn(), deactivate: vi.fn(), reactivate: vi.fn() },
  templates: { list: vi.fn(), create: vi.fn(), update: vi.fn(), deactivate: vi.fn(), reactivate: vi.fn(), prefill: vi.fn() },
  company: { id: 6 },
}));
vi.mock('@/services/check-payees', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/check-payees')>()),
  checkPayeesApi: mocks.payees,
  checkPaymentTemplatesApi: mocks.templates,
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: mocks.company.id, activeCompany: { id: mocks.company.id, name: 'Example Client' } }) }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, actions }: { title: string; actions?: React.ReactNode }) => <div><h1>{title}</h1>{actions}</div>,
}));
vi.mock('@/lib/useGuamToday', () => ({ useGuamToday: () => '2026-12-18' }));

const payee = (id: number, name: string, extra: Record<string, unknown> = {}) => ({
  id, name, default_check_type: null, active: true, deactivated_at: null, active_template_count: 0,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});
const template = (id: number, name: string, payeeId: number, payeeName: string, extra: Record<string, unknown> = {}) => ({
  id, name, check_payee_id: payeeId, payee_name: payeeName, payee_active: true, check_type: 'grt', payment_period_type: 'month',
  memo_pattern: '{Month} {Year} GRT', memo_example: 'November 2026 GRT', default_description: 'Gross receipts tax',
  active: true, deactivated_at: null, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});

const PAYEES = [
  payee(1, 'Treasurer of Guam', { default_check_type: 'grt', active_template_count: 1 }),
  payee(2, 'Island Power Co', { default_check_type: 'vendor' }),
  payee(3, 'Old Vendor', { active: false, deactivated_at: '2026-11-02T00:00:00Z' }),
];
const TEMPLATES = [
  template(10, 'GRT monthly', 1, 'Treasurer of Guam'),
  template(11, 'Power bill', 2, 'Island Power Co', { check_type: 'vendor', payment_period_type: 'none', memo_pattern: null, memo_example: null, default_description: null }),
  template(12, 'GRT quarterly (old)', 1, 'Treasurer of Guam', { active: false, payment_period_type: 'quarter', memo_pattern: '{Quarter} {Year} GRT', memo_example: 'Q3 2026 GRT' }),
];

function setLists({ canManage = true, payees = PAYEES, templates = TEMPLATES } = {}) {
  mocks.payees.list.mockResolvedValue({ check_payees: payees, can_manage: canManage });
  mocks.templates.list.mockResolvedValue({ check_payment_templates: templates, memo_placeholders: ['{Month}', '{Quarter}', '{Year}'], can_manage: canManage });
}

function renderPage(path = '/checks-payments/saved-payees') {
  return render(
    <FeedbackProvider>
      <MemoryRouter initialEntries={[path]}>
        <SavedPayeesTemplates />
      </MemoryRouter>
    </FeedbackProvider>,
  );
}

const payeeRow = (name: string) => screen.getByText(name, { selector: 'p' }).closest('li') as HTMLElement;

beforeEach(() => {
  vi.clearAllMocks();
  mocks.company.id = 6;
  setLists();
});

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => { resolve = done; });
  return { promise, resolve };
}

const conflict = () => new ApiError('conflict', 409, undefined, {
  error: 'This company\'s organization changed while your request was being processed. Refresh and retry.',
  code: 'organization_changed',
});
afterEach(cleanup);

describe('Saved payees & templates', () => {
  it('lists active payees with their type and template count, searches, and shows deactivated ones on request', async () => {
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    expect(mocks.payees.list).toHaveBeenCalledWith(expect.objectContaining({ includeInactive: true }));
    expect(within(payeeRow('Treasurer of Guam')).getByText('GRT')).toBeTruthy();
    expect(within(payeeRow('Treasurer of Guam')).getByText('1 template')).toBeTruthy();
    expect(screen.queryByText('Old Vendor', { selector: 'p' })).toBeNull();

    fireEvent.change(screen.getByPlaceholderText('Search payees'), { target: { value: 'power' } });
    expect(screen.queryByText('Treasurer of Guam', { selector: 'p' })).toBeNull();
    expect(screen.getByText('Island Power Co', { selector: 'p' })).toBeTruthy();

    fireEvent.change(screen.getByPlaceholderText('Search payees'), { target: { value: '' } });
    fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
    expect(within(payeeRow('Old Vendor')).getByText(/Deactivated/)).toBeTruthy();
    expect(within(payeeRow('Old Vendor')).getByRole('button', { name: 'Reactivate Old Vendor' })).toBeTruthy();
    expect(within(payeeRow('Old Vendor')).queryByRole('button', { name: 'Edit Old Vendor' })).toBeNull();
  });

  it('hides every write control when the user cannot manage check settings', async () => {
    setLists({ canManage: false });
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    expect(screen.getByText(/Changing them needs client check settings access/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Add payee/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /^Edit / })).toBeNull();
    expect(screen.queryByRole('button', { name: /^Deactivate / })).toBeNull();
    fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
    await screen.findByText('GRT monthly');
    expect(screen.queryByRole('button', { name: /Add template/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /^Edit / })).toBeNull();
  });

  it('adds a payee and, when the name is already saved, highlights the existing one with a note', async () => {
    mocks.payees.create.mockResolvedValue({ check_payee: PAYEES[0], existing: true });
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: /Add payee/ }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'treasurer of guam' } });
    fireEvent.change(within(dialog).getByLabelText('Default payment type'), { target: { value: 'grt' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Add payee' }));
    await waitFor(() => expect(mocks.payees.create).toHaveBeenCalledWith({ name: 'treasurer of guam', default_check_type: 'grt' }));
    expect(await screen.findByText(/“Treasurer of Guam” is already a saved payee, so nothing new was added/)).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    await waitFor(() => expect(payeeRow('Treasurer of Guam').className).toContain('bg-primary-50'));
  });

  it('shows a refused rename next to the name field and keeps the dialog open', async () => {
    mocks.payees.update.mockRejectedValue(new ApiError('refused', 422, undefined, { errors: ['Name is already a saved payee'] }));
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
    const dialog = await screen.findByRole('dialog');
    const name = within(dialog).getByLabelText('Name') as HTMLInputElement;
    expect(name.value).toBe('Island Power Co');
    fireEvent.change(name, { target: { value: 'Treasurer of Guam' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(mocks.payees.update).toHaveBeenCalledWith(2, { name: 'Treasurer of Guam' }));
    expect(await within(dialog).findByText('Name is already a saved payee')).toBeTruthy();
    expect(name.getAttribute('aria-invalid')).toBe('true');
    expect(screen.getByRole('dialog')).toBeTruthy();
  });

  it('asks to refresh and retry after a 409, and refreshes on request', async () => {
    mocks.payees.update.mockRejectedValue(new ApiError('conflict', 409, undefined, {
      errors: ['This client moved to another organization while you were saving. Nothing was saved. Try again.'],
    }));
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power Company' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    expect((await within(dialog).findByRole('alert')).textContent).toContain('Nothing was saved. Refresh, then try again.');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
    await waitFor(() => expect(mocks.payees.list).toHaveBeenCalledTimes(2));
    expect(within(dialog).queryByRole('alert')).toBeNull();
  });

  it('confirms a deactivation in the page and shows a refusal on the row', async () => {
    mocks.payees.deactivate.mockRejectedValue(new ApiError('refused', 422, undefined, {
      errors: ['Deactivate the templates that use this payee first: GRT monthly'],
    }));
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Deactivate Treasurer of Guam' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/1 active template uses this payee/)).toBeTruthy();
    fireEvent.click(within(dialog).getByRole('button', { name: 'Deactivate' }));
    await waitFor(() => expect(mocks.payees.deactivate).toHaveBeenCalledWith(1));
    expect(await within(payeeRow('Treasurer of Guam')).findByText(/Deactivate the templates that use this payee first: GRT monthly/)).toBeTruthy();
  });

  it('reactivates a deactivated payee', async () => {
    mocks.payees.reactivate.mockResolvedValue({ check_payee: { ...PAYEES[2], active: true } });
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
    fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
    await waitFor(() => expect(mocks.payees.reactivate).toHaveBeenCalledWith(3));
    expect(await screen.findByText('Old Vendor reactivated.')).toBeTruthy();
    expect(mocks.payees.list).toHaveBeenCalledTimes(2);
  });

  it('groups templates by payee with memo pattern, example and description, and filters by payee', async () => {
    renderPage('/checks-payments/saved-payees?view=templates');
    const memo = await screen.findByText('{Month} {Year} GRT');
    const row = memo.closest('li') as HTMLElement;
    expect(within(row).getByText(/November 2026 GRT/)).toBeTruthy();
    expect(within(row).getByText('Gross receipts tax')).toBeTruthy();
    expect(within(row).getByText('Monthly')).toBeTruthy();
    expect(screen.getAllByRole('heading', { level: 2 }).map((heading) => heading.textContent)).toEqual(['Island Power Co', 'Treasurer of Guam']);
    expect(screen.queryByText('GRT quarterly (old)')).toBeNull();

    fireEvent.change(screen.getByLabelText('Payee'), { target: { value: '2' } });
    expect(screen.queryByText('GRT monthly')).toBeNull();
    expect(screen.getByText('Power bill')).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Payee'), { target: { value: '' } });
    fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
    expect(screen.getByText('GRT quarterly (old)')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Reactivate GRT quarterly (old)' })).toBeTruthy();
  });

  it('adds a template, checking the memo placeholders before saving', async () => {
    mocks.templates.create.mockResolvedValue({ check_payment_template: template(20, 'Estimated tax', 1, 'Treasurer of Guam') });
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Estimated tax' } });

    const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
    fireEvent.focus(payeeField);
    fireEvent.click(await within(dialog).findByRole('option', { name: /Treasurer of Guam/ }));
    expect((within(dialog).getByLabelText('Payment type') as HTMLSelectElement).value).toBe('grt');

    fireEvent.change(within(dialog).getByLabelText('Payment type'), { target: { value: 'estimated_tax' } });
    fireEvent.change(within(dialog).getByLabelText('Period'), { target: { value: 'quarter' } });
    fireEvent.change(within(dialog).getByLabelText('Memo pattern'), { target: { value: '{Month} estimate' } });
    expect(within(dialog).getByText('{Month} needs a monthly template.')).toBeTruthy();
    fireEvent.change(within(dialog).getByLabelText('Memo pattern'), { target: { value: '{Quarter} {Year} estimate' } });
    expect(within(dialog).getByText('Example for the last full period: Q3 2026 estimate')).toBeTruthy();
    fireEvent.change(within(dialog).getByLabelText('Default description'), { target: { value: 'Quarterly estimate' } });

    fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
    await waitFor(() => expect(mocks.templates.create).toHaveBeenCalledWith({
      name: 'Estimated tax', check_payee_id: 1, check_type: 'estimated_tax', payment_period_type: 'quarter',
      memo_pattern: '{Quarter} {Year} estimate', default_description: 'Quarterly estimate',
    }));
    expect(await screen.findByText('Saved template Estimated tax.')).toBeTruthy();
  });

  it('shows server validation for a template on the matching fields', async () => {
    mocks.templates.update.mockRejectedValue(new ApiError('refused', 422, undefined, {
      errors: ['Memo pattern uses {Month}, which a yearly template doesn\'t have', 'Name is already used by another template'],
    }));
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT monthly payment' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    expect(await within(dialog).findByText('Memo pattern uses {Month}, which a yearly template doesn\'t have')).toBeTruthy();
    expect(within(dialog).getByText('Name is already used by another template')).toBeTruthy();
    expect(within(dialog).getByLabelText('Memo pattern').getAttribute('aria-invalid')).toBe('true');
  });

  it('offers to try again when the lists fail to load', async () => {
    mocks.payees.list.mockRejectedValueOnce(new Error('Connection interrupted'));
    renderPage();
    expect((await screen.findByRole('alert')).textContent).toContain('Connection interrupted');
    fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
  });

  it('locks an open form when a refresh after a 409 says the user can no longer make changes', async () => {
    mocks.payees.update.mockRejectedValue(conflict());
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power Company' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await within(dialog).findByText(/Nothing was saved. Refresh, then try again./);

    setLists({ canManage: false });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
    expect(await within(dialog).findByText(/You no longer have access to change saved payees for this client/)).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: 'Save changes' })).toBeNull();
    expect((within(dialog).getByLabelText('Name') as HTMLInputElement).disabled).toBe(true);
    fireEvent.submit(within(dialog).getByLabelText('Name').closest('form')!);
    expect(mocks.payees.update).toHaveBeenCalledTimes(1);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Close' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('shows a failed refresh inside the dialog that asked for it', async () => {
    mocks.templates.update.mockRejectedValue(conflict());
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT monthly payment' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await within(dialog).findByText(/Nothing was saved. Refresh, then try again./);

    mocks.payees.list.mockRejectedValueOnce(new Error('Connection interrupted'));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
    expect((await within(dialog).findByRole('alert')).textContent).toContain('Refresh failed: Connection interrupted');
    expect(within(dialog).getByRole('button', { name: 'Refresh' })).toBeTruthy();
  });

  it('keeps each row’s action pending on its own, so a second row never re-enables the first', async () => {
    setLists({ payees: [...PAYEES, payee(4, 'Old Supplier', { active: false, deactivated_at: '2026-11-03T00:00:00Z' })] });
    const first = deferred<unknown>();
    const second = deferred<unknown>();
    mocks.payees.reactivate.mockImplementation((id: number) => (id === 3 ? first.promise : second.promise));
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
    fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
    fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Supplier' }));
    expect((screen.getByRole('button', { name: 'Reactivate Old Vendor' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Reactivate Old Supplier' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
    expect(mocks.payees.reactivate.mock.calls.map(([id]) => id)).toEqual([3, 4]);
    await act(async () => { first.resolve({}); second.resolve({}); await Promise.all([first.promise, second.promise]); });
  });

  it('drops a filter on a deactivated payee when deactivated payees are hidden again', async () => {
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
    fireEvent.change(screen.getByLabelText('Payee'), { target: { value: '3' } });
    expect(screen.queryByText('GRT monthly')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
    expect((screen.getByLabelText('Payee') as HTMLSelectElement).value).toBe('');
    expect(screen.getByText('GRT monthly')).toBeTruthy();
    expect(screen.getByText('Power bill')).toBeTruthy();
    // Showing them again doesn't bring the hidden filter back.
    fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
    expect(screen.getByText('GRT monthly')).toBeTruthy();
  });

  it('returns focus to the button that opened a form when it is cancelled', async () => {
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    const add = screen.getByRole('button', { name: /Add payee/ });
    add.focus();
    fireEvent.click(add);
    const dialog = await screen.findByRole('dialog');
    expect(document.activeElement).toBe(within(dialog).getByLabelText('Name'));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    await waitFor(() => expect(document.activeElement).toBe(add));

    const edit = screen.getByRole('button', { name: 'Edit Island Power Co' });
    edit.focus();
    fireEvent.click(edit);
    fireEvent.keyDown(within(await screen.findByRole('dialog')).getByLabelText('Name'), { key: 'Escape' });
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    await waitFor(() => expect(document.activeElement).toBe(edit));
  });

  it('adds a payee from the template form with the type chosen then, and never changes it when the template is saved', async () => {
    mocks.payees.create.mockResolvedValue({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
    mocks.templates.create.mockResolvedValue({ check_payment_template: template(41, 'Water bill', 40, 'Harbor Water Works', { check_type: 'vendor' }) });
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Water bill' } });
    const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
    fireEvent.focus(payeeField);
    await within(dialog).findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(payeeField, { target: { value: 'Harbor Water Works' } });
    fireEvent.click(within(dialog).getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    // Saved with the type the form shows now.
    await waitFor(() => expect(mocks.payees.create).toHaveBeenCalledWith({ name: 'Harbor Water Works', default_check_type: 'grt' }));
    await within(dialog).findByText('Added “Harbor Water Works” to saved payees.');

    fireEvent.change(within(dialog).getByLabelText('Payment type'), { target: { value: 'vendor' } });
    expect(within(dialog).getByText(/Harbor Water Works keeps the default type it was added with \(GRT\)/)).toBeTruthy();
    fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
    await waitFor(() => expect(mocks.templates.create).toHaveBeenCalledWith(expect.objectContaining({ check_payee_id: 40, check_type: 'vendor' })));
    expect(mocks.payees.update).not.toHaveBeenCalled();
  });

  it('leaves a payee added from the template form untouched when the template save is refused', async () => {
    mocks.payees.create.mockResolvedValue({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
    mocks.templates.create.mockRejectedValue(conflict());
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Water bill' } });
    const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
    fireEvent.focus(payeeField);
    await within(dialog).findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(payeeField, { target: { value: 'Harbor Water Works' } });
    fireEvent.click(within(dialog).getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    await within(dialog).findByText('Added “Harbor Water Works” to saved payees.');
    fireEvent.change(within(dialog).getByLabelText('Payment type'), { target: { value: 'vendor' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
    // The payee was saved, so the form must not say nothing was.
    const alert = await within(dialog).findByText(/“Harbor Water Works” was added to saved payees, but the template was not saved\./);
    expect(alert.textContent).toContain('Refresh, then try again.');
    expect(within(dialog).queryByText(/Nothing was saved/)).toBeNull();
    expect(mocks.templates.create).toHaveBeenCalledTimes(1);
    expect(mocks.payees.update).not.toHaveBeenCalled();
  });

  it('lists a payee added from the template form on the Payees tab right away, even when the template is not saved', async () => {
    mocks.payees.create.mockResolvedValue({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
    mocks.templates.create.mockRejectedValue(conflict());
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Water bill' } });
    const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
    fireEvent.focus(payeeField);
    await within(dialog).findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(payeeField, { target: { value: 'Harbor Water Works' } });
    fireEvent.click(within(dialog).getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    await within(dialog).findByText('Added “Harbor Water Works” to saved payees.');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
    await within(dialog).findByText(/was added to saved payees, but the template was not saved/);
    const listCalls = mocks.payees.list.mock.calls.length;

    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    fireEvent.click(screen.getByRole('tab', { name: /Payees/ }));
    // Shown without waiting for a reload.
    expect(within(payeeRow('Harbor Water Works')).getByText('0 templates')).toBeTruthy();
    expect(screen.getByRole('tab', { name: /Payees/ }).textContent).toContain('3');
    expect(mocks.payees.list.mock.calls.length).toBe(listCalls);
  });

  it('moves between the Payees and Templates tabs with arrow keys, Home and End', async () => {
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    const payeesTab = screen.getByRole('tab', { name: /Payees/ });
    const templatesTab = screen.getByRole('tab', { name: /Templates/ });
    // Roving tabindex: only the shown tab is in the Tab order, and it names its panel.
    expect(payeesTab.tabIndex).toBe(0);
    expect(templatesTab.tabIndex).toBe(-1);
    const panel = screen.getByRole('tabpanel');
    expect(payeesTab.getAttribute('aria-controls')).toBe(panel.id);
    expect(panel.getAttribute('aria-labelledby')).toBe(payeesTab.id);
    expect(templatesTab.getAttribute('aria-controls')).toBeNull();

    payeesTab.focus();
    fireEvent.keyDown(payeesTab, { key: 'ArrowRight' });
    expect(document.activeElement).toBe(templatesTab);
    expect(templatesTab.getAttribute('aria-selected')).toBe('true');
    expect(templatesTab.tabIndex).toBe(0);
    expect(payeesTab.tabIndex).toBe(-1);
    expect(await screen.findByText('GRT monthly')).toBeTruthy();
    expect(screen.getByRole('tabpanel').getAttribute('aria-labelledby')).toBe(templatesTab.id);
    expect(templatesTab.getAttribute('aria-controls')).toBe(screen.getByRole('tabpanel').id);

    // Wraps around both ways.
    fireEvent.keyDown(templatesTab, { key: 'ArrowRight' });
    expect(document.activeElement).toBe(payeesTab);
    expect(payeesTab.getAttribute('aria-selected')).toBe('true');
    fireEvent.keyDown(payeesTab, { key: 'ArrowLeft' });
    expect(document.activeElement).toBe(templatesTab);
    expect(templatesTab.getAttribute('aria-selected')).toBe('true');

    fireEvent.keyDown(templatesTab, { key: 'Home' });
    expect(document.activeElement).toBe(payeesTab);
    expect(payeesTab.getAttribute('aria-selected')).toBe('true');
    fireEvent.keyDown(payeesTab, { key: 'End' });
    expect(document.activeElement).toBe(templatesTab);
    expect(templatesTab.getAttribute('aria-selected')).toBe('true');

    // Other keys leave the tabs alone.
    fireEvent.keyDown(templatesTab, { key: 'ArrowDown' });
    expect(document.activeElement).toBe(templatesTab);
    expect(templatesTab.getAttribute('aria-selected')).toBe('true');
  });

  it('keeps a template’s payee when its payee field is focused and Enter is pressed without a change', async () => {
    const abc = payee(7, 'ABC Power');
    const power = payee(8, 'Power');
    setLists({ payees: [abc, power], templates: [template(20, 'Power bill', 8, 'Power', { check_type: 'vendor' })] });
    mocks.payees.list.mockResolvedValue({ check_payees: [abc, power], can_manage: true });
    mocks.templates.update.mockResolvedValue({ check_payment_template: template(20, 'Power bill monthly', 8, 'Power', { check_type: 'vendor' }) });
    renderPage('/checks-payments/saved-payees?view=templates');
    fireEvent.click(await screen.findByRole('button', { name: 'Edit Power bill' }));
    const dialog = await screen.findByRole('dialog');
    const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
    fireEvent.focus(payeeField);
    await within(dialog).findByRole('option', { name: 'ABC Power' });
    fireEvent.keyDown(payeeField, { key: 'Enter' });
    expect((payeeField as HTMLInputElement).value).toBe('Power');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Power bill monthly' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(mocks.templates.update).toHaveBeenCalledTimes(1));
    // Only the name changed: the payee is not sent, so it can't move to "ABC Power".
    expect(mocks.templates.update).toHaveBeenCalledWith(20, { name: 'Power bill monthly' });
  });

  it('locks the template form when "Refresh payees" after a refused add says the user can no longer make changes', async () => {
    mocks.payees.create.mockRejectedValue(conflict());
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Water bill' } });
    const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
    fireEvent.focus(payeeField);
    await within(dialog).findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(payeeField, { target: { value: 'Harbor Water Works' } });
    fireEvent.click(within(dialog).getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    await within(dialog).findByRole('button', { name: 'Refresh payees' });

    setLists({ canManage: false });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh payees' }));
    expect(await within(dialog).findByText(/You no longer have access to change saved payees for this client/)).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: 'Add template' })).toBeNull();
    expect((within(dialog).getByLabelText('Template name') as HTMLInputElement).disabled).toBe(true);
    fireEvent.submit(within(dialog).getByLabelText('Template name').closest('form')!);
    expect(mocks.templates.create).not.toHaveBeenCalled();
  });

  /** Opens "Add template", names it, and tries an inline add of a new payee. */
  async function startInlineAdd() {
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Water bill' } });
    const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement;
    fireEvent.focus(payeeField);
    await within(dialog).findByRole('option', { name: /Treasurer of Guam/ });
    fireEvent.change(payeeField, { target: { value: 'Harbor Water Works' } });
    fireEvent.click(within(dialog).getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    return { dialog, payeeField };
  }

  /** Picks an existing payee if the field still allows it, then submits the form. */
  async function pickExistingAndSubmit(dialog: HTMLElement, payeeField: HTMLInputElement) {
    if (!payeeField.disabled) {
      fireEvent.focus(payeeField);
      fireEvent.change(payeeField, { target: { value: 'Treasurer' } });
      fireEvent.click(await within(dialog).findByRole('option', { name: /Treasurer of Guam/ }));
    }
    fireEvent.submit(within(dialog).getByLabelText('Template name').closest('form')!);
    await act(async () => { await Promise.resolve(); });
  }

  it('locks the template form when "Refresh payees" says access ended while the templates request is still out', async () => {
    mocks.payees.create.mockRejectedValue(conflict());
    const { dialog, payeeField } = await startInlineAdd();
    await within(dialog).findByRole('button', { name: 'Refresh payees' });

    const slowTemplates = deferred<unknown>();
    mocks.payees.list.mockResolvedValue({ check_payees: PAYEES, can_manage: false });
    mocks.templates.list.mockReturnValue(slowTemplates.promise);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh payees' }));
    // The save waits while the refresh is out.
    expect((within(dialog).getByRole('button', { name: 'Add template' }) as HTMLButtonElement).disabled).toBe(true);
    expect(await within(dialog).findByText(/You no longer have access to change saved payees for this client/)).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: 'Add template' })).toBeNull();
    await pickExistingAndSubmit(dialog, payeeField);
    expect(mocks.templates.create).not.toHaveBeenCalled();

    // A late "allowed" templates answer doesn't unlock it.
    await act(async () => { slowTemplates.resolve({ check_payment_templates: TEMPLATES, memo_placeholders: [], can_manage: true }); await slowTemplates.promise; });
    expect(within(dialog).getByText(/You no longer have access to change saved payees for this client/)).toBeTruthy();
    await pickExistingAndSubmit(dialog, payeeField);
    expect(mocks.templates.create).not.toHaveBeenCalled();
  });

  it('locks the template form when "Refresh payees" says access ended and the templates request fails', async () => {
    mocks.payees.create.mockRejectedValue(conflict());
    const { dialog, payeeField } = await startInlineAdd();
    await within(dialog).findByRole('button', { name: 'Refresh payees' });

    mocks.payees.list.mockResolvedValue({ check_payees: PAYEES, can_manage: false });
    mocks.templates.list.mockRejectedValue(new Error('Connection interrupted'));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh payees' }));
    expect(await within(dialog).findByText(/You no longer have access to change saved payees for this client/)).toBeTruthy();
    expect(await within(dialog).findByText(/Refresh failed: Connection interrupted/)).toBeTruthy();
    expect(within(dialog).queryByRole('button', { name: 'Add template' })).toBeNull();
    await pickExistingAndSubmit(dialog, payeeField);
    expect(mocks.templates.create).not.toHaveBeenCalled();
  });

  it('holds a template save while the form’s own Refresh is out, then allows it when both lists say so', async () => {
    mocks.templates.update.mockRejectedValueOnce(conflict()).mockResolvedValue({ check_payment_template: TEMPLATES[0] });
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
    const dialog = await screen.findByRole('dialog');
    const form = within(dialog).getByLabelText('Template name').closest('form')!;
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT monthly payment' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await within(dialog).findByText(/Nothing was saved. Refresh, then try again./);
    expect(mocks.templates.update).toHaveBeenCalledTimes(1);

    const slowPayees = deferred<unknown>();
    const slowTemplates = deferred<unknown>();
    mocks.payees.list.mockReturnValue(slowPayees.promise);
    mocks.templates.list.mockReturnValue(slowTemplates.promise);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
    expect((within(dialog).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.submit(form);
    await act(async () => { await Promise.resolve(); });
    expect(mocks.templates.update).toHaveBeenCalledTimes(1);

    await act(async () => {
      slowPayees.resolve({ check_payees: PAYEES, can_manage: true });
      slowTemplates.resolve({ check_payment_templates: TEMPLATES, memo_placeholders: [], can_manage: true });
      await Promise.all([slowPayees.promise, slowTemplates.promise]);
    });
    await waitFor(() => expect((within(dialog).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(false));
    fireEvent.submit(form);
    await waitFor(() => expect(mocks.templates.update).toHaveBeenCalledTimes(2));
  });

  it('keeps the payment type the operator chose while an inline payee add was on its way', async () => {
    const created = deferred<unknown>();
    mocks.payees.create.mockReturnValue(created.promise);
    mocks.templates.create.mockResolvedValue({ check_payment_template: template(41, 'Water bill', 40, 'Harbor Water Works', { check_type: 'vendor' }) });
    const { dialog } = await startInlineAdd();
    // The payee is created with the type shown when the add started.
    expect(mocks.payees.create).toHaveBeenCalledWith({ name: 'Harbor Water Works', default_check_type: 'grt' });
    fireEvent.change(within(dialog).getByLabelText('Payment type'), { target: { value: 'vendor' } });
    await act(async () => {
      created.resolve({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
      await created.promise;
    });
    await within(dialog).findByText('Added “Harbor Water Works” to saved payees.');
    expect((within(dialog).getByLabelText('Payment type') as HTMLSelectElement).value).toBe('vendor');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
    await waitFor(() => expect(mocks.templates.create).toHaveBeenCalledWith(expect.objectContaining({ check_payee_id: 40, check_type: 'vendor' })));
  });

  /** Edits GRT monthly, renames it, and gets a 409 so the form offers Refresh. */
  async function templateEditAfterConflict() {
    mocks.templates.update.mockRejectedValueOnce(conflict()).mockResolvedValue({ check_payment_template: TEMPLATES[0] });
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
    const dialog = await screen.findByRole('dialog');
    const form = within(dialog).getByLabelText('Template name').closest('form')!;
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT monthly payment' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await within(dialog).findByText(/Nothing was saved. Refresh, then try again./);
    expect(mocks.templates.update).toHaveBeenCalledTimes(1);
    return { dialog, form };
  }

  for (const failing of ['payees', 'templates'] as const) {
    it(`holds the save until both lists settle when the ${failing} list fails first and the other later says access ended`, async () => {
      const { dialog, form } = await templateEditAfterConflict();
      const slow = deferred<unknown>();
      const fast = failing === 'payees' ? mocks.payees.list : mocks.templates.list;
      const late = failing === 'payees' ? mocks.templates.list : mocks.payees.list;
      fast.mockRejectedValueOnce(new Error('Connection interrupted'));
      late.mockReturnValueOnce(slow.promise);
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      // The failure has arrived; the other answer hasn't.
      await act(async () => { await Promise.resolve(); await Promise.resolve(); });
      fireEvent.submit(form);
      await act(async () => { await Promise.resolve(); });
      expect(mocks.templates.update).toHaveBeenCalledTimes(1);

      await act(async () => {
        slow.resolve(failing === 'payees'
          ? { check_payment_templates: TEMPLATES, memo_placeholders: [], can_manage: false }
          : { check_payees: PAYEES, can_manage: false });
        await slow.promise;
      });
      expect(await within(dialog).findByText(/You no longer have access to change saved payees for this client/)).toBeTruthy();
      expect(await within(dialog).findByText(/Refresh failed: Connection interrupted/)).toBeTruthy();
      fireEvent.submit(form);
      await act(async () => { await Promise.resolve(); });
      expect(mocks.templates.update).toHaveBeenCalledTimes(1);
    });
  }

  it('holds an inline "Add new" (click and Enter) while the form’s refresh after a 409 is still out', async () => {
    mocks.payees.create.mockRejectedValueOnce(conflict());
    const { dialog, payeeField } = await startInlineAdd();
    await within(dialog).findByRole('button', { name: 'Refresh payees' });
    expect(mocks.payees.create).toHaveBeenCalledTimes(1);

    const slowTemplates = deferred<unknown>();
    mocks.templates.list.mockReturnValueOnce(slowTemplates.promise);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh payees' }));
    fireEvent.focus(payeeField);
    const add = await within(dialog).findByRole('option', { name: 'Add “Harbor Water Works” as a new payee' });
    expect(add.getAttribute('aria-disabled')).toBe('true');
    fireEvent.click(add);
    fireEvent.keyDown(payeeField, { key: 'Enter' });
    await act(async () => { await Promise.resolve(); });
    expect(mocks.payees.create).toHaveBeenCalledTimes(1);

    mocks.payees.create.mockResolvedValueOnce({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
    await act(async () => {
      slowTemplates.resolve({ check_payment_templates: TEMPLATES, memo_placeholders: [], can_manage: true });
      await slowTemplates.promise;
    });
    await waitFor(() => expect(within(dialog).getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }).getAttribute('aria-disabled')).toBeNull());
    fireEvent.click(within(dialog).getByRole('option', { name: 'Add “Harbor Water Works” as a new payee' }));
    await waitFor(() => expect(mocks.payees.create).toHaveBeenCalledTimes(2));
  });

  it('keeps lost access for the page when a refresh from a closed form answers while another form is open', async () => {
    mocks.payees.update.mockRejectedValue(conflict());
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
    const first = await screen.findByRole('dialog');
    fireEvent.change(within(first).getByLabelText('Name'), { target: { value: 'Island Power Company' } });
    fireEvent.click(within(first).getByRole('button', { name: 'Save changes' }));
    await within(first).findByText(/Nothing was saved. Refresh, then try again./);

    const slowPayees = deferred<unknown>();
    mocks.payees.list.mockReturnValueOnce(slowPayees.promise);
    fireEvent.click(within(first).getByRole('button', { name: 'Refresh' }));
    fireEvent.click(within(first).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Edit GRT monthly' }));
    const second = await screen.findByRole('dialog');
    const form = within(second).getByLabelText('Template name').closest('form')!;
    fireEvent.change(within(second).getByLabelText('Template name'), { target: { value: 'GRT monthly payment' } });
    // The first form's refresh is still out, so this one waits for it too.
    expect((within(second).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.submit(form);
    await act(async () => { await Promise.resolve(); });
    expect(mocks.templates.update).not.toHaveBeenCalled();

    await act(async () => { slowPayees.resolve({ check_payees: PAYEES, can_manage: false }); await slowPayees.promise; });
    expect(await within(second).findByText(/You no longer have access to change saved payees for this client/)).toBeTruthy();
    fireEvent.submit(form);
    await act(async () => { await Promise.resolve(); });
    expect(mocks.templates.update).not.toHaveBeenCalled();

    // Closing it doesn't bring the write controls back: the page stays read-only until a later full refresh allows it.
    fireEvent.click(within(second).getByRole('button', { name: 'Close' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.queryByRole('button', { name: 'Edit GRT monthly' })).toBeNull();
    expect(screen.queryByRole('button', { name: /Add template/ })).toBeNull();
  });

  it('reopens a just-saved template with what was saved, and an edit sends only what changed', async () => {
    mocks.templates.update.mockResolvedValueOnce({ check_payment_template: { ...TEMPLATES[0], check_type: 'vendor' } })
      .mockResolvedValueOnce({ check_payment_template: { ...TEMPLATES[0], name: 'GRT monthly v2', check_type: 'vendor' } });
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
    let dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Payment type'), { target: { value: 'vendor' } });

    // The reload after the save is slow and, when it comes, older than the save.
    const slowPayees = deferred<unknown>();
    const slowTemplates = deferred<unknown>();
    mocks.payees.list.mockReturnValueOnce(slowPayees.promise);
    mocks.templates.list.mockReturnValueOnce(slowTemplates.promise);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(mocks.templates.update).toHaveBeenCalledWith(10, { check_type: 'vendor' }));
    await screen.findByText('Saved template GRT monthly.');
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
    dialog = await screen.findByRole('dialog');
    expect((within(dialog).getByLabelText('Payment type') as HTMLSelectElement).value).toBe('vendor');
    await act(async () => {
      slowPayees.resolve({ check_payees: PAYEES, can_manage: true });
      slowTemplates.resolve({ check_payment_templates: TEMPLATES, memo_placeholders: [], can_manage: true });
      await Promise.all([slowPayees.promise, slowTemplates.promise]);
    });
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT monthly v2' } });
    await waitFor(() => expect((within(dialog).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(false));
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(mocks.templates.update).toHaveBeenCalledTimes(2));
    expect(mocks.templates.update).toHaveBeenLastCalledWith(10, { name: 'GRT monthly v2' });
  });

  it('closes an unchanged edit without sending anything', async () => {
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(mocks.payees.update).not.toHaveBeenCalled();
  });

  it('gives row actions a 44px touch target on phones', async () => {
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    for (const name of ['Edit Island Power Co', 'Deactivate Island Power Co']) {
      const className = screen.getByRole('button', { name }).className;
      expect(className).toContain('min-h-11');
      expect(className).not.toContain('min-h-9');
    }
  });

  it('closes an open form when the selected client changes', async () => {
    const view = renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
    await screen.findByRole('dialog');
    mocks.company.id = 7;
    view.rerender(
      <FeedbackProvider>
        <MemoryRouter initialEntries={['/checks-payments/saved-payees']}>
          <SavedPayeesTemplates />
        </MemoryRouter>
      </FeedbackProvider>,
    );
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  });

  it('clears a payee’s "deactivate its templates first" refusal once a template changes', async () => {
    mocks.payees.deactivate.mockRejectedValue(new ApiError('refused', 422, undefined, {
      errors: ['Deactivate the templates that use this payee first: GRT monthly'],
    }));
    mocks.templates.deactivate.mockResolvedValue({ check_payment_template: { ...TEMPLATES[0], active: false } });
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Deactivate Treasurer of Guam' }));
    fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
    await screen.findByText(/Deactivate the templates that use this payee first/);

    fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Deactivate GRT monthly' }));
    fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
    await waitFor(() => expect(mocks.templates.deactivate).toHaveBeenCalledWith(10));
    await screen.findByText('GRT monthly deactivated. Past payments keep it.');
    fireEvent.click(screen.getByRole('tab', { name: /Payees/ }));
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    expect(screen.queryByText(/Deactivate the templates that use this payee first/)).toBeNull();
  });

  describe('round 6', () => {
    const addTemplateButton = (dialog: HTMLElement) => within(dialog).getByRole('button', { name: 'Add template' }) as HTMLButtonElement;

    it('re-checks the chosen payee when the form refreshes, so a renamed one is never saved by its old name', async () => {
      mocks.templates.create.mockRejectedValueOnce(conflict())
        .mockResolvedValue({ check_payment_template: template(42, 'Power bill 2', 6, 'Island Power Co', { check_type: 'vendor' }) });
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Power bill 2' } });
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement;
      fireEvent.focus(payeeField);
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(addTemplateButton(dialog));
      await within(dialog).findByText(/Nothing was saved. Refresh, then try again./);
      expect(mocks.templates.create).toHaveBeenLastCalledWith(expect.objectContaining({ check_payee_id: 2 }));

      // Meanwhile someone renamed payee 2 and saved a new "Island Power Co".
      setLists({ payees: [PAYEES[0], payee(2, 'Island Power (old account)', { default_check_type: 'vendor' }), PAYEES[2], payee(6, 'Island Power Co', { default_check_type: 'vendor' })] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      expect(await within(dialog).findByText('“Island Power Co” was renamed to “Island Power (old account)” since you chose it. Choose the payee again.')).toBeTruthy();
      expect(payeeField.value).toBe('');

      fireEvent.focus(payeeField);
      fireEvent.change(payeeField, { target: { value: 'Island Power Co' } });
      const options = await within(await within(dialog).findByRole('listbox')).findAllByRole('option');
      expect(options.map((option) => option.textContent)).toEqual(['Island Power CoVendor']);
      fireEvent.click(options[0]);
      await waitFor(() => expect(addTemplateButton(dialog).disabled).toBe(false));
      fireEvent.click(addTemplateButton(dialog));
      await waitFor(() => expect(mocks.templates.create).toHaveBeenCalledTimes(2));
      expect(mocks.templates.create).toHaveBeenLastCalledWith(expect.objectContaining({ check_payee_id: 6 }));
    });

    it('clears a chosen payee that a refresh shows was deactivated', async () => {
      mocks.templates.create.mockRejectedValueOnce(conflict());
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Power bill 2' } });
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement;
      fireEvent.focus(payeeField);
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(addTemplateButton(dialog));
      await within(dialog).findByText(/Nothing was saved. Refresh, then try again./);

      setLists({ payees: [PAYEES[0], payee(2, 'Island Power Co', { active: false, deactivated_at: '2026-12-18T00:00:00Z' }), PAYEES[2]] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      expect(await within(dialog).findByText('“Island Power Co” is no longer an active saved payee. Choose the payee again.')).toBeTruthy();
      expect(payeeField.value).toBe('');
      await waitFor(() => expect(addTemplateButton(dialog).disabled).toBe(false));
      fireEvent.click(addTemplateButton(dialog));
      expect(await within(dialog).findByText('Check payee must be one of this client’s saved payees')).toBeTruthy();
      expect(mocks.templates.create).toHaveBeenCalledTimes(1);
    });

    for (const [label, lost] of [
      ['a lost connection', () => new ApiError('The connection was interrupted. Check your internet connection and whether your changes were saved before trying again.', 0)],
      ['a server error', () => new ApiError('The server could not complete this request.', 500)],
    ] as const) {
      it(`never says the template was not saved after ${label}`, async () => {
        mocks.payees.create.mockResolvedValue({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
        mocks.templates.create.mockRejectedValue(lost());
        const { dialog } = await startInlineAdd();
        await within(dialog).findByText('Added “Harbor Water Works” to saved payees.');
        fireEvent.click(addTemplateButton(dialog));
        const alert = await within(dialog).findByText(/Payroll couldn’t confirm whether the template was saved/);
        expect(alert.textContent).toBe('“Harbor Water Works” was added to saved payees. Payroll couldn’t confirm whether the template was saved. Refresh to check before trying again.');
        expect(within(dialog).queryByText(/the template was not saved/)).toBeNull();
        expect(within(dialog).getByRole('button', { name: 'Refresh' })).toBeTruthy();

        // A refresh that says access ended locks the form; its notice still doesn't claim the template wasn't saved.
        setLists({ canManage: false, payees: [...PAYEES, payee(40, 'Harbor Water Works', { default_check_type: 'grt' })] });
        fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
        const notice = await within(dialog).findByText(/You no longer have access to change saved payees for this client/);
        expect(notice.textContent).toContain('“Harbor Water Works” was added to saved payees. Payroll couldn’t confirm whether the template was saved.');
        expect(notice.textContent).not.toMatch(/template was not saved|Nothing was saved/);
      });
    }

    it('still says a template refused by the server was not saved', async () => {
      mocks.payees.create.mockResolvedValue({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
      mocks.templates.create.mockRejectedValue(new ApiError('refused', 403, undefined, { error: 'You can’t change check settings for this client.' }));
      const { dialog } = await startInlineAdd();
      await within(dialog).findByText('Added “Harbor Water Works” to saved payees.');
      fireEvent.click(addTemplateButton(dialog));
      expect(await within(dialog).findByText(/“Harbor Water Works” was added to saved payees, but the template was not saved\./)).toBeTruthy();
      expect(within(dialog).queryByText(/couldn’t confirm/)).toBeNull();
    });

    it('lists a payee added from the template form even when the form was closed before the add finished', async () => {
      const created = deferred<unknown>();
      mocks.payees.create.mockReturnValue(created.promise);
      const { dialog } = await startInlineAdd();
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      await act(async () => {
        created.resolve({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
        await created.promise;
      });
      fireEvent.click(screen.getByRole('tab', { name: /Payees/ }));
      expect(within(payeeRow('Harbor Water Works')).getByText('0 templates')).toBeTruthy();
      expect(screen.getByRole('tab', { name: /Payees/ }).textContent).toContain('3');
    });

    it('ignores an inline add that finishes after the selected client changed', async () => {
      const created = deferred<unknown>();
      mocks.payees.create.mockReturnValue(created.promise);
      const { dialog } = await startInlineAdd();
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      mocks.company.id = 7;
      cleanup();
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      await act(async () => {
        created.resolve({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
        await created.promise;
      });
      expect(screen.queryByText('Harbor Water Works', { selector: 'p' })).toBeNull();
    });
  });

  describe('round 7', () => {
    const lostConnection = () => new ApiError('The connection was interrupted. Check your internet connection and whether your changes were saved before trying again.', 0);
    const NORTH = payee(4, 'Island Power North', { default_check_type: 'vendor' });

    it('closes a template edit whose save got no answer on Refresh, so a later edit starts from what was saved', async () => {
      setLists({ payees: [...PAYEES, NORTH] });
      // The server moves "Power bill" to Island Power North, but the answer is lost.
      mocks.templates.update.mockRejectedValueOnce(lostConnection());
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Edit Power bill' }));
      let dialog = await screen.findByRole('dialog');
      let payeeField = within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement;
      fireEvent.focus(payeeField);
      fireEvent.change(payeeField, { target: { value: 'Island Power North' } });
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power North/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      expect(await within(dialog).findByText('Payroll couldn’t confirm whether the template was saved. Refresh to see what was saved, then open the template again to make more changes.')).toBeTruthy();
      expect(mocks.templates.update).toHaveBeenLastCalledWith(11, { check_payee_id: 4 });
      // No second save against the copy the form opened with.
      const save = within(dialog).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement;
      expect(save.disabled).toBe(true);
      fireEvent.focus(payeeField);
      fireEvent.change(payeeField, { target: { value: 'Island Power Co' } });
      fireEvent.click(await within(dialog).findByRole('option', { name: /^Island Power Co/ }));
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Electricity' } });
      fireEvent.submit(save.closest('form')!);
      expect(mocks.templates.update).toHaveBeenCalledTimes(1);

      setLists({ payees: [...PAYEES, NORTH], templates: [TEMPLATES[0], { ...TEMPLATES[1], check_payee_id: 4, payee_name: 'Island Power North' }, TEMPLATES[2]] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(await screen.findByText('List refreshed. Open Power bill again to see what was saved.')).toBeTruthy();

      // Opened again, it starts from what was saved, so moving it back is sent.
      mocks.templates.update.mockResolvedValueOnce({ check_payment_template: template(11, 'Electricity', 2, 'Island Power Co', { check_type: 'vendor', payment_period_type: 'none', memo_pattern: null, memo_example: null, default_description: null }) });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Power bill' }));
      dialog = await screen.findByRole('dialog');
      payeeField = within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement;
      expect(payeeField.value).toBe('Island Power North');
      fireEvent.focus(payeeField);
      fireEvent.change(payeeField, { target: { value: 'Island Power Co' } });
      fireEvent.click(await within(dialog).findByRole('option', { name: /^Island Power Co/ }));
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Electricity' } });
      await waitFor(() => expect((within(dialog).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(false));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await waitFor(() => expect(mocks.templates.update).toHaveBeenCalledTimes(2));
      expect(mocks.templates.update).toHaveBeenLastCalledWith(11, { name: 'Electricity', check_payee_id: 2 });
    });

    it('keeps a template edit open after a lost save when its Refresh fails, still with no save offered', async () => {
      mocks.templates.update.mockRejectedValueOnce(new ApiError('The server could not complete this request.', 500));
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Edit Power bill' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Electricity' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);
      mocks.payees.list.mockRejectedValueOnce(lostConnection());
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      expect(await within(dialog).findByText(/^Refresh failed:/)).toBeTruthy();
      expect(screen.getByRole('dialog')).toBe(dialog);
      expect((within(dialog).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(true);
    });

    it('closes a payee edit whose save got no answer on Refresh, so changing the name back is sent', async () => {
      mocks.payees.update.mockRejectedValueOnce(lostConnection());
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      let dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power North' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      expect(await within(dialog).findByText('Payroll couldn’t confirm whether the payee was saved. Refresh to see what was saved, then open the payee again to make more changes.')).toBeTruthy();
      const save = within(dialog).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement;
      expect(save.disabled).toBe(true);
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power Co' } });
      fireEvent.submit(save.closest('form')!);
      // A no-change edit closes the form; a stale one must not, nor save.
      expect(screen.getByRole('dialog')).toBe(dialog);
      expect(mocks.payees.update).toHaveBeenCalledTimes(1);

      setLists({ payees: [PAYEES[0], payee(2, 'Island Power North', { default_check_type: 'vendor' }), PAYEES[2]] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(await screen.findByText('List refreshed. Open Island Power Co again to see what was saved.')).toBeTruthy();

      mocks.payees.update.mockResolvedValueOnce({ check_payee: payee(2, 'Island Power Co', { default_check_type: 'vendor' }) });
      fireEvent.click(await screen.findByRole('button', { name: 'Edit Island Power North' }));
      dialog = await screen.findByRole('dialog');
      expect((within(dialog).getByLabelText('Name') as HTMLInputElement).value).toBe('Island Power North');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power Co' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await waitFor(() => expect(mocks.payees.update).toHaveBeenCalledTimes(2));
      expect(mocks.payees.update).toHaveBeenLastCalledWith(2, { name: 'Island Power Co' });
    });

    async function addAfterConflict() {
      mocks.templates.create.mockRejectedValueOnce(conflict())
        .mockResolvedValue({ check_payment_template: template(42, 'Power bill 2', 6, 'Island Power Co', { check_type: 'vendor' }) });
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Power bill 2' } });
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement;
      fireEvent.focus(payeeField);
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      await within(dialog).findByText(/Nothing was saved. Refresh, then try again./);
      return { dialog, payeeField };
    }
    const RENAMED = [PAYEES[0], payee(2, 'Island Power (old account)', { default_check_type: 'vendor' }), PAYEES[2], payee(6, 'Island Power Co', { default_check_type: 'vendor' })];

    it('checks the chosen payee against the page’s list even when the picker’s own request fails', async () => {
      const { dialog, payeeField } = await addAfterConflict();
      // The page's lists (which include deactivated payees) answer; any other payee request fails.
      setLists({ payees: RENAMED });
      const pageList = mocks.payees.list.getMockImplementation()!;
      mocks.payees.list.mockImplementation((options?: { includeInactive?: boolean }) => (options?.includeInactive ? pageList(options) : Promise.reject(lostConnection())));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      expect(await within(dialog).findByText('“Island Power Co” was renamed to “Island Power (old account)” since you chose it. Choose the payee again.')).toBeTruthy();
      expect(payeeField.value).toBe('');
      await waitFor(() => expect((within(dialog).getByRole('button', { name: 'Add template' }) as HTMLButtonElement).disabled).toBe(false));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      expect(await within(dialog).findByText('Check payee must be one of this client’s saved payees')).toBeTruthy();
      expect(mocks.templates.create).toHaveBeenCalledTimes(1);

      fireEvent.focus(payeeField);
      fireEvent.change(payeeField, { target: { value: 'Island Power Co' } });
      fireEvent.click(await within(dialog).findByRole('option', { name: /^Island Power Co/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      await waitFor(() => expect(mocks.templates.create).toHaveBeenCalledTimes(2));
      expect(mocks.templates.create).toHaveBeenLastCalledWith(expect.objectContaining({ check_payee_id: 6 }));
    });

    it('holds the save with a Retry when a refresh couldn’t check the chosen payee', async () => {
      const { dialog, payeeField } = await addAfterConflict();
      mocks.payees.list.mockRejectedValueOnce(lostConnection());
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      expect(await within(dialog).findByText('Couldn’t check the payee, so this can’t be saved yet.')).toBeTruthy();
      const add = within(dialog).getByRole('button', { name: 'Add template' }) as HTMLButtonElement;
      expect(add.disabled).toBe(true);
      expect(payeeField.value).toBe('Island Power Co');
      fireEvent.submit(add.closest('form')!);
      expect(mocks.templates.create).toHaveBeenCalledTimes(1);

      setLists({ payees: RENAMED });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Retry' }));
      expect(await within(dialog).findByText('“Island Power Co” was renamed to “Island Power (old account)” since you chose it. Choose the payee again.')).toBeTruthy();
      expect(within(dialog).queryByText(/Couldn’t check the payee/)).toBeNull();
      expect(payeeField.value).toBe('');
      expect(mocks.templates.create).toHaveBeenCalledTimes(1);
    });
  });
});
