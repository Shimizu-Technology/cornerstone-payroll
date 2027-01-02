// @vitest-environment jsdom
// "Ken says he was paid 10 hours short" on a finished payday. Fictional people only.
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { readDraft } from './messageDrafts';
import { PaydayProblem } from './PaydayProblem';

const block = vi.hoisted(() => ({ reason: null as string | null }));
vi.mock('@/hooks/useMessageFirmBlock', () => ({ useMessageFirmBlock: () => block.reason }));
vi.mock('@/hooks/useFirmContact', () => ({ useFirmContact: () => ({ ready: true, contact: { firm_name: 'Tasa Bookkeeping', support_phone: '(671) 555-0100', support_email: null } }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 2, activeOrganizationName: 'Tasa Bookkeeping' }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ user: { id: 5 } }) }));
afterEach(() => { cleanup(); block.reason = null; sessionStorage.clear(); });

const payday = { pay_date: '2026-11-20', start_date: '2026-11-02', end_date: '2026-11-15' };
function Where() {
  const { pathname, search } = useLocation();
  return <p>{pathname}{search}</p>;
}
function show(props: Partial<Parameters<typeof PaydayProblem>[0]> = {}): void {
  render(<MemoryRouter><Routes>
    <Route path="/" element={<PaydayProblem payday={payday} {...props} />} />
    <Route path="*" element={<Where />} />
  </Routes></MemoryRouter>);
}

it('opens an unsent message that already names the payday', () => {
  show();
  fireEvent.click(screen.getByRole('button', { name: 'Something wrong with this payday?' }));
  expect(screen.getByText('/messages')).toBeTruthy();
  const draft = readDraft('5:2:new');
  expect(draft.subject).toBe('Something looks wrong: Nov 20, 2026 payday');
  expect(draft.body).toBe('Something looks wrong with the Nov 20, 2026 payday (pay period Nov 2 – 15, 2026). What looks wrong: ');
});

it('names the person too from their row, in the payday’s own conversation', () => {
  show({ person: 'Ken Sample', threadId: 31 });
  fireEvent.click(screen.getByRole('button', { name: 'Something wrong with Ken Sample\'s pay?' }));
  expect(screen.getByText('/messages?thread_id=31')).toBeTruthy();
  expect(readDraft('5:2:thread:31').body).toContain("Something looks wrong with Ken Sample's pay on the Nov 20, 2026 payday");
});

it('waits until it knows which conversation the message belongs in', () => {
  show({ conversationKnown: false });
  expect(screen.getByRole('button', { name: 'Something wrong with this payday?' })).toHaveProperty('disabled', true);
});

it('gives the firm’s phone where messages can’t be sent, once, and no button on a row', () => {
  block.reason = 'practice';
  show();
  expect(screen.queryByRole('button', { name: /Something wrong/ })).toBeNull();
  expect(screen.getByText(/Something wrong with this payday\?/)).toBeTruthy();
  expect(screen.getByText(/555-0100/)).toBeTruthy();
  cleanup();
  show({ person: 'Ken Sample' });
  expect(screen.queryByText(/Something wrong/)).toBeNull();
});
