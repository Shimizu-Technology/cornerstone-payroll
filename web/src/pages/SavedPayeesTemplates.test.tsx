// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ApiError } from '@/services/api';
import { SavedPayeesTemplates } from './SavedPayeesTemplates';

const mocks = vi.hoisted(() => ({
  payees: { list: vi.fn(), create: vi.fn(), update: vi.fn(), deactivate: vi.fn(), reactivate: vi.fn() },
  templates: { list: vi.fn(), create: vi.fn(), update: vi.fn(), deactivate: vi.fn(), reactivate: vi.fn(), prefill: vi.fn() },
}));
vi.mock('@/services/check-payees', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/check-payees')>()),
  checkPayeesApi: mocks.payees,
  checkPaymentTemplatesApi: mocks.templates,
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 6, activeCompany: { id: 6, name: 'Example Client' } }) }));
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
  setLists();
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
    await waitFor(() => expect(mocks.payees.update).toHaveBeenCalledWith(2, { name: 'Treasurer of Guam', default_check_type: 'vendor' }));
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
});
