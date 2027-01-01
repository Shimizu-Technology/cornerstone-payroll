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
  id, name, default_check_type: null, active: true, deactivated_at: null, active_template_count: 0, lock_version: 0,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
});
const template = (id: number, name: string, payeeId: number, payeeName: string, extra: Record<string, unknown> = {}) => ({
  id, name, check_payee_id: payeeId, payee_name: payeeName, payee_active: true, check_type: 'grt', payment_period_type: 'month',
  memo_pattern: '{Month} {Year} GRT', memo_example: 'November 2026 GRT', default_description: 'Gross receipts tax',
  active: true, deactivated_at: null, lock_version: 0, created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z', ...extra,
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
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((done, fail) => { resolve = done; reject = fail; });
  return { promise, resolve, reject };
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

  it('calls Treasury payments what Payments calls them, on payees and templates', async () => {
    setLists({
      payees: [payee(1, 'Treasurer of Guam', { default_check_type: 'tax_deposit' }), payee(4, 'United States Treasury', { default_check_type: 'tax_deposit', active_template_count: 1 })],
      templates: [template(13, 'Payroll deposit', 4, 'United States Treasury', { check_type: 'tax_deposit' })],
    });
    renderPage();
    await screen.findByText('United States Treasury', { selector: 'p' });
    expect(within(payeeRow('Treasurer of Guam')).getByText('Income tax payment')).toBeTruthy();
    expect(within(payeeRow('United States Treasury')).getByText('Federal payroll tax payment')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Edit United States Treasury' }));
    const type = await screen.findByLabelText('Default payment type') as HTMLSelectElement;
    expect(type.selectedOptions[0].textContent).toBe('Federal payroll tax payment');
    cleanup();
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('Payroll deposit');
    expect(screen.getByText('Federal payroll tax payment')).toBeTruthy();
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
    await waitFor(() => expect(mocks.payees.update).toHaveBeenCalledWith(2, { name: 'Treasurer of Guam', default_check_type: 'vendor', lock_version: 0 }));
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
    // The message goes once the refreshed list has arrived, not when it is asked for.
    await waitFor(() => expect(within(dialog).queryByRole('alert')).toBeNull());
  });

  it('never offers Deactivate for a payee its active templates use, says why with the count, and links to them', async () => {
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Deactivate Treasurer of Guam' }));
    const dialog = await screen.findByRole('dialog');
    const reason = within(dialog).getByText(/You can’t deactivate this payee yet\. 1 active template uses it\./);
    expect(reason.textContent).toContain('Deactivate that template first, then come back to deactivate the payee.');
    const deactivate = within(dialog).getByRole('button', { name: 'Deactivate' }) as HTMLButtonElement;
    expect(deactivate.disabled).toBe(true);
    // Screen readers hear why it's unavailable, on the button and when the dialog opens; not the link's name too.
    const reasonText = document.getElementById(deactivate.getAttribute('aria-describedby')!)?.textContent;
    expect(reasonText).toContain('1 active template uses it');
    expect(reasonText).not.toContain('Show the template');
    expect(dialog.getAttribute('aria-describedby')).toBe(deactivate.getAttribute('aria-describedby'));
    fireEvent.click(deactivate);
    expect(mocks.payees.deactivate).not.toHaveBeenCalled();
    expect(within(dialog).getByRole('button', { name: 'Close' })).toBeTruthy();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Show the template' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    expect(screen.getByRole('tab', { name: /Templates/ }).getAttribute('aria-selected')).toBe('true');
    // Focus lands on the Templates tab once the page is usable again, not on the Payees row that's gone.
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('tab', { name: /Templates/ })));
    expect((screen.getByLabelText('Payee') as HTMLSelectElement).value).toBe('1');
    expect(screen.getByText('GRT monthly')).toBeTruthy();
    expect(screen.queryByText('Power bill')).toBeNull();
  });

  it('counts several templates in the reason', async () => {
    setLists({ payees: [payee(1, 'Treasurer of Guam', { active_template_count: 3 })], templates: [] });
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Deactivate Treasurer of Guam' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByText(/3 active templates use it\. Deactivate those templates first/)).toBeTruthy();
    expect(within(dialog).getByRole('button', { name: 'Show the 3 templates' })).toBeTruthy();
    expect((within(dialog).getByRole('button', { name: 'Deactivate' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('still shows the server’s refusal on the row when the count was out of date', async () => {
    mocks.payees.deactivate.mockRejectedValue(new ApiError('refused', 422, undefined, {
      errors: ['Deactivate the templates that use this payee first: Power bill'],
    }));
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Deactivate Island Power Co' }));
    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).queryByText(/can’t deactivate this payee yet/)).toBeNull();
    fireEvent.click(within(dialog).getByRole('button', { name: 'Deactivate' }));
    await waitFor(() => expect(mocks.payees.deactivate).toHaveBeenCalledWith(2, 0));
    expect(await within(payeeRow('Island Power Co')).findByText(/Deactivate the templates that use this payee first: Power bill/)).toBeTruthy();
  });

  it('links a payee’s template count to its templates', async () => {
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    // No link for a payee with none.
    expect(within(payeeRow('Island Power Co')).queryByRole('button', { name: /templates? for/ })).toBeNull();
    expect(within(payeeRow('Island Power Co')).getByText('0 templates')).toBeTruthy();
    fireEvent.click(within(payeeRow('Treasurer of Guam')).getByRole('button', { name: 'Show 1 template for Treasurer of Guam' }));
    const tab = screen.getByRole('tab', { name: /Templates/ });
    expect(tab.getAttribute('aria-selected')).toBe('true');
    expect(document.activeElement).toBe(tab);
    expect((screen.getByLabelText('Payee') as HTMLSelectElement).value).toBe('1');
    expect(screen.getByText('GRT monthly')).toBeTruthy();
    expect(screen.queryByText('Power bill')).toBeNull();
  });

  it('shows all payees again after saving a template the payee filter would hide', async () => {
    mocks.templates.create.mockResolvedValue({ check_payment_template: template(21, 'Power deposit', 2, 'Island Power Co', { check_type: 'vendor' }) });
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.change(screen.getByLabelText('Payee'), { target: { value: '1' } });
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Power deposit' } });
    fireEvent.focus(within(dialog).getByRole('combobox', { name: 'Payee' }));
    fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
    setLists({ templates: [...TEMPLATES, template(21, 'Power deposit', 2, 'Island Power Co', { check_type: 'vendor' })] });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
    expect(await screen.findByText('Power deposit', { selector: 'p' })).toBeTruthy();
    expect((screen.getByLabelText('Payee') as HTMLSelectElement).value).toBe('');
  });

  it('reactivates a deactivated payee', async () => {
    mocks.payees.reactivate.mockResolvedValue({ check_payee: { ...PAYEES[2], active: true } });
    renderPage();
    await screen.findByText('Treasurer of Guam', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
    fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
    await waitFor(() => expect(mocks.payees.reactivate).toHaveBeenCalledWith(3, 0));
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

  it('inserts memo placeholders at the cursor, offering only the ones the period fills', async () => {
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    const chips = () => within(dialog).queryByRole('group', { name: 'Insert a placeholder in the memo' });
    const tokens = () => within(chips()!).getAllByRole('button').map((button) => button.textContent);
    expect(tokens()).toEqual(['{Month}', '{Year}']);

    const memo = within(dialog).getByLabelText('Memo pattern') as HTMLInputElement;
    fireEvent.click(within(dialog).getByRole('button', { name: 'Insert {Month}' }));
    expect(memo.value).toBe('{Month}');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Insert {Year}' }));
    expect(memo.value).toBe('{Month} {Year}');
    expect(within(dialog).getByText('Example for November: November 2026')).toBeTruthy();

    // At the cursor: between "Water" and "bill", with a space on each side.
    fireEvent.change(memo, { target: { value: 'Water bill' } });
    memo.focus();
    memo.setSelectionRange(5, 5);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Insert {Month}' }));
    expect(memo.value).toBe('Water {Month} bill');
    // The field never lost focus, so wait for the cursor itself: the page puts it back on the next animation frame.
    await waitFor(() => expect(memo.selectionStart).toBe('Water {Month}'.length));
    expect(memo.selectionEnd).toBe('Water {Month}'.length);
    expect(document.activeElement).toBe(memo);

    // Where the cursor was when the field lost focus (a keyboard user tabbing to the chip).
    memo.setSelectionRange(0, 0);
    act(() => { memo.blur(); });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Insert {Year}' }));
    expect(memo.value).toBe('{Year} Water {Month} bill');

    // Tabbing in selects the whole memo; a chip then adds to it instead of replacing it.
    memo.focus();
    memo.setSelectionRange(0, memo.value.length);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Insert {Month}' }));
    expect(memo.value).toBe('{Year} Water {Month} bill {Month}');

    fireEvent.change(within(dialog).getByLabelText('Period'), { target: { value: 'quarter' } });
    expect(tokens()).toEqual(['{Quarter}', '{Year}']);
    fireEvent.change(within(dialog).getByLabelText('Period'), { target: { value: 'year' } });
    expect(tokens()).toEqual(['{Year}']);
    fireEvent.change(within(dialog).getByLabelText('Period'), { target: { value: 'none' } });
    expect(chips()).toBeNull();
  });

  it('won’t insert a placeholder past the memo’s 200 characters', async () => {
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
    const dialog = await screen.findByRole('dialog');
    const memo = within(dialog).getByLabelText('Memo pattern') as HTMLInputElement;
    fireEvent.change(memo, { target: { value: 'x'.repeat(195) } });
    expect((within(dialog).getByRole('button', { name: 'Insert {Month}' }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(dialog).getByRole('button', { name: 'Insert {Year}' }) as HTMLButtonElement).disabled).toBe(true);

    // Exactly fits without the space: it goes in without one rather than doing nothing.
    fireEvent.change(memo, { target: { value: 'x'.repeat(194) } });
    expect((within(dialog).getByRole('button', { name: 'Insert {Month}' }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Insert {Year}' }));
    expect(memo.value).toBe(`${'x'.repeat(194)}{Year}`);
    expect(memo.value).toHaveLength(200);
  });

  it('adds a placeholder to the end of an existing memo when no one has been in the field', async () => {
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
    const dialog = await screen.findByRole('dialog');
    const memo = within(dialog).getByLabelText('Memo pattern') as HTMLInputElement;
    fireEvent.change(memo, { target: { value: 'GRT' } });
    memo.setSelectionRange(0, 0);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Insert {Month}' }));
    expect(memo.value).toBe('GRT {Month}');
  });

  it('keeps an inserted placeholder when someone taps outside the window', async () => {
    renderPage('/checks-payments/saved-payees?view=templates');
    await screen.findByText('GRT monthly');
    fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Insert {Month}' }));
    fireEvent.click(document.querySelector('[data-dialog-backdrop]') as HTMLElement);
    expect(screen.getByRole('dialog')).toBe(dialog);
    expect((within(dialog).getByLabelText('Memo pattern') as HTMLInputElement).value.match(/\{Month\}/g)).toHaveLength(2);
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
    // The whole form is sent, with the payee it shows: "Power", never "ABC Power".
    expect(mocks.templates.update).toHaveBeenCalledWith(20, expect.objectContaining({ name: 'Power bill monthly', check_payee_id: 8 }));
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

  it('reopens a just-saved template with what was saved, and an edit sends the whole form', async () => {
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
    await waitFor(() => expect(mocks.templates.update).toHaveBeenCalledWith(10, {
      name: 'GRT monthly', check_payee_id: 1, check_type: 'vendor', payment_period_type: 'month', memo_pattern: '{Month} {Year} GRT', default_description: 'Gross receipts tax', lock_version: 0,
    }));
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
    expect(mocks.templates.update).toHaveBeenLastCalledWith(10, expect.objectContaining({ name: 'GRT monthly v2', check_type: 'vendor' }));
  });

  it('sends an unchanged edit too, and shows the normal saved message', async () => {
    mocks.payees.update.mockResolvedValue({ check_payee: PAYEES[1] });
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
    const dialog = await screen.findByRole('dialog');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
    await waitFor(() => expect(mocks.payees.update).toHaveBeenCalledWith(2, { name: 'Island Power Co', default_check_type: 'vendor', lock_version: 0 }));
    expect(await screen.findByText('Saved Island Power Co.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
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
    // The count said none, so the server's guard is what refused it.
    mocks.payees.deactivate.mockRejectedValue(new ApiError('refused', 422, undefined, {
      errors: ['Deactivate the templates that use this payee first: Power bill'],
    }));
    mocks.templates.deactivate.mockResolvedValue({ check_payment_template: { ...TEMPLATES[1], active: false } });
    renderPage();
    await screen.findByText('Island Power Co', { selector: 'p' });
    fireEvent.click(screen.getByRole('button', { name: 'Deactivate Island Power Co' }));
    fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
    await screen.findByText(/Deactivate the templates that use this payee first/);

    fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
    fireEvent.click(await screen.findByRole('button', { name: 'Deactivate Power bill' }));
    fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
    await waitFor(() => expect(mocks.templates.deactivate).toHaveBeenCalledWith(11, 0));
    await screen.findByText('Power bill deactivated. Past payments keep it.');
    fireEvent.click(screen.getByRole('tab', { name: /Payees/ }));
    await screen.findByText('Island Power Co', { selector: 'p' });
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

    it('keeps a template edit open after a lost save, and saving again sends the whole form', async () => {
      setLists({ payees: [...PAYEES, NORTH] });
      mocks.templates.update.mockRejectedValueOnce(lostConnection())
        .mockResolvedValueOnce({ check_payment_template: template(11, 'Electricity', 2, 'Island Power Co', { check_type: 'vendor', payment_period_type: 'none', memo_pattern: null, memo_example: null, default_description: null }) });
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Edit Power bill' }));
      const dialog = await screen.findByRole('dialog');
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement;
      fireEvent.focus(payeeField);
      fireEvent.change(payeeField, { target: { value: 'Island Power North' } });
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power North/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      expect(await within(dialog).findByText('Payroll couldn’t confirm whether the template was saved. Save again to save it as shown here, or Cancel to check the list.')).toBeTruthy();
      expect(mocks.templates.update).toHaveBeenLastCalledWith(11, expect.objectContaining({ check_payee_id: 4 }));

      // Moved back and renamed in the same form: the payee shown is sent, whatever the first save did.
      fireEvent.focus(payeeField);
      fireEvent.change(payeeField, { target: { value: 'Island Power Co' } });
      fireEvent.click(await within(dialog).findByRole('option', { name: /^Island Power Co/ }));
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Electricity' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await waitFor(() => expect(mocks.templates.update).toHaveBeenCalledTimes(2));
      expect(mocks.templates.update).toHaveBeenLastCalledWith(11, {
        name: 'Electricity', check_payee_id: 2, check_type: 'vendor', payment_period_type: 'none', memo_pattern: '', default_description: '', lock_version: 0,
      });
      expect(await screen.findByText('Saved template Electricity.')).toBeTruthy();
    });

    it('keeps a payee edit open after a lost save, and changing the name back is sent', async () => {
      mocks.payees.update.mockRejectedValueOnce(lostConnection())
        .mockResolvedValueOnce({ check_payee: payee(2, 'Island Power Co', { default_check_type: 'vendor' }) });
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power North' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      expect(await within(dialog).findByText('Payroll couldn’t confirm whether the payee was saved. Save again to save it as shown here, or Cancel to check the list.')).toBeTruthy();
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power Co' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await waitFor(() => expect(mocks.payees.update).toHaveBeenCalledTimes(2));
      expect(mocks.payees.update).toHaveBeenLastCalledWith(2, { name: 'Island Power Co', default_check_type: 'vendor', lock_version: 0 });
      expect(await screen.findByText('Saved Island Power Co.')).toBeTruthy();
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

  describe('round 8: an edit sends the whole form', () => {
    const lostConnection = () => new ApiError('The connection was interrupted. Check your internet connection and whether your changes were saved before trying again.', 0);
    const NORTH = payee(4, 'Island Power North', { default_check_type: 'vendor' });

    /**
     * A small server: updates apply to its records, a lost answer still saves,
     * and the page's own list reloads can be made to fail so the page keeps the
     * copy it had (the picker's payee list always answers).
     */
    function fakeServer({ payees = [...PAYEES, NORTH], templates = TEMPLATES } = {}) {
      const server = {
        payees: payees.map((item) => ({ ...item })) as Array<ReturnType<typeof payee>>,
        templates: templates.map((item) => ({ ...item })) as Array<ReturnType<typeof template>>,
        loseNextAnswer: false,
        pageListsFail: false,
      };
      const answer = <T,>(record: T) => {
        if (server.loseNextAnswer) { server.loseNextAnswer = false; return Promise.reject(lostConnection()); }
        return Promise.resolve(record);
      };
      mocks.payees.list.mockImplementation((options?: { includeInactive?: boolean }) => (
        options?.includeInactive && server.pageListsFail
          ? Promise.reject(lostConnection())
          : Promise.resolve({ check_payees: server.payees.map((item) => ({ ...item })), can_manage: true })
      ));
      mocks.templates.list.mockImplementation(() => (server.pageListsFail
        ? Promise.reject(lostConnection())
        : Promise.resolve({ check_payment_templates: server.templates.map((item) => ({ ...item })), memo_placeholders: [], can_manage: true })));
      mocks.payees.update.mockImplementation((id: number, input: Record<string, unknown>) => {
        const index = server.payees.findIndex((item) => item.id === id);
        server.payees[index] = { ...server.payees[index], ...input } as ReturnType<typeof payee>;
        return answer({ check_payee: { ...server.payees[index] } });
      });
      mocks.templates.update.mockImplementation((id: number, input: Record<string, unknown>) => {
        const index = server.templates.findIndex((item) => item.id === id);
        const next = { ...server.templates[index], ...input } as ReturnType<typeof template>;
        if ('check_payee_id' in input) next.payee_name = server.payees.find((item) => item.id === input.check_payee_id)!.name;
        server.templates[index] = next;
        return answer({ check_payment_template: { ...next } });
      });
      return server;
    }

    async function choosePayee(dialog: HTMLElement, name: RegExp, typed: string) {
      const field = within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement;
      fireEvent.focus(field);
      fireEvent.change(field, { target: { value: typed } });
      fireEvent.click(await within(dialog).findByRole('option', { name }));
    }

    it('moves a template back to its payee after a lost save, Cancel and reopen on a stale page (Codex round 8)', async () => {
      const server = fakeServer();
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');

      // Move "Power bill" to payee 4; the server saves it but the answer is lost.
      fireEvent.click(screen.getByRole('button', { name: 'Edit Power bill' }));
      let dialog = await screen.findByRole('dialog');
      await choosePayee(dialog, /Island Power North/, 'Island Power North');
      server.loseNextAnswer = true;
      server.pageListsFail = true;
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);
      expect(server.templates[1].check_payee_id).toBe(4);

      // Cancel; the page's reload fails, so it still holds the old copy.
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      await screen.findByText(/Check your internet connection/, { selector: 'span' });

      // Reopened: the form shows payee 2. Choose 4, then 2 again, rename, save.
      fireEvent.click(screen.getByRole('button', { name: 'Edit Power bill' }));
      dialog = await screen.findByRole('dialog');
      expect((within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement).value).toBe('Island Power Co');
      await choosePayee(dialog, /Island Power North/, 'Island Power North');
      await choosePayee(dialog, /^Island Power Co/, 'Island Power Co');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Electricity' } });
      await waitFor(() => expect((within(dialog).getByRole('button', { name: 'Save changes' }) as HTMLButtonElement).disabled).toBe(false));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await screen.findByText('Saved template Electricity.');

      expect(mocks.templates.update).toHaveBeenLastCalledWith(11, expect.objectContaining({ name: 'Electricity', check_payee_id: 2 }));
      expect(server.templates[1]).toMatchObject({ name: 'Electricity', check_payee_id: 2, payee_name: 'Island Power Co' });
    });

    it('renames a payee back after a lost save, Cancel and reopen on a stale page, even with no visible change', async () => {
      const server = fakeServer();
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });

      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      let dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power South' } });
      server.loseNextAnswer = true;
      server.pageListsFail = true;
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the payee was saved/);
      expect(server.payees[1].name).toBe('Island Power South');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      // The page still shows the old name. Saving it as shown puts the old name back.
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      dialog = await screen.findByRole('dialog');
      expect((within(dialog).getByLabelText('Name') as HTMLInputElement).value).toBe('Island Power Co');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await screen.findByText('Saved Island Power Co.');
      expect(mocks.payees.update).toHaveBeenLastCalledWith(2, { name: 'Island Power Co', default_check_type: 'vendor', lock_version: 0 });
      expect(server.payees[1].name).toBe('Island Power Co');
    });

    it('reloads the list when a form closes after a lost save, so the page shows what was saved by its current name', async () => {
      const server = fakeServer();
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      let dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Electricity' } });
      server.loseNextAnswer = true;
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the payee was saved/);
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));

      expect(await screen.findByText('Electricity', { selector: 'p' })).toBeTruthy();
      expect(screen.queryByText('Island Power Co', { selector: 'p' })).toBeNull();
      // Nothing tells staff to reopen the old name.
      expect(screen.queryByText(/Open Island Power Co again/)).toBeNull();
      fireEvent.click(screen.getByRole('button', { name: 'Edit Electricity' }));
      dialog = await screen.findByRole('dialog');
      expect((within(dialog).getByLabelText('Name') as HTMLInputElement).value).toBe('Electricity');
    });

    it('never closes another template form when the reload after a lost save comes back late', async () => {
      fakeServer();
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      mocks.templates.update.mockRejectedValueOnce(new ApiError('The server could not complete this request.', 500));
      fireEvent.click(screen.getByRole('button', { name: 'Edit Power bill' }));
      let dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Electricity' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);

      // Cancel starts a reload that is slow to answer.
      const slowPayees = deferred<unknown>();
      const slowTemplates = deferred<unknown>();
      mocks.payees.list.mockReturnValueOnce(slowPayees.promise);
      mocks.templates.list.mockReturnValueOnce(slowTemplates.promise);
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      // Another template is opened and edited before it answers.
      fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
      dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT monthly (draft)' } });
      await act(async () => {
        slowPayees.resolve({ check_payees: PAYEES, can_manage: true });
        slowTemplates.resolve({ check_payment_templates: TEMPLATES, memo_placeholders: [], can_manage: true });
        await Promise.all([slowPayees.promise, slowTemplates.promise]);
      });
      expect(screen.getByRole('dialog')).toBe(dialog);
      expect((within(dialog).getByLabelText('Template name') as HTMLInputElement).value).toBe('GRT monthly (draft)');
    });

    it('keeps the “couldn’t confirm” wording in the payee form when a later refresh says access ended and the other list fails', async () => {
      mocks.payees.update.mockRejectedValueOnce(lostConnection()).mockRejectedValueOnce(conflict());
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Electricity' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the payee was saved/);
      // Saving again is refused with a 409, which keeps the "couldn't confirm" wording and offers a Refresh.
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      const retryAlert = await within(dialog).findByRole('alert');
      expect(retryAlert.textContent).toContain('Payroll couldn’t confirm whether the payee was saved.');
      expect(retryAlert.textContent).toContain('Refresh, then try again.');
      expect(retryAlert.textContent).not.toMatch(/Nothing was saved/);

      mocks.payees.list.mockResolvedValueOnce({ check_payees: PAYEES, can_manage: false });
      mocks.templates.list.mockRejectedValueOnce(lostConnection());
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      const notice = await within(dialog).findByText(/You no longer have access to change saved payees for this client/);
      expect(notice.textContent).toContain('Payroll couldn’t confirm whether the payee was saved. Close this and check the Payees list before trying again.');
      expect(notice.textContent).not.toMatch(/Nothing was saved/);
    });
  });

  describe('issue #1414 follow-ups', () => {
    const lostConnection = () => new ApiError('The connection was interrupted. Check your internet connection and whether your changes were saved before trying again.', 0);

    const stalePayeeConflict = (latest: ReturnType<typeof payee>) => new ApiError('conflict', 409, undefined, {
      error: 'Someone else changed this saved payee since you opened it. Nothing was saved. Review the latest saved details before trying again.',
      code: 'stale_object',
      check_payee: latest,
    });

    const staleTemplateConflict = (latest: ReturnType<typeof template>) => new ApiError('conflict', 409, undefined, {
      error: 'Someone else changed this payment template since you opened it. Nothing was saved. Review the latest saved details before trying again.',
      code: 'stale_object',
      check_payment_template: latest,
    });

    it('keeps "couldn’t confirm" and never says "Nothing was saved" when a template retry gets 409 after an unconfirmed save', async () => {
      mocks.templates.update.mockRejectedValueOnce(lostConnection()).mockRejectedValueOnce(conflict());
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT monthly v2' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);

      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      const alert = await within(dialog).findByRole('alert');
      expect(alert.textContent).toContain('Payroll couldn’t confirm whether the template was saved.');
      expect(alert.textContent).toContain('Refresh, then try again.');
      expect(alert.textContent).not.toMatch(/Nothing was saved|template was not saved/);
      expect(within(dialog).getByRole('button', { name: 'Refresh' })).toBeTruthy();
    });

    it('keeps "couldn’t confirm" on a 409 retry after an unconfirmed new template create with an inline payee', async () => {
      mocks.payees.create.mockResolvedValue({ check_payee: payee(40, 'Harbor Water Works', { default_check_type: 'grt' }), existing: false });
      mocks.templates.create.mockRejectedValueOnce(lostConnection()).mockRejectedValueOnce(conflict());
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
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);

      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      const alert = await within(dialog).findByRole('alert');
      expect(alert.textContent).toContain('“Harbor Water Works” was added to saved payees.');
      expect(alert.textContent).toContain('Payroll couldn’t confirm whether the template was saved.');
      expect(alert.textContent).not.toMatch(/Nothing was saved|template was not saved/);
    });

    it('keeps "couldn’t confirm" and loads the latest version when a retry after an unconfirmed save hits 409 stale_object', async () => {
      const saved = payee(2, 'Electricity', { default_check_type: 'vendor', lock_version: 1 });
      mocks.payees.update.mockRejectedValueOnce(lostConnection()).mockRejectedValueOnce(stalePayeeConflict(saved));
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Electricity' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the payee was saved/);

      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      const alert = await within(dialog).findByRole('alert');
      expect(alert.textContent).toContain('Payroll couldn’t confirm whether the payee was saved.');
      expect(alert.textContent).toContain('the form now shows the latest saved version');
      expect(alert.textContent).not.toMatch(/Nothing was saved/);
      expect((within(dialog).getByLabelText('Name') as HTMLInputElement).value).toBe('Electricity');
    });

    it('reloads the list when cancelling an unconfirmed new payee', async () => {
      const created = payee(50, 'Harbor Water Works', { default_check_type: 'vendor' });
      mocks.payees.create.mockRejectedValueOnce(lostConnection());
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: /Add payee/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Harbor Water Works' } });
      fireEvent.change(within(dialog).getByLabelText('Default payment type'), { target: { value: 'vendor' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add payee' }));
      const alert = await within(dialog).findByRole('alert');
      expect(alert.textContent).toContain('Payroll couldn’t confirm whether the payee was saved.');

      // The first save actually committed on the server; Cancel reloads the list so it appears right away.
      setLists({ payees: [...PAYEES, created] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(await screen.findByText('Harbor Water Works', { selector: 'p' })).toBeTruthy();
    });

    it('reloads the list when cancelling an unconfirmed new template', async () => {
      const created = template(60, 'Water bill', 2, 'Island Power Co', { check_type: 'vendor', payment_period_type: 'month', memo_pattern: '{Month} {Year} water' });
      mocks.templates.create.mockRejectedValueOnce(lostConnection());
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Water bill' } });
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
      fireEvent.focus(payeeField);
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);

      setLists({ templates: [...TEMPLATES, created] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(await screen.findByText('Water bill', { selector: 'p' })).toBeTruthy();
    });

    it('shows the matching record inside the dialog after Refresh on an unconfirmed new template, and can reveal it in the list', async () => {
      const created = template(60, 'Water bill', 2, 'Island Power Co', {
        check_type: 'vendor', payment_period_type: 'month', memo_pattern: '{Month} {Year} water', default_description: 'Monthly water service',
      });
      mocks.templates.create.mockRejectedValueOnce(lostConnection());
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: '  water   bill ' } });
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
      fireEvent.focus(payeeField);
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);

      setLists({ templates: [...TEMPLATES, created] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      const status = await within(dialog).findByRole('status');
      expect(status.textContent).toContain('“Water bill” is already saved in Templates.');
      expect(status.textContent).toContain('Payee: Island Power Co');
      expect(status.textContent).toContain('Memo: {Month} {Year} water');
      expect(status.textContent).toContain('Description: Monthly water service');

      fireEvent.click(within(status).getByRole('button', { name: 'Show in list' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      const row = screen.getByText('Water bill', { selector: 'p' }).closest('li') as HTMLElement;
      expect(row.className).toContain('bg-primary-50');
    });

    it('reports when Refresh on an unconfirmed new template finds no matching record', async () => {
      mocks.templates.create.mockRejectedValueOnce(lostConnection());
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Water bill' } });
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
      fireEvent.focus(payeeField);
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);

      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      const status = await within(dialog).findByRole('status');
      expect(status.textContent).toContain('Refreshed: no saved template named “Water bill” was found. You can try adding it again.');
    });

    it('shows the matching record inside the dialog after Refresh on an unconfirmed new payee', async () => {
      const created = payee(50, 'Harbor Water Works', { default_check_type: 'vendor' });
      mocks.payees.create.mockRejectedValueOnce(lostConnection());
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: /Add payee/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Harbor Water Works' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add payee' }));
      await within(dialog).findByText(/couldn’t confirm whether the payee was saved/);

      setLists({ payees: [...PAYEES, created] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      const status = await within(dialog).findByRole('status');
      expect(status.textContent).toContain('“Harbor Water Works” is already saved in Payees.');
      expect(status.textContent).toContain('Default payment type: Vendor.');
    });

    it('handles two concurrent payee edits: reloads the latest on 409 stale_object, then saves with the new lock_version', async () => {
      let current = payee(2, 'Island Power Co', { default_check_type: 'vendor', lock_version: 0 });
      mocks.payees.update.mockImplementation((_id: number, input: { name?: string; default_check_type?: string | null; lock_version: number }) => {
        if (input.lock_version !== current.lock_version) {
          return Promise.reject(stalePayeeConflict({ ...current }));
        }
        current = {
          ...current,
          name: input.name ?? current.name,
          default_check_type: input.default_check_type ?? null,
          lock_version: current.lock_version + 1,
        } as ReturnType<typeof payee>;
        return Promise.resolve({ check_payee: { ...current } });
      });

      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      const dialog = await screen.findByRole('dialog');

      // Another editor saves first, advancing lock_version from 0 to 1.
      current = payee(2, 'Island Power North', { default_check_type: 'grt', lock_version: 1 });

      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'My Rename' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));

      await waitFor(() => expect(mocks.payees.update).toHaveBeenCalledWith(2, { name: 'My Rename', default_check_type: 'vendor', lock_version: 0 }));
      const alert = await within(dialog).findByRole('alert');
      expect(alert.textContent).toContain('Someone else changed this saved payee since you opened it. Nothing was saved. The form now shows the latest saved version; review it and save again.');
      // Focus goes to the conflict message, not to the page body.
      await waitFor(() => expect(document.activeElement).toBe(alert));
      expect((within(dialog).getByLabelText('Name') as HTMLInputElement).value).toBe('Island Power North');
      expect((within(dialog).getByLabelText('Default payment type') as HTMLSelectElement).value).toBe('grt');
      // The page list behind the dialog already shows the latest name.
      expect(screen.getByText('Island Power North', { selector: 'p' })).toBeTruthy();

      // Now edit on top of the latest version and save again with lock_version 1 -> succeeds at version 2.
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Island Power North (Main)' } });
      setLists({ payees: [PAYEES[0], { ...current, name: 'Island Power North (Main)', lock_version: 2 }, PAYEES[2]] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await waitFor(() => expect(mocks.payees.update).toHaveBeenLastCalledWith(2, { name: 'Island Power North (Main)', default_check_type: 'grt', lock_version: 1 }));
      expect(await screen.findByText('Saved Island Power North (Main).')).toBeTruthy();
      expect(current.lock_version).toBe(2);
    });

    it('handles two concurrent template edits: reloads the latest on 409 stale_object, then saves with the new lock_version', async () => {
      let current = template(10, 'GRT monthly', 1, 'Treasurer of Guam', { lock_version: 0 });
      mocks.templates.update.mockImplementation((_id: number, input: Record<string, unknown> & { lock_version: number }) => {
        if (input.lock_version !== current.lock_version) {
          return Promise.reject(staleTemplateConflict({ ...current }));
        }
        current = { ...current, ...input, lock_version: current.lock_version + 1 } as ReturnType<typeof template>;
        return Promise.resolve({ check_payment_template: { ...current } });
      });

      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
      const dialog = await screen.findByRole('dialog');

      // Another editor saves first, changing payee, memo, and lock_version from 0 to 1.
      current = template(10, 'GRT monthly (DRT)', 2, 'Island Power Co', {
        check_type: 'vendor', payment_period_type: 'quarter', memo_pattern: '{Quarter} {Year} bill', default_description: 'Updated note', lock_version: 1,
      });

      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'My Template Name' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));

      await waitFor(() => expect(mocks.templates.update).toHaveBeenCalledWith(10, expect.objectContaining({ name: 'My Template Name', lock_version: 0 })));
      const alert = await within(dialog).findByRole('alert');
      expect(alert.textContent).toContain('Someone else changed this payment template since you opened it. Nothing was saved. The form now shows the latest saved version; review it and save again.');
      // Focus goes to the conflict message, not to the page body.
      await waitFor(() => expect(document.activeElement).toBe(alert));
      expect((within(dialog).getByLabelText('Template name') as HTMLInputElement).value).toBe('GRT monthly (DRT)');
      expect((within(dialog).getByRole('combobox', { name: 'Payee' }) as HTMLInputElement).value).toBe('Island Power Co');
      expect((within(dialog).getByLabelText('Payment type') as HTMLSelectElement).value).toBe('vendor');
      expect((within(dialog).getByLabelText('Period') as HTMLSelectElement).value).toBe('quarter');
      expect((within(dialog).getByLabelText('Memo pattern') as HTMLInputElement).value).toBe('{Quarter} {Year} bill');
      expect((within(dialog).getByLabelText('Default description') as HTMLTextAreaElement).value).toBe('Updated note');

      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT quarterly (DRT)' } });
      setLists({ templates: [{ ...current, name: 'GRT quarterly (DRT)', lock_version: 2 }, TEMPLATES[1], TEMPLATES[2]] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await waitFor(() => expect(mocks.templates.update).toHaveBeenLastCalledWith(10, expect.objectContaining({ name: 'GRT quarterly (DRT)', lock_version: 1 })));
      expect(await screen.findByText('Saved template GRT quarterly (DRT).')).toBeTruthy();
      expect(current.lock_version).toBe(2);
    });

    it('locks an edit dialog when a 409 stale_object shows someone else deactivated the payee, and keeps it visible after Close', async () => {
      const deactivated = payee(2, 'Island Power Co', { default_check_type: 'vendor', active: false, deactivated_at: '2026-12-18T00:00:00Z', lock_version: 1 });
      mocks.payees.update.mockRejectedValueOnce(stalePayeeConflict(deactivated));
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Electricity' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));

      const alert = await within(dialog).findByRole('alert');
      expect(alert.textContent).toContain('Someone else deactivated this saved payee since you opened it.');
      expect(within(dialog).queryByRole('button', { name: 'Save changes' })).toBeNull();
      fireEvent.click(within(dialog).getByRole('button', { name: 'Close' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(within(payeeRow('Island Power Co')).getByRole('button', { name: 'Reactivate Island Power Co' })).toBeTruthy();
    });

    it('updates the row and shows a stale conflict message when deactivate hits 409 stale_object', async () => {
      const renamed = payee(2, 'Island Power North', { default_check_type: 'vendor', lock_version: 1 });
      mocks.payees.deactivate.mockRejectedValueOnce(stalePayeeConflict(renamed));
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Deactivate Island Power Co' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
      await waitFor(() => expect(mocks.payees.deactivate).toHaveBeenCalledWith(2, 0));

      const row = await screen.findByText('Island Power North', { selector: 'p' }).then((el) => el.closest('li') as HTMLElement);
      expect(within(row).getByRole('alert').textContent).toContain('Someone else changed this saved payee since you opened it. This attempt was not applied.');
    });

    it('keeps "couldn’t confirm" on payee retries refused with 422, 403, 404, write maintenance, and NoLongerAllowed', async () => {
      const maintenance = () => new ApiError('Payroll is updating. Nothing was saved. Try again in a few minutes.', 503, undefined, { code: 'write_maintenance' });
      const forbidden = () => new ApiError('This client workspace is unavailable or your access has changed. Your changes were not saved.', 403);
      const notFound = () => new ApiError('Saved payee not found', 404, undefined, { error: 'Saved payee not found' });
      const validation = () => new ApiError('refused', 422, undefined, { errors: ['Name is already a saved payee'] });

      mocks.payees.update
        .mockRejectedValueOnce(lostConnection())
        .mockRejectedValueOnce(validation())
        .mockRejectedValueOnce(forbidden())
        .mockRejectedValueOnce(notFound())
        .mockRejectedValueOnce(maintenance());

      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Electricity' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the payee was saved/);

      for (const expected of [/Refresh to check before trying again/, /workspace is unavailable/, /no longer here/, /Payroll is updating/]) {
        fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
        const alert = await within(dialog).findByRole('alert');
        expect(alert.textContent).toContain('Payroll couldn’t confirm whether the payee was saved.');
        expect(alert.textContent).toMatch(expected);
        expect(alert.textContent).not.toMatch(/Nothing was saved|Your changes were not saved/);
      }

      // Unconfirmed new payee whose Refresh reports access ended keeps "couldn't confirm" in NoLongerAllowed.
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      mocks.payees.create.mockRejectedValueOnce(lostConnection());
      fireEvent.click(screen.getByRole('button', { name: /Add payee/ }));
      const createDlg = await screen.findByRole('dialog');
      fireEvent.change(within(createDlg).getByLabelText('Name'), { target: { value: 'Harbor Fuel' } });
      fireEvent.click(within(createDlg).getByRole('button', { name: 'Add payee' }));
      await within(createDlg).findByRole('button', { name: 'Refresh' });

      setLists({ canManage: false });
      fireEvent.click(within(createDlg).getByRole('button', { name: 'Refresh' }));
      const notice = await within(createDlg).findByText(/You no longer have access to change saved payees for this client/);
      expect(notice.textContent).toContain('Payroll couldn’t confirm whether the payee was saved.');
      expect(notice.textContent).not.toMatch(/Nothing was saved/);
      // Status message omits "You can try adding it again." once access has ended.
      expect(within(createDlg).getByRole('status').textContent).not.toContain('You can try adding it again.');
    });

    it('keeps "couldn’t confirm" on template retries refused with 422, 404, and write maintenance', async () => {
      const maintenance = () => new ApiError('Payroll is updating. Nothing was saved. Try again in a few minutes.', 503, undefined, { code: 'write_maintenance' });
      const notFound = () => new ApiError('Template not found', 404, undefined, { error: 'Template not found' });
      const validation = () => new ApiError('refused', 422, undefined, { errors: ['Name is already used by another template'] });

      mocks.templates.update
        .mockRejectedValueOnce(lostConnection())
        .mockRejectedValueOnce(validation())
        .mockRejectedValueOnce(notFound())
        .mockRejectedValueOnce(maintenance());

      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'GRT monthly v2' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);

      for (const expected of [/Refresh to check before trying again/, /no longer here/, /Payroll is updating/]) {
        fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
        const alert = await within(dialog).findByRole('alert');
        expect(alert.textContent).toContain('Payroll couldn’t confirm whether the template was saved.');
        expect(alert.textContent).toMatch(expected);
        expect(alert.textContent).not.toMatch(/Nothing was saved|template was not saved/);
      }
    });

    it('reloads the list when closing an unconfirmed new payee or template with Escape', async () => {
      const createdPayee = payee(50, 'Harbor Fuel', { default_check_type: 'vendor' });
      mocks.payees.create.mockRejectedValueOnce(lostConnection());
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: /Add payee/ }));
      const payeeDlg = await screen.findByRole('dialog');
      fireEvent.change(within(payeeDlg).getByLabelText('Name'), { target: { value: 'Harbor Fuel' } });
      fireEvent.click(within(payeeDlg).getByRole('button', { name: 'Add payee' }));
      await within(payeeDlg).findByText(/couldn’t confirm whether the payee was saved/);

      setLists({ payees: [...PAYEES, createdPayee] });
      fireEvent.keyDown(within(payeeDlg).getByLabelText('Name'), { key: 'Escape' });
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(await screen.findByText('Harbor Fuel', { selector: 'p' })).toBeTruthy();

      const createdTemplate = template(61, 'Fuel monthly', 50, 'Harbor Fuel', { check_type: 'vendor' });
      mocks.templates.create.mockRejectedValueOnce(lostConnection());
      fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const tplDlg = await screen.findByRole('dialog');
      fireEvent.change(within(tplDlg).getByLabelText('Template name'), { target: { value: 'Fuel monthly' } });
      const payeeField = within(tplDlg).getByRole('combobox', { name: 'Payee' });
      fireEvent.focus(payeeField);
      fireEvent.click(await within(tplDlg).findByRole('option', { name: /Harbor Fuel/ }));
      fireEvent.click(within(tplDlg).getByRole('button', { name: 'Add template' }));
      await within(tplDlg).findByText(/couldn’t confirm whether the template was saved/);

      setLists({ payees: [...PAYEES, createdPayee], templates: [...TEMPLATES, createdTemplate] });
      fireEvent.keyDown(within(tplDlg).getByLabelText('Template name'), { key: 'Escape' });
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(await screen.findByText('Fuel monthly', { selector: 'p' })).toBeTruthy();
    });

    it('shows a deactivated match on Refresh for an unconfirmed create, and "Show in list" reveals deactivated rows', async () => {
      const deactivated = template(60, 'Water bill', 2, 'Island Power Co', {
        active: false, deactivated_at: '2026-12-18T00:00:00Z', check_type: 'vendor',
      });
      mocks.templates.create.mockRejectedValueOnce(lostConnection());
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: '  WATER   Bill ' } });
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
      fireEvent.focus(payeeField);
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      await within(dialog).findByText(/couldn’t confirm whether the template was saved/);

      setLists({ templates: [...TEMPLATES, deactivated] });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));
      const status = await within(dialog).findByRole('status');
      expect(status.textContent).toContain('“Water bill” is already saved in Templates (deactivated).');

      fireEvent.click(within(status).getByRole('button', { name: 'Show in list' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      expect(screen.getByText('Water bill', { selector: 'p' })).toBeTruthy();
    });

    it('updates the row on stale reactivate for payees and stale deactivate/reactivate for templates', async () => {
      const updatedPayee = payee(3, 'Old Vendor (Updated)', { active: false, deactivated_at: '2026-11-02T00:00:00Z', lock_version: 1 });
      mocks.payees.reactivate.mockRejectedValueOnce(stalePayeeConflict(updatedPayee));
      renderPage();
      await screen.findByText('Treasurer of Guam', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
      await waitFor(() => expect(mocks.payees.reactivate).toHaveBeenCalledWith(3, 0));
      const pRow = await screen.findByText('Old Vendor (Updated)', { selector: 'p' }).then((el) => el.closest('li') as HTMLElement);
      expect(within(pRow).getByRole('alert').textContent).toContain('Someone else changed this saved payee');

      const movedTemplate = template(10, 'GRT monthly (moved)', 2, 'Island Power Co', { active: false, deactivated_at: '2026-12-18T00:00:00Z', lock_version: 1 });
      mocks.templates.deactivate.mockRejectedValueOnce(staleTemplateConflict(movedTemplate));
      fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
      await screen.findByText('GRT monthly');
      fireEvent.change(screen.getByLabelText('Payee'), { target: { value: '1' } });
      fireEvent.click(screen.getByRole('button', { name: 'Deactivate GRT monthly' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
      await waitFor(() => expect(mocks.templates.deactivate).toHaveBeenCalledWith(10, 0));
      const tRow = await screen.findByText('GRT monthly (moved)', { selector: 'p' }).then((el) => el.closest('li') as HTMLElement);
      expect(within(tRow).getByRole('alert').textContent).toContain('Someone else changed this payment template');
      expect((screen.getByLabelText('Payee') as HTMLSelectElement).value).toBe('');
    });

    it('preserves an existing payee’s template count when "Add new" in the template form returns an already-saved payee', async () => {
      // Server create responses omit active_template_count; the row must keep its count ("1 template").
      const { active_template_count: _omitted, ...existingWithoutCount } = PAYEES[0];
      void _omitted;
      mocks.payees.create.mockResolvedValueOnce({ check_payee: existingWithoutCount, existing: true });
      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
      fireEvent.focus(payeeField);
      await within(dialog).findByRole('option', { name: /Treasurer of Guam/ });
      // Type a spelling that offers "Add new" (e.g. before the list has an alternate spelling) or simulate create returning existing.
      fireEvent.change(payeeField, { target: { value: 'Treasurer of Guam (alias)' } });
      fireEvent.click(within(dialog).getByRole('option', { name: 'Add “Treasurer of Guam (alias)” as a new payee' }));
      await within(dialog).findByText('“Treasurer of Guam” is already a saved payee, so it was selected.');
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      fireEvent.click(screen.getByRole('tab', { name: /Payees/ }));
      expect(within(payeeRow('Treasurer of Guam')).getByText('1 template')).toBeTruthy();
    });

    it('never lets an older overlapping list reload overwrite a newer stale-record recovery version (thread 1)', async () => {
      const extraPayee = payee(4, 'Harbor Supply', { active: false, deactivated_at: '2026-11-03T00:00:00Z', lock_version: 0 });
      setLists({ payees: [...PAYEES, extraPayee] });
      const pendingStale = deferred<unknown>();
      mocks.payees.reactivate.mockImplementation((id: number) => {
        if (id === 3) return Promise.resolve({ check_payee: { ...PAYEES[2], active: true, deactivated_at: null, lock_version: 1 } });
        return pendingStale.promise;
      });

      renderPage();
      await screen.findByText('Treasurer of Guam', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));

      // Start row 4's reactivate (will reject with 409 stale_object v1 after row 3 starts its reload).
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate Harbor Supply' }));

      // Row 3 reactivates and kicks off an older reload carrying row 4 at lock_version 0.
      const slowPayees = deferred<unknown>();
      const slowTemplates = deferred<unknown>();
      mocks.payees.list.mockReturnValueOnce(slowPayees.promise);
      mocks.templates.list.mockReturnValueOnce(slowTemplates.promise);
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
      await screen.findByText('Old Vendor reactivated.');

      // While that reload is in flight, row 4 recovers from a 409 stale_object to lock_version 1.
      await act(async () => {
        pendingStale.reject(stalePayeeConflict(payee(4, 'Harbor Supply (Updated)', { active: false, deactivated_at: '2026-11-03T00:00:00Z', lock_version: 1 })));
        await pendingStale.promise.catch(() => {});
      });
      await screen.findByText('Harbor Supply (Updated)', { selector: 'p' });

      // Now the older reload resolves with row 4 at lock_version 0: row 4 must stay at version 1.
      await act(async () => {
        slowPayees.resolve({ check_payees: [PAYEES[0], PAYEES[1], { ...PAYEES[2], active: true, deactivated_at: null, lock_version: 1 }, extraPayee], can_manage: true });
        slowTemplates.resolve({ check_payment_templates: TEMPLATES, memo_placeholders: [], can_manage: true });
        await Promise.all([slowPayees.promise, slowTemplates.promise]);
      });

      expect(screen.getByText('Harbor Supply (Updated)', { selector: 'p' })).toBeTruthy();
      expect(screen.queryByText('Harbor Supply', { selector: 'p' })).toBeNull();
    });

    it('reconciles affected payee template counts when a stale template moves between payees, and leaves counts unchanged on name-only edits (thread 2)', async () => {
      setLists({ payees: [PAYEES[0], { ...PAYEES[1], active_template_count: 1 }, PAYEES[2]] });
      const renamedOnly = template(10, 'GRT monthly (renamed)', 1, 'Treasurer of Guam', { lock_version: 1 });
      const movedToPower = template(10, 'GRT monthly (moved)', 2, 'Island Power Co', { lock_version: 2 });
      mocks.templates.update
        .mockRejectedValueOnce(staleTemplateConflict(renamedOnly))
        .mockRejectedValueOnce(staleTemplateConflict(movedToPower));

      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
      const dialog = await screen.findByRole('dialog');

      // Name-only stale change keeps Treasurer of Guam at 1 template and Island Power Co at 1 template.
      fireEvent.click(within(dialog).getByRole('button', { name: 'Save changes' }));
      await within(dialog).findByText(/Someone else changed this payment template/);
      fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
      fireEvent.click(screen.getByRole('tab', { name: /Payees/ }));
      expect(within(payeeRow('Treasurer of Guam')).getByText('1 template')).toBeTruthy();
      expect(within(payeeRow('Island Power Co')).getByText('1 template')).toBeTruthy();

      // Now a stale change moves the active template to Island Power Co: counts reconcile immediately.
      fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
      fireEvent.click(await screen.findByRole('button', { name: 'Edit GRT monthly (renamed)' }));
      const dialog2 = await screen.findByRole('dialog');
      fireEvent.click(within(dialog2).getByRole('button', { name: 'Save changes' }));
      await within(dialog2).findByText(/Someone else changed this payment template/);
      fireEvent.click(within(dialog2).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      fireEvent.click(screen.getByRole('tab', { name: /Payees/ }));
      expect(within(payeeRow('Treasurer of Guam')).getByText('0 templates')).toBeTruthy();
      expect(within(payeeRow('Island Power Co')).getByText('2 templates')).toBeTruthy();
      // Deactivating Treasurer of Guam is no longer blocked in the confirmation dialog.
      fireEvent.click(screen.getByRole('button', { name: 'Deactivate Treasurer of Guam' }));
      const confirmDlg = await screen.findByRole('dialog');
      expect((within(confirmDlg).getByRole('button', { name: 'Deactivate' }) as HTMLButtonElement).disabled).toBe(false);
    });

    it('clears the search when a stale row action renames a row out of view, and keeps search when it still matches (thread 3)', async () => {
      const stillMatches = payee(2, 'Island Power North', { default_check_type: 'vendor', lock_version: 1 });
      const renamedAway = payee(2, 'Electricity', { default_check_type: 'vendor', lock_version: 2 });
      mocks.payees.deactivate
        .mockRejectedValueOnce(stalePayeeConflict(stillMatches))
        .mockRejectedValueOnce(stalePayeeConflict(renamedAway));

      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      const search = screen.getByPlaceholderText('Search payees') as HTMLInputElement;
      fireEvent.change(search, { target: { value: 'Island Power' } });

      // Still matches "Island Power" -> search stays intact and alert is visible.
      fireEvent.click(screen.getByRole('button', { name: 'Deactivate Island Power Co' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
      await screen.findByText('Island Power North', { selector: 'p' });
      expect(search.value).toBe('Island Power');
      expect(within(payeeRow('Island Power North')).getByRole('alert')).toBeTruthy();

      // Renamed to "Electricity" (no longer matches "Island Power") -> search clears so row & alert remain visible.
      fireEvent.click(screen.getByRole('button', { name: 'Deactivate Island Power North' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
      await screen.findByText('Electricity', { selector: 'p' });
      expect(search.value).toBe('');
      expect(within(payeeRow('Electricity')).getByRole('alert').textContent).toContain('This attempt was not applied.');
    });

    it('preserves unconfirmed wording and never says "Nothing was saved" on a row-action retry that hits 409 stale_object (thread 4)', async () => {
      const reactivated = payee(3, 'Old Vendor', { active: true, deactivated_at: null, lock_version: 1 });
      mocks.payees.reactivate
        .mockRejectedValueOnce(lostConnection())
        .mockRejectedValueOnce(stalePayeeConflict(reactivated));

      renderPage();
      await screen.findByText('Treasurer of Guam', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
      const firstAlert = await within(payeeRow('Old Vendor')).findByRole('alert');
      expect(firstAlert.textContent).toContain('Payroll couldn’t confirm whether Old Vendor was reactivated.');

      // Retrying sends the old lock_version and gets 409 stale_object: never says "Nothing was saved".
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
      const retryAlert = await within(payeeRow('Old Vendor')).findByRole('alert');
      expect(retryAlert.textContent).toContain('Payroll couldn’t confirm whether the earlier change to this saved payee was saved');
      expect(retryAlert.textContent).toContain('this attempt was not applied');
      expect(retryAlert.textContent).not.toMatch(/Nothing was saved/);
    });

    it('keeps the create dialog open and asks to refresh if "Show in list" targets a record not in the published list snapshot (thread 5)', async () => {
      const created = payee(50, 'Harbor Water Works', { default_check_type: 'vendor' });
      const pendingReactivate = deferred<unknown>();
      mocks.payees.reactivate.mockReturnValueOnce(pendingReactivate.promise);
      mocks.payees.create.mockRejectedValueOnce(lostConnection());

      renderPage();
      await screen.findByText('Treasurer of Guam', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));

      // 1. Start a row reactivation that stays pending while the user opens Add payee.
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));

      // 2. Open the create dialog, submit an unconfirmed create, and start the dialog's Refresh.
      fireEvent.click(screen.getByRole('button', { name: /Add payee/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Name'), { target: { value: 'Harbor Water Works' } });
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add payee' }));
      await within(dialog).findByRole('button', { name: 'Refresh' });

      const dialogPayees = deferred<unknown>();
      const dialogTemplates = deferred<unknown>();
      mocks.payees.list
        .mockReturnValueOnce(dialogPayees.promise)
        .mockRejectedValueOnce(lostConnection());
      mocks.templates.list
        .mockReturnValueOnce(dialogTemplates.promise)
        .mockRejectedValueOnce(lostConnection());

      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));

      // 3. The earlier reactivation resolves and starts a newer reload that supersedes the dialog's request and then fails.
      await act(async () => {
        pendingReactivate.resolve({ check_payee: { ...PAYEES[2], active: true, deactivated_at: null, lock_version: 1 } });
        await pendingReactivate.promise;
      });
      await screen.findByText('Old Vendor reactivated.');

      // 4. The dialog's earlier refresh resolves with the created payee, but its snapshot was superseded and never committed to the page.
      await act(async () => {
        dialogPayees.resolve({ check_payees: [...PAYEES, created], can_manage: true });
        dialogTemplates.resolve({ check_payment_templates: TEMPLATES, memo_placeholders: [], can_manage: true });
        await Promise.all([dialogPayees.promise, dialogTemplates.promise]);
      });

      const status = await within(dialog).findByRole('status');
      fireEvent.click(within(status).getByRole('button', { name: 'Show in list' }));
      // Dialog stays open because the record is not in the displayed list yet.
      expect(screen.getByRole('dialog')).toBeTruthy();
      expect((await within(dialog).findByRole('alert')).textContent).toContain('The list could not be updated with this record. Refresh again before showing it in the list.');
    });

    it('retains earlier unconfirmed create names when the name is changed before Refresh, for both payees and templates (thread 6)', async () => {
      const savedWater = payee(50, 'Harbor Water', { default_check_type: 'vendor' });
      mocks.payees.create.mockRejectedValueOnce(lostConnection()).mockRejectedValueOnce(lostConnection());
      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: /Add payee/ }));
      const payeeDlg = await screen.findByRole('dialog');
      fireEvent.change(within(payeeDlg).getByLabelText('Name'), { target: { value: 'Harbor Water' } });
      fireEvent.click(within(payeeDlg).getByRole('button', { name: 'Add payee' }));
      await within(payeeDlg).findByText(/couldn’t confirm whether the payee was saved/);

      // Change name to "Harbor Power" and lose that attempt too.
      fireEvent.change(within(payeeDlg).getByLabelText('Name'), { target: { value: 'Harbor Power' } });
      fireEvent.click(within(payeeDlg).getByRole('button', { name: 'Add payee' }));
      await within(payeeDlg).findByRole('button', { name: 'Refresh' });

      // Refresh finds "Harbor Water" saved and "Harbor Power" missing: both are reported.
      setLists({ payees: [...PAYEES, savedWater] });
      fireEvent.click(within(payeeDlg).getByRole('button', { name: 'Refresh' }));
      const pStatus = await within(payeeDlg).findByRole('status');
      expect(pStatus.textContent).toContain('“Harbor Water” is already saved in Payees.');
      expect(pStatus.textContent).toContain('No saved payee named “Harbor Power” was found.');
      fireEvent.click(within(payeeDlg).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      // Same rule for templates.
      const savedTpl = template(60, 'Water bill', 2, 'Island Power Co', { check_type: 'vendor' });
      mocks.templates.create.mockRejectedValueOnce(lostConnection()).mockRejectedValueOnce(lostConnection());
      fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const tplDlg = await screen.findByRole('dialog');
      fireEvent.change(within(tplDlg).getByLabelText('Template name'), { target: { value: 'Water bill' } });
      const payeeField = within(tplDlg).getByRole('combobox', { name: 'Payee' });
      fireEvent.focus(payeeField);
      fireEvent.click(await within(tplDlg).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(within(tplDlg).getByRole('button', { name: 'Add template' }));
      await within(tplDlg).findByText(/couldn’t confirm whether the template was saved/);

      fireEvent.change(within(tplDlg).getByLabelText('Template name'), { target: { value: 'Power bill 2' } });
      fireEvent.click(within(tplDlg).getByRole('button', { name: 'Add template' }));
      await within(tplDlg).findByRole('button', { name: 'Refresh' });

      setLists({ payees: [...PAYEES, savedWater], templates: [...TEMPLATES, savedTpl] });
      fireEvent.click(within(tplDlg).getByRole('button', { name: 'Refresh' }));
      const tStatus = await within(tplDlg).findByRole('status');
      expect(tStatus.textContent).toContain('“Water bill” is already saved in Templates.');
      expect(tStatus.textContent).toContain('No saved template named “Power bill 2” was found.');
    });

    it('recalculates active_template_count from mergedTemplates on reload even when a kept newer payee holds an old count', async () => {
      const harborPayee = payee(4, 'Harbor Supply', { active: false, deactivated_at: '2026-11-03T00:00:00Z', active_template_count: 0, lock_version: 0 });
      setLists({ payees: [...PAYEES, harborPayee] });
      const pendingStale = deferred<unknown>();
      mocks.payees.reactivate.mockImplementation((id: number) => {
        if (id === 3) return Promise.resolve({ check_payee: { ...PAYEES[2], active: true, deactivated_at: null, lock_version: 1 } });
        return pendingStale.promise;
      });

      renderPage();
      await screen.findByText('Treasurer of Guam', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));

      // Start row 4's reactivate, then reactivate row 3 to trigger a reload carrying a new template for row 4.
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate Harbor Supply' }));
      const slowPayees = deferred<unknown>();
      const slowTemplates = deferred<unknown>();
      mocks.payees.list.mockReturnValueOnce(slowPayees.promise);
      mocks.templates.list.mockReturnValueOnce(slowTemplates.promise);
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate Old Vendor' }));
      await screen.findByText('Old Vendor reactivated.');

      // Row 4 recovers to lock_version 1 with an old active_template_count of 0 while the reload is in flight.
      await act(async () => {
        pendingStale.reject(stalePayeeConflict(payee(4, 'Harbor Supply (Updated)', { active: true, deactivated_at: null, active_template_count: 0, lock_version: 1 })));
        await pendingStale.promise.catch(() => {});
      });
      await screen.findByText('Harbor Supply (Updated)', { selector: 'p' });
      expect(within(payeeRow('Harbor Supply (Updated)')).getByText('0 templates')).toBeTruthy();

      // Reload resolves with row 4 at older lock_version 0 (so the kept v1 payee wins) and a new active template for row 4 (no template preserved from current).
      const harborTemplate = template(40, 'Harbor monthly', 4, 'Harbor Supply (Updated)', { check_type: 'vendor', lock_version: 0 });
      await act(async () => {
        slowPayees.resolve({
          check_payees: [PAYEES[0], PAYEES[1], { ...PAYEES[2], active: true, deactivated_at: null, lock_version: 1 }, harborPayee],
          can_manage: true,
        });
        slowTemplates.resolve({
          check_payment_templates: [...TEMPLATES, harborTemplate],
          memo_placeholders: [],
          can_manage: true,
        });
        await Promise.all([slowPayees.promise, slowTemplates.promise]);
      });

      // The kept v1 payee keeps its newer name AND updates its active_template_count from mergedTemplates.
      expect(within(payeeRow('Harbor Supply (Updated)')).getByText('1 template')).toBeTruthy();
    });

    it('keeps the template create dialog open and asks to refresh if "Show in list" targets a template not in the published list snapshot', async () => {
      const created = template(70, 'Harbor water bill', 2, 'Island Power Co', { check_type: 'vendor' });
      const pendingReactivate = deferred<unknown>();
      mocks.templates.reactivate.mockReturnValueOnce(pendingReactivate.promise);
      mocks.templates.create.mockRejectedValueOnce(lostConnection());

      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Show deactivated' }));

      // 1. Start a template row reactivation that stays pending while the user opens Add template.
      fireEvent.click(screen.getByRole('button', { name: 'Reactivate GRT quarterly (old)' }));

      // 2. Open the template create dialog, submit an unconfirmed create, and start Refresh.
      fireEvent.click(screen.getByRole('button', { name: /Add template/ }));
      const dialog = await screen.findByRole('dialog');
      fireEvent.change(within(dialog).getByLabelText('Template name'), { target: { value: 'Harbor water bill' } });
      const payeeField = within(dialog).getByRole('combobox', { name: 'Payee' });
      fireEvent.focus(payeeField);
      fireEvent.click(await within(dialog).findByRole('option', { name: /Island Power Co/ }));
      fireEvent.click(within(dialog).getByRole('button', { name: 'Add template' }));
      await within(dialog).findByRole('button', { name: 'Refresh' });

      const dialogPayees = deferred<unknown>();
      const dialogTemplates = deferred<unknown>();
      mocks.payees.list
        .mockReturnValueOnce(dialogPayees.promise)
        .mockRejectedValueOnce(lostConnection());
      mocks.templates.list
        .mockReturnValueOnce(dialogTemplates.promise)
        .mockRejectedValueOnce(lostConnection());

      fireEvent.click(within(dialog).getByRole('button', { name: 'Refresh' }));

      // 3. The earlier reactivation resolves and starts a newer reload that supersedes the dialog's request and then fails.
      await act(async () => {
        pendingReactivate.resolve({ check_payment_template: { ...TEMPLATES[2], active: true, deactivated_at: null, lock_version: 1 } });
        await pendingReactivate.promise;
      });
      await screen.findByText('GRT quarterly (old) reactivated.');

      // 4. The dialog's earlier refresh resolves with the created template, but its snapshot was never committed.
      await act(async () => {
        dialogPayees.resolve({ check_payees: PAYEES, can_manage: true });
        dialogTemplates.resolve({ check_payment_templates: [...TEMPLATES, created], memo_placeholders: [], can_manage: true });
        await Promise.all([dialogPayees.promise, dialogTemplates.promise]);
      });

      const status = await within(dialog).findByRole('status');
      fireEvent.click(within(status).getByRole('button', { name: 'Show in list' }));
      expect(screen.getByRole('dialog')).toBeTruthy();
      expect((await within(dialog).findByRole('alert')).textContent).toContain('The list could not be updated with this record. Refresh again before showing it in the list.');
    });

    it('clears the template search when a stale row action renames a template out of view, and keeps search when it still matches', async () => {
      const stillMatches = template(10, 'GRT monthly (revised)', 1, 'Treasurer of Guam', { lock_version: 1 });
      const renamedAway = template(10, 'Utilities monthly', 2, 'Island Power Co', {
        check_type: 'vendor',
        payment_period_type: 'none',
        memo_pattern: 'Monthly utilities',
        memo_example: 'Monthly utilities',
        default_description: 'Utilities',
        lock_version: 2,
      });
      mocks.templates.deactivate
        .mockRejectedValueOnce(staleTemplateConflict(stillMatches))
        .mockRejectedValueOnce(staleTemplateConflict(renamedAway));

      renderPage('/checks-payments/saved-payees?view=templates');
      await screen.findByText('GRT monthly');
      const search = screen.getByLabelText('Search templates') as HTMLInputElement;
      fireEvent.change(search, { target: { value: 'GRT' } });

      // Still matches "GRT" -> search stays intact and row warning is visible.
      fireEvent.click(screen.getByRole('button', { name: 'Deactivate GRT monthly' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
      const row1 = await screen.findByText('GRT monthly (revised)', { selector: 'p' }).then((el) => el.closest('li') as HTMLElement);
      expect(search.value).toBe('GRT');
      expect(within(row1).getByRole('alert')).toBeTruthy();

      // Renamed and moved so it no longer matches "GRT" -> search clears so the row and its warning remain visible.
      fireEvent.click(screen.getByRole('button', { name: 'Deactivate GRT monthly (revised)' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
      const row2 = await screen.findByText('Utilities monthly', { selector: 'p' }).then((el) => el.closest('li') as HTMLElement);
      expect(search.value).toBe('');
      expect(within(row2).getByRole('alert').textContent).toContain('This attempt was not applied.');
    });

    it('keeps unconfirmed wording instead of blaming someone else when a row-toggle 409 follows an unconfirmed edit-form save', async () => {
      const editedPayee = payee(2, 'Island Power Co (edited)', { default_check_type: 'vendor', lock_version: 1 });
      mocks.payees.update.mockRejectedValueOnce(lostConnection());
      mocks.payees.deactivate.mockRejectedValueOnce(stalePayeeConflict(editedPayee));

      renderPage();
      await screen.findByText('Island Power Co', { selector: 'p' });
      fireEvent.click(screen.getByRole('button', { name: 'Edit Island Power Co' }));
      const payeeDlg = await screen.findByRole('dialog');
      fireEvent.click(within(payeeDlg).getByRole('button', { name: 'Save changes' }));
      await within(payeeDlg).findByText(/couldn’t confirm whether the payee was saved/);

      // Cancel triggers reload, which fails so the row stays on lock_version 0.
      mocks.payees.list.mockRejectedValueOnce(lostConnection());
      mocks.templates.list.mockRejectedValueOnce(lostConnection());
      fireEvent.click(within(payeeDlg).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      // Row toggle hits 409 stale_object (caused by the user's own earlier unconfirmed edit).
      fireEvent.click(screen.getByRole('button', { name: 'Deactivate Island Power Co' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
      const pRow = await screen.findByText('Island Power Co (edited)', { selector: 'p' }).then((el) => el.closest('li') as HTMLElement);
      const pAlert = within(pRow).getByRole('alert').textContent ?? '';
      expect(pAlert).toContain('Payroll couldn’t confirm whether the earlier change to this saved payee was saved');
      expect(pAlert).not.toContain('Someone else changed');

      // Same rule for templates.
      const editedTemplate = template(10, 'GRT monthly (edited)', 1, 'Treasurer of Guam', { lock_version: 1 });
      mocks.templates.update.mockRejectedValueOnce(lostConnection());
      mocks.templates.deactivate.mockRejectedValueOnce(staleTemplateConflict(editedTemplate));

      fireEvent.click(screen.getByRole('tab', { name: /Templates/ }));
      await screen.findByText('GRT monthly');
      fireEvent.click(screen.getByRole('button', { name: 'Edit GRT monthly' }));
      const tplDlg = await screen.findByRole('dialog');
      fireEvent.click(within(tplDlg).getByRole('button', { name: 'Save changes' }));
      await within(tplDlg).findByText(/couldn’t confirm whether the template was saved/);

      mocks.payees.list.mockRejectedValueOnce(lostConnection());
      mocks.templates.list.mockRejectedValueOnce(lostConnection());
      fireEvent.click(within(tplDlg).getByRole('button', { name: 'Cancel' }));
      await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

      fireEvent.click(screen.getByRole('button', { name: 'Deactivate GRT monthly' }));
      fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Deactivate' }));
      const tRow = await screen.findByText('GRT monthly (edited)', { selector: 'p' }).then((el) => el.closest('li') as HTMLElement);
      const tAlert = within(tRow).getByRole('alert').textContent ?? '';
      expect(tAlert).toContain('Payroll couldn’t confirm whether the earlier change to this payment template was saved');
      expect(tAlert).not.toContain('Someone else changed');
    });
  });
});
