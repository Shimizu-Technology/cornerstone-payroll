// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CatchUpMenu, CheckCatchUpLink } from '@/components/checks/CheckCatchUpLink';
import { guamBusinessDate } from '@/lib/payrollBusinessDate';
import CheckCatchUp from './CheckCatchUp';

const company = { id: 7, organization_id: 4, name: 'Demo data', demo: true, final_pay_rehearsal_enabled: true, test_workspace: false };
let allowed = true;
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompany: company, activeCompanyId: company.id }),
}));
vi.mock('@/contexts/AuthContext', () => ({
  useOptionalAuth: () => ({ user: { organization_id: 4 }, hasCapability: (key: string) => allowed && key === 'catch_up_checks' }),
}));

const before = { amount: '120.35', check_type: 'vendor', payable_to: 'Demo vendor', check_number: '005', created_at: '2024-12-31T16:00:00Z' };
const row = { id: 1, before, assumed_date: '2025-01-01', original_date: '2024-12-28', original_year: 2024, date_conflict: true, year_change: true, collisions: [] };
const match = { id: 18, check_number: '5', payee: 'Payroll recipient', end_date: '2024-12-15', net_pay: '400' };
const draft = { id: 20, cutoff: '2025-01-02', rows: [row] };
const saved = { ...draft, id: 21, rows: [{ ...row, decision: { assumed_date: '2025-01-02' } }] };
const record = { id: 42, non_employee_check_id: 1, confirmed_by: 'staff', note: 'Paper log', assumed_date: '2025-01-02', created_at: '2025-01-03T00:00:00Z' };
const json = (data: unknown, status = 200) => new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
const request = vi.fn<(url: string, options: RequestInit) => Promise<Response>>();
const posts = () => request.mock.calls.filter(([, options]) => options.method === 'POST')
  .map(([url, options]) => [new URL(url).pathname.split('/check_catch_ups/')[1], JSON.parse(String(options.body))]);

beforeEach(() => {
  request.mockReset().mockImplementation(async () => json({ check_catch_ups: [] }));
  vi.stubGlobal('fetch', request);
});
afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  allowed = true;
  Object.assign(company, { id: 7, organization_id: 4, demo: true, final_pay_rehearsal_enabled: true, test_workspace: false });
});

function page(path = '/') {
  return <MemoryRouter initialEntries={[path]}>
    <CheckCatchUpLink />
    <Routes>
      <Route path="/" element={<CheckCatchUp />} />
      <Route path="/checks-payments" element={<p>Payments only</p>} />
    </Routes>
  </MemoryRouter>;
}
const button = (name: string) => screen.getByRole<HTMLButtonElement>('button', { name });
const click = (name: string) => fireEvent.click(button(name));
const change = (label: string | RegExp, value: string) => fireEvent.change(screen.getByLabelText(label), { target: { value } });

async function openPreview(preview: unknown = draft) {
  const view = render(page());
  await screen.findByText('No catch-ups yet.');
  request.mockResolvedValueOnce(json(preview, 201));
  change(/Cutoff date/, draft.cutoff);
  click('Build preview');
  await screen.findByText(/2 of 3/);
  return view;
}

async function confirm() {
  await openPreview();
  click('Select all');
  change(/Paid date for/, '2025-01-02');
  request.mockResolvedValueOnce(json(saved, 201));
  click('Save selection');
  await screen.findByText(/3 of 3/);
}

it.each(['missing capability', 'legacy demo', 'practice copy', 'other organization'])('hides the link and blocks direct access for %s', async mode => {
  allowed = mode !== 'missing capability';
  company.test_workspace = mode === 'practice copy';
  company.demo = !company.test_workspace;
  company.final_pay_rehearsal_enabled = mode !== 'legacy demo';
  if (mode === 'other organization') company.organization_id = 6;
  render(page());
  await screen.findByText('Payments only');
  expect(screen.queryByRole('link')).toBeNull();
  expect(request).not.toHaveBeenCalled();
});

