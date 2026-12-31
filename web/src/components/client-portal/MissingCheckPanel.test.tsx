// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { PayrollItem } from '@/types';
import { MissingCheckPanel } from './MissingCheckPanel';
import { clearAllDrafts, readDraft, writeDraft, EMPTY_DRAFT } from './messageDrafts';

const auth = vi.hoisted(() => ({ isClientViewer: false, entitlements: undefined as unknown }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ user: { id: 7 }, ...auth }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 3, activeOrganizationName: 'Tasa Bookkeeping' }) }));

const contact = vi.hoisted(() => ({ value: null as null | Record<string, string | null> }));
vi.mock('@/hooks/useFirmContact', () => ({ useFirmContact: () => ({ ready: true, contact: contact.value }) }));

// Jan 2, 2027 in Guam, after the Dec 31 payday.
beforeEach(() => {
  auth.isClientViewer = false;
  auth.entitlements = undefined;
  contact.value = null;
  clearAllDrafts();
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date('2027-01-02T00:00:00Z'));
});
afterEach(() => { cleanup(); vi.useRealTimers(); });

const line = (id: number, name: string, extra: Partial<PayrollItem>): PayrollItem =>
  ({ id, employee_name: name, effective_check_date: '2026-12-31', ...extra }) as PayrollItem;

const payday = {
  pay_date: '2026-12-31',
  start_date: '2026-12-14',
  end_date: '2026-12-27',
  payroll_items: [
    line(1, 'Mia Sample', { payment_method: 'paper_check' }),
    line(2, 'Leo Example', { payment_method: 'direct_deposit' }),
    line(3, 'Ana Voided', { payment_method: 'paper_check', check_state: 'voided' }),
    line(4, 'Kai Replaced', { payment_method: 'paper_check', check_state: 'replaced' }),
    line(5, 'Noa Nothing', { payment_method: 'none' }),
  ],
};

function Where() {
  const location = useLocation();
  return <p data-testid="where">{location.pathname}{location.search}</p>;
}

function renderPanel(threadId: number | null = null) {
  return render(
    <MemoryRouter initialEntries={['/payday']}>
      <Routes>
        <Route path="/payday" element={<MissingCheckPanel payday={payday} threadId={threadId} />} />
        <Route path="/messages" element={<Where />} />
      </Routes>
    </MemoryRouter>,
  );
}

const choose = (name: string) => fireEvent.change(screen.getByLabelText('Who?'), { target: { value: String(payday.payroll_items.find(item => item.employee_name === name)!.id) } });

