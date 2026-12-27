// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import type { PayrollItem } from '@/types';
import { MissingCheckPanel } from './MissingCheckPanel';
import { clearAllDrafts, readDraft, writeDraft, EMPTY_DRAFT } from './messageDrafts';

const auth = vi.hoisted(() => ({ isClientViewer: false }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ user: { id: 7 }, isClientViewer: auth.isClientViewer }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 3, activeOrganizationName: 'Tasa Bookkeeping' }) }));

beforeEach(() => { auth.isClientViewer = false; clearAllDrafts(); });
afterEach(cleanup);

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

it('says a person was paid by paper check, and its date', () => {
  renderPanel();
  choose('Mia Sample');
  expect(screen.getByText('Paid by paper check')).toBeTruthy();
  expect(screen.getByText('Check date: Dec 31, 2026')).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Tell Tasa Bookkeeping' })).toBeTruthy();
});

it('says a person was paid by bank deposit, and its date', () => {
  renderPanel();
  choose('Leo Example');
  expect(screen.getByText('Paid by bank deposit')).toBeTruthy();
  expect(screen.getByText('Deposit date: Dec 31, 2026')).toBeTruthy();
});

it('reads right for a voided or a replaced check, and when there was no pay', () => {
  renderPanel();
  choose('Ana Voided');
  expect(screen.getByText(/This check was voided, so it can't be cashed\. Ask Tasa Bookkeeping whether a new check is coming\./)).toBeTruthy();
  choose('Kai Replaced');
  expect(screen.getByText('The first check was replaced with a new one. Only the new check can be cashed.')).toBeTruthy();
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

it('tells a view-only person who can write, and offers no message', () => {
  auth.isClientViewer = true;
  renderPanel();
  choose('Mia Sample');
  expect(screen.getByText('Paid by paper check')).toBeTruthy();
  expect(screen.queryByRole('button', { name: /^Tell / })).toBeNull();
  expect(screen.getByText(/A manager at your company \(someone who can send files and approve payroll\) can tell Tasa Bookkeeping from Messages\./)).toBeTruthy();
});