it('defaults to Guam today, refuses invalid cutoffs and shows an empty preview', async () => {
  company.demo = false;
  company.final_pay_rehearsal_enabled = false;
  render(page());
  await screen.findByText('No catch-ups yet.');
  expect(screen.getByLabelText<HTMLInputElement>(/Cutoff date/).value).toBe(guamBusinessDate());
  for (const date of ['', '1999-12-31', '2999-01-01']) {
    change(/Cutoff date/, date);
    expect(button('Build preview').disabled).toBe(true);
  }
  change(/Cutoff date/, '2000-01-01');
  request.mockResolvedValueOnce(json({ ...draft, rows: [] }));
  click('Build preview');
  await screen.findByText(/No payments found/);
  expect(screen.queryByText('Save selection')).toBeNull();
});

it('keeps excluded and same-amount matches out, validates FIT, separate checks and each edited 1099 year', async () => {
  await openPreview({ ...draft, rows: [
    { ...row, tax_year_1099: 2025 },
    { ...row, id: 2, before: { ...before, check_number: '007', check_type: 'tax_deposit' },
      collision: 'separate_instrument_required', collisions: [{ ...match, check_number: '7' }], link: 'new', pay_period_id: 3, end_date: '2024-12-15' },
    { ...row, id: 3, collision: 'supersede_only', collisions: [{ ...match, net_pay: before.amount }] },
    { ...row, id: 4, exclusion: 'paid' },
  ] });
  expect(screen.getByText(/Review for supersession/)).toBeTruthy();
  expect(screen.getByText('Already paid.')).toBeTruthy();
  expect(screen.getByText('Link FIT to payroll ending Dec 15, 2024.')).toBeTruthy();
  expect(screen.getByText(/Same check number as payroll check #7/)).toBeTruthy();
  expect(screen.getAllByText('Created Jan 1, 2025')).toHaveLength(4);
  expect(screen.getAllByRole('checkbox', { name: /Select/ })).toHaveLength(2);
  click('Select all');
  expect(screen.getByText(/2 of 2 selected · \$240.70/)).toBeTruthy();
  click('Select none');
  expect(button('Save selection').disabled).toBe(true);
  click('Select all');
  fireEvent.click(screen.getByLabelText(/Approve 2025/));
  change(/date for #005/, '2024-12-28');
  expect(screen.getByLabelText<HTMLInputElement>(/Approve 2024/).checked).toBe(false);
  expect(screen.getAllByText(/Year changes/)).toHaveLength(1);
  fireEvent.click(screen.getByLabelText(/Approve 2024/));
  fireEvent.click(screen.getByLabelText(/This is a separate/));
  change(/Reason for separate/, '  ');
  expect(button('Save selection').disabled).toBe(true);
  change(/Reason for separate/, 'Different stock');
  for (const date of ['', '1999-12-31', '2999-01-01', '2024-12-14']) {
    change(/date for #007/, date);
    expect(button('Save selection').disabled).toBe(true);
  }
  change(/date for #007/, '2024-12-15');
  request.mockResolvedValueOnce(json({ error: 'Only the proposed FIT payroll can be linked' }, 422));
  click('Save selection');
  await screen.findByText('Only the proposed FIT payroll can be linked');
  expect(posts()[1]).toEqual(['save_preview', { preview_id: 20, selections: [
    { id: 1, assumed_date: '2024-12-28', approve_1099: true, separate_instrument: false, separate_reason: '' },
    { id: 2, assumed_date: '2024-12-15', approve_1099: false, separate_instrument: true, separate_reason: 'Different stock', pay_period_id: 3 },
  ] }]);
});

it('names each decision by check and describes it with only its own unresolved issue', async () => {
  await openPreview({ ...draft, rows: ['005', '006'].map((check_number, index) => ({
    ...row, id: index + 1, before: { ...before, check_number }, tax_year_1099: 2025,
    collision: 'separate_instrument_required', collisions: [{ ...match, check_number }],
  })) });
  click('Select all');
  const approve = screen.getByRole('checkbox', { name: 'Approve 2025 1099-NEC amount of $120.35 for #005', description: 'Approve the 1099 effect.' });
  fireEvent.click(approve);
  const description = 'Confirm a separate check and explain why.';
  const separate = screen.getByRole('checkbox', { name: 'This is a separate check for #005', description });
  const reason = screen.getByRole('textbox', { name: 'Reason for separate check #005', description });
  const date = screen.getByLabelText('Paid date for #005');
  expect(date.getAttribute('aria-describedby')).toBe(reason.getAttribute('aria-describedby'));
  fireEvent.click(separate);
  fireEvent.change(reason, { target: { value: 'Different stock' } });
  expect(reason.hasAttribute('aria-describedby')).toBe(false);
  expect(screen.getByRole('checkbox', { name: /Approve .*#006/, description: 'Approve the 1099 effect.' })).toBeTruthy();
});

describe('a check just saved on Payments', () => {
  const fit = { ...row, id: 9, before: { ...before, check_number: '4410', check_type: 'tax_deposit', payable_to: 'Treasurer of Guam' },
    assumed_date: '2025-01-02', original_date: '2024-12-30', link: 'existing', pay_period_id: 3, end_date: '2024-12-15' };
  const openSaved = async (rows: unknown[]) => {
    render(page('/?payment=9'));
    expect(await screen.findByText(/^Your check is saved\./)).toBeTruthy();
    request.mockResolvedValueOnce(json({ ...draft, rows }, 201));
    click('Build preview');
    await screen.findByText(/2 of 3/);
  };

  it('starts picked, first, on the paid date entered', async () => {
    await openSaved([row, fit]);
    const boxes = screen.getAllByRole<HTMLInputElement>('checkbox', { name: /^Select/ });
    expect(boxes.map((box) => [box.getAttribute('aria-label'), box.checked])).toEqual([['Select #4410', true], ['Select #005', false]]);
    expect(screen.getByLabelText<HTMLInputElement>('Paid date for #4410').value).toBe('2024-12-30');
    expect(screen.queryByRole('alert')).toBeNull();
    request.mockResolvedValueOnce(json(saved, 201));
    click('Save selection');
    await screen.findByText(/3 of 3/);
    expect(posts()[1]).toEqual(['save_preview', { preview_id: 20, selections: [
      { id: 9, assumed_date: '2024-12-30', approve_1099: false, separate_instrument: false, separate_reason: '', pay_period_id: 3 }] }]);
  });

  it('says nothing about a check saved for another client', async () => {
    render(page('/?payment=9&company=999'));
    await screen.findByRole('button', { name: 'Build preview' });
    expect(screen.queryByText(/^Your check is saved\./)).toBeNull();
    request.mockResolvedValueOnce(json({ ...draft, rows: [row] }, 201));
    click('Build preview');
    await screen.findByText(/2 of 3/);
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('says a check waits for its payroll’s hold, and links to it', async () => {
    await openPreview({ ...draft, rows: [{ ...row, before: { ...before, company_id: 7 }, exclusion: 'payroll_on_hold', pay_period_id: 3 }] });
    expect(screen.getByText('Its payroll is on hold. Clear the hold, then build a new preview.')).toBeTruthy();
    expect(screen.getByRole('link', { name: /^Open the pay run holding/ }).getAttribute('href')).toBe('/companies/7/pay-runs/3/work#payroll-source-freshness');
  });

  it('says why when it can’t be marked paid here, and links back to it', async () => {
    await openSaved([row, { ...fit, exclusion: 'competing_proof' }]);
    const alert = screen.getByRole('alert');
    expect(alert.textContent).toContain('can’t be marked paid here');
    expect(alert.textContent).toContain('Another payment record for this payroll needs review.');
    expect(screen.getByRole('link', { name: 'Open the payment' }).getAttribute('href')).toBe('/checks-payments?tab=payments&payment=9');
    expect(screen.getByRole<HTMLInputElement>('checkbox', { name: 'Select #005' }).checked).toBe(false);
  });
});

it('moves focus to each new step heading, including when going back and changing cutoff', async () => {
  await openPreview();
  expect(document.activeElement).toBe(screen.getByRole('heading', { name: /2 of 3/ }));
  click('Select all');
  request.mockResolvedValueOnce(json(saved));
  click('Save selection');
  expect(await screen.findByRole('heading', { name: /3 of 3/ })).toBe(document.activeElement);
  click('Back to review');
  expect(document.activeElement).toBe(screen.getByRole('heading', { name: /2 of 3/ }));
  click('Change cutoff');
  expect(document.activeElement).toBe(screen.getByRole('heading', { name: /1 of 3/ }));
  await screen.findByText('No catch-ups yet.');
});

it('uses the saved id and date, requires confirmation and a note and links each executed payment', async () => {
  await confirm();
  expect(screen.getByText(/Paid Jan 2, 2025/)).toBeTruthy();
  // The date the person entered is the paid date, not a guess.
  expect(screen.queryByText(/Assumed paid/)).toBeNull();
  expect(button('Mark as paid').disabled).toBe(true);
  change('Who confirmed?', 'staff');
  change(/Confirmation note/, '    ');
  expect(button('Mark as paid').disabled).toBe(true);
  change(/Confirmation note/, ' Paper log ');
  request.mockResolvedValueOnce(json({ records: [record] }, 201));
  click('Mark as paid');
  expect((await screen.findByRole('link', { name: /#005/ })).getAttribute('href')).toBe('/checks-payments?tab=payments&payment=1');
  const result = screen.getByRole('heading', { level: 2, name: 'Recorded 1 payment as paid' });
  expect(document.activeElement).toBe(result);
  expect(screen.getByRole('status', { name: 'Catch-up result' }).textContent).toContain('Recorded 1 payment as paid');
  click('Start another catch-up');
  expect(document.activeElement).toBe(screen.getByRole('heading', { name: /1 of 3/ }));
  await screen.findByText('No catch-ups yet.');
  expect(posts()[0]).toEqual(['preview', { cutoff: draft.cutoff }]);
  expect(posts()[2]).toEqual(['execute', { preview_id: 21, confirmed_by: 'staff', note: 'Paper log' }]);
  for (const [, options] of request.mock.calls) expect(new Headers(options.headers).get('X-Company-Id')).toBe('7');
});

it('keeps edits on back but resets the workflow when the company changes', async () => {
  const view = await openPreview();
  click('Select all');
  change(/date for #005/, '2025-01-02');
  request.mockResolvedValueOnce(json(saved));
  click('Save selection');
  await screen.findByText(/3 of 3/);
  click('Back to review');
  expect(screen.getByLabelText<HTMLInputElement>(/date for #005/).value).toBe('2025-01-02');
  company.id = 9;
  view.rerender(page());
  await screen.findByText('No catch-ups yet.');
  expect(screen.queryByText('Demo vendor')).toBeNull();
});

it.each(['save', 'execute'])('blocks stale %s and rebuilds with no previous selection', async step => {
  if (step === 'save') {
    await openPreview();
    click('Select all');
  } else {
    await confirm();
    change('Who confirmed?', 'client');
    change(/Confirmation note/, 'Verified');
  }
  request.mockResolvedValueOnce(json({ error: 'The checks or payroll changed. Review a new preview.' }, 409));
  const action = step === 'save' ? 'Save selection' : 'Mark as paid';
  click(action);
  await screen.findByText(/checks or payroll changed/);
  expect(button(action).disabled).toBe(true);
  request.mockResolvedValueOnce(json({ error: 'Preview unavailable' }, 422));
  click('Build a new preview');
  await screen.findByText('Preview unavailable');
  expect(button(action).disabled).toBe(true);
  if (step === 'execute') expect(button('Back to review').disabled).toBe(true);
  request.mockResolvedValueOnce(json({ ...draft, id: 33 }));
  click('Build a new preview');
  await screen.findByText(/0 of 1 selected/);
  expect(document.activeElement).toBe(screen.getByRole('heading', { name: /2 of 3/ }));
  click('Select all');
  expect(button('Save selection').disabled).toBe(false);
  expect(posts().at(-1)).toEqual(['preview', { cutoff: draft.cutoff }]);
});

it('offers refresh instead of rebuilding after an organization transfer', async () => {
  render(page());
  await screen.findByText('No catch-ups yet.');
  request.mockResolvedValueOnce(json({ code: 'organization_changed', error: 'Refresh and retry' }, 409));
  click('Build preview');
  await screen.findByRole('button', { name: 'Refresh and retry' });
  expect(button('Build preview').disabled).toBe(true);
  expect(screen.queryByText('Build a new preview')).toBeNull();
});

it('loads current history and keeps a refused reversal open until a valid reversal succeeds', async () => {
  request.mockResolvedValueOnce(json({ check_catch_ups: [{ ...record, payment: before }] }));
  render(page());
  await screen.findByText('Reverse catch-up');
  click('Reverse catch-up');
  expect(document.activeElement).toBe(screen.getByLabelText(/Reversal reason/));
  expect(screen.getByText(/Confirmed by Staff/)).toBeTruthy();
  change(/Reversal reason/, ' ');
  expect(button('Confirm reversal').disabled).toBe(true);
  click('Cancel');
  expect(document.activeElement).toBe(button('Reverse catch-up'));
  click('Reverse catch-up');
  change(/Reversal reason/, ' Wrong check ');
  request.mockResolvedValueOnce(json({ error: 'Cannot reverse a reconciled check' }, 422));
  click('Confirm reversal');
  await screen.findByText('Cannot reverse a reconciled check');
  request.mockResolvedValueOnce(json({ ...record, reversed_at: record.created_at, reversal_reason: 'Wrong check' }));
  click('Confirm reversal');
  await waitFor(() => expect(screen.getAllByRole('status').some(node => node.textContent?.includes('Reversed Jan 3, 2025 · Wrong check'))).toBe(true));
  expect(posts().at(-1)).toEqual(['42/reverse', { reason: 'Wrong check' }]);
  expect(screen.queryByText('Reverse catch-up')).toBeNull();
});

it('keeps a reversed catch-up in the history after a reload, marked Reversed', async () => {
  const reversed = { ...record, id: 41, reversed_at: '2025-01-04T00:00:00Z', reversal_reason: 'Wrong check', payment: before };
  request.mockResolvedValueOnce(json({ check_catch_ups: [{ ...record, payment: before }, reversed] }));
  render(page());
  await screen.findAllByText('Reversed');
  const [historyRequest] = request.mock.calls[0];
  expect(new URL(historyRequest).pathname).toMatch(/\/admin\/check_catch_ups$/);
  const items = screen.getAllByRole('listitem');
  expect(items).toHaveLength(2);
  // The current one can still be reversed; the reversed one is marked and can't.
  expect(items[0].textContent).not.toContain('Reversed');
  expect(items[0].querySelector('button')?.textContent).toBe('Reverse catch-up');
  expect(items[1].textContent).toContain('Reversed Jan 4, 2025 · Wrong check');
  expect(items[1].querySelector('button')).toBeNull();
  expect(screen.getByText(/Reversed catch-ups stay listed/)).toBeTruthy();
  expect(screen.queryByText(/until you change steps or reload/)).toBeNull();
  for (const link of screen.getAllByRole('link', { name: /#005/ })) expect(link.getAttribute('href')).toBe('/checks-payments?tab=payments&payment=1');
});

it('qualifies a history date that may never have been checked, and says only "Date recorded" when it cannot tell', async () => {
  const kept = { ...record, id: 43, assumed_date: '2025-01-01', default_date: '2025-01-01', payment: before };
  const entered = { ...record, id: 44, assumed_date: '2025-01-02', default_date: '2025-01-01', payment: before };
  const unknown = { ...record, id: 45, assumed_date: '2025-01-05', payment: before };
  request.mockResolvedValueOnce(json({ check_catch_ups: [kept, entered, unknown] }));
  render(page());
  await screen.findAllByText('Reverse catch-up');
  const items = screen.getAllByRole('listitem');
  // Still the default, the day the check was created: maybe never checked.
  expect(items[0].textContent).toContain('Paid Jan 1, 2025 (assumed: the day the check was created) · Recorded');
  // Changed from the default: a person entered it.
  expect(items[1].textContent).toContain('Paid Jan 2, 2025 · Recorded');
  expect(items[1].textContent).not.toContain('assumed');
  // No default to compare with: only the date that was recorded.
  expect(items[2].textContent).toContain('Date recorded Jan 5, 2025 · Recorded');
});

it('qualifies a paid date left on the creation day when confirming', async () => {
  await openPreview();
  click('Select all');
  request.mockResolvedValueOnce(json({ ...saved, rows: [{ ...row, decision: { assumed_date: row.assumed_date } }] }));
  click('Save selection');
  await screen.findByRole('heading', { name: /3 of 3/ });
  expect(screen.getByText(/Paid Jan 1, 2025 \(assumed: the day the check was created\)/)).toBeTruthy();
});

it('says paid dates start on the creation day and asks for the real one, not that they cannot go earlier', async () => {
  await openPreview();
  expect(screen.getByText(/Each paid date starts as the day the check was created in Guam. Change it to the day the check was actually paid/)).toBeTruthy();
  expect(screen.queryByText(/start on the day/)).toBeNull();
  expect(screen.queryByLabelText(/Assumed paid date/)).toBeNull();
});

it('puts Catch up past payments under the Payments tab\u2019s More menu, for firm admins only', () => {
  const view = render(<MemoryRouter><CatchUpMenu /></MemoryRouter>);
  const more = screen.getByRole('button', { name: 'More' });
  expect(more.getAttribute('aria-expanded')).toBe('false');
  fireEvent.click(more);
  expect(more.getAttribute('aria-expanded')).toBe('true');
  const item = screen.getByRole('menuitem', { name: 'Catch up past payments' });
  expect(item.getAttribute('href')).toBe('/checks-payments/catch-up');
  // Opening moves focus into the menu; Escape returns it to More.
  expect(document.activeElement).toBe(item);
  fireEvent.keyDown(item, { key: 'Escape' });
  expect(screen.queryByRole('menu')).toBeNull();
  expect(document.activeElement).toBe(more);
  // ArrowDown on More opens it too; a press outside closes it without moving focus back.
  fireEvent.keyDown(more, { key: 'ArrowDown' });
  expect(document.activeElement).toBe(screen.getByRole('menuitem', { name: 'Catch up past payments' }));
  fireEvent.pointerDown(document.body);
  expect(screen.queryByRole('menu')).toBeNull();
  expect(document.activeElement).not.toBe(more);
  view.unmount();

  allowed = false;
  render(<MemoryRouter><CatchUpMenu /></MemoryRouter>);
  expect(screen.queryByRole('button', { name: 'More' })).toBeNull();
});

it.each([
  ['left on the creation day', '2025-01-01', 'Paid Jan 1, 2025 (assumed: the day the check was created) · Recorded'],
  ['changed by a person', '2025-01-02', 'Paid Jan 2, 2025 · Recorded'],
])('words the receipt right after saving the same as after a reload, for a date %s', async (_, paid, words) => {
  await openPreview();
  click('Select all');
  change(/Paid date for/, paid);
  request.mockResolvedValueOnce(json({ ...saved, rows: [{ ...row, decision: { assumed_date: paid } }] }, 201));
  click('Save selection');
  await screen.findByRole('heading', { name: /3 of 3/ });
  change('Who confirmed?', 'staff');
  change(/Confirmation note/, 'Paper log');
  // The execute response carries the same default date the history does.
  request.mockResolvedValueOnce(json({ records: [{ ...record, assumed_date: paid, default_date: '2025-01-01' }] }, 201));
  click('Mark as paid');
  const heading = await screen.findByRole('heading', { level: 2, name: 'Recorded 1 payment as paid' });
  const receipt = heading.closest('div')!;
  expect(receipt.textContent).toContain(words);
  expect(receipt.textContent).not.toContain('Date recorded');
  if (paid !== '2025-01-01') expect(receipt.textContent).not.toContain('assumed');
});