it('says a person gets a paper check, and its date, without saying it was paid', () => {
  renderPanel();
  choose('Mia Sample');
  expect(screen.getByText('Paper check')).toBeTruthy();
  expect(screen.queryByText(/Paid by/)).toBeNull();
  expect(screen.queryByText(/isn't due yet/)).toBeNull();
  expect(screen.getByText('Check date: Dec 31, 2026')).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' })).toBeTruthy();
});

it('says beside each name who gets a paper check and who gets a deposit', () => {
  renderPanel();
  expect(screen.getAllByRole('option').map(option => option.textContent)).toEqual([
    'Choose a person', 'Ana Voided · paper check', 'Kai Replaced · paper check', 'Leo Example · bank deposit', 'Mia Sample · paper check', 'Noa Nothing',
  ]);
});

it('says a person gets a bank deposit, and its date', () => {
  renderPanel();
  choose('Leo Example');
  expect(screen.getByText('Bank deposit')).toBeTruthy();
  expect(screen.getByText('Deposit date: Dec 31, 2026')).toBeTruthy();
});

it('reads right for a voided or a replaced check, and when there was no pay', () => {
  renderPanel();
  choose('Ana Voided');
  expect(screen.getByText(/This check shows as voided\. Don't cash it\. Ask Tasa Bookkeeping whether a new check is coming\./)).toBeTruthy();
  choose('Kai Replaced');
  expect(screen.getByText('The first check was replaced with a new one. Use the new check, and don\'t cash the old one.')).toBeTruthy();
  choose('Noa Nothing');
  expect(screen.getByText('No pay this time')).toBeTruthy();
  expect(screen.queryByRole('button', { name: /^Tell / })).toBeNull();
});

it('opens a new message about that person and payday, without sending it', () => {
  renderPanel();
  choose('Mia Sample');
  fireEvent.click(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' }));
  expect(screen.getByTestId('where').textContent).toBe('/messages');
  expect(readDraft('7:3:new')).toMatchObject({
    subject: "Paper check didn't arrive: Mia Sample, Dec 31, 2026 payday",
    body: "Mia Sample's paper check from the Dec 31, 2026 payday (pay period Dec 14 – 27, 2026) hasn't arrived. Can you look into it?",
  });
});

it("writes into the payday's own conversation when it has one, keeping text already there", () => {
  writeDraft('7:3:thread:44', { ...EMPTY_DRAFT, body: 'Also a question about tips.' });
  renderPanel(44);
  choose('Leo Example');
  fireEvent.click(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' }));
  expect(screen.getByTestId('where').textContent).toBe('/messages?thread_id=44');
  expect(readDraft('7:3:thread:44').body).toBe("Also a question about tips.\n\nLeo Example's bank deposit from the Dec 31, 2026 payday (pay period Dec 14 – 27, 2026) hasn't arrived. Can you look into it?");
});

it('lets a view-only person write to the firm about a missing check', () => {
  auth.isClientViewer = true;
  renderPanel();
  choose('Mia Sample');
  expect(screen.getByText('Paper check')).toBeTruthy();
  expect(screen.queryByText(/view-only/i)).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' }));
  expect(screen.getByTestId('where').textContent).toContain('/messages');
});

it.each([false, true])('shows who to call instead of a message on a plan without messages (view-only: %s)', viewOnly => {
  auth.isClientViewer = viewOnly;
  auth.entitlements = { enforcement_mode: 'enforced', company_modules: [] };
  contact.value = { firm_name: 'Tasa Bookkeeping', company_name: 'Sample Diner', support_phone: '(671) 555-0100', support_email: null };
  for (const threadId of [null, 44]) {
    const view = renderPanel(threadId);
    choose('Mia Sample');
    expect(screen.queryByRole('button', { name: /^Tell / })).toBeNull();
    expect(screen.queryByText(/Messages/)).toBeNull();
    expect(screen.getByTestId('who-to-call').textContent).toContain('Questions about this pay? Call Tasa Bookkeeping.');
    expect(screen.getByTestId('who-to-call').textContent).toContain('(671) 555-0100');
    view.unmount();
  }
});

it("says a check or deposit isn't due yet before its date, and still lets them write", () => {
  vi.setSystemTime(new Date('2026-12-29T00:00:00Z'));
  renderPanel();
  expect(screen.getByText('Choose the person to see how they get paid on this payday, and the date.')).toBeTruthy();
  expect(screen.queryByText(/was sent/)).toBeNull();
  choose('Mia Sample');
  expect(screen.getByText("This check isn't due yet. It's dated Dec 31, 2026.")).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' })).toBeTruthy();
  choose('Leo Example');
  expect(screen.getByText("This deposit isn't due yet. It's due Dec 31, 2026.")).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' })).toBeTruthy();
});

it('asks whether a new check is coming when the check shows as voided', () => {
  renderPanel();
  choose('Ana Voided');
  fireEvent.click(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' }));
  expect(readDraft('7:3:new')).toMatchObject({
    subject: 'Paper check shows as voided: Ana Voided, Dec 31, 2026 payday',
    body: "Ana Voided's paper check from the Dec 31, 2026 payday (pay period Dec 14 – 27, 2026) shows as voided. Is a new check coming?",
  });
});

it("drafts a question about a check that isn't due yet, not that it hasn't arrived", () => {
  vi.setSystemTime(new Date('2026-12-29T00:00:00Z'));
  renderPanel();
  choose('Mia Sample');
  fireEvent.click(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' }));
  expect(readDraft('7:3:new')).toMatchObject({
    subject: 'Paper check not due yet: Mia Sample, Dec 31, 2026 payday',
    body: "Mia Sample's paper check for the Dec 31, 2026 payday (pay period Dec 14 – 27, 2026) is due Dec 31, 2026. Can you confirm it's on its way?",
  });
  expect(readDraft('7:3:new').body).not.toContain("hasn't arrived");
});

it.each([false, true])('shows the firm’s phone and email beside a missing check (view-only: %s), and nothing when neither is set', (viewOnly) => {
  auth.isClientViewer = viewOnly;
  const first = renderPanel();
  choose('Mia Sample');
  expect(screen.queryByTestId('who-to-call')).toBeNull();
  first.unmount();

  contact.value = { firm_name: 'Tasa Bookkeeping', company_name: 'Sample Diner', support_phone: '(671) 555-0100', support_email: 'help@tasa.example' };
  renderPanel();
  expect(screen.queryByTestId('who-to-call')).toBeNull();
  choose('Mia Sample');
  expect(screen.getByTestId('who-to-call').textContent).toContain('(671) 555-0100');
  expect(screen.getByRole('link', { name: 'Email Tasa Bookkeeping' }).getAttribute('href')).toBe('mailto:help@tasa.example');
  choose('Noa Nothing');
  expect(screen.queryByTestId('who-to-call')).toBeNull();
});
