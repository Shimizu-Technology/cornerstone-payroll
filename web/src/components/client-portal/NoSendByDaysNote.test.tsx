// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { paydayIsFinished } from '@/lib/clientPeriodState';
import { NoSendByDaysNote } from './NoSendByDaysNote';

const state = vi.hoisted(() => ({ viewer: false, sends: true as boolean | undefined, approves: true as boolean | undefined, loaded: true }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ isClient: true, isClientViewer: state.viewer, user: { id: 5 } }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  activeOrganizationName: 'Tasa Bookkeeping', activeCompanyId: 7,
  activeCompany: !state.loaded ? null : { id: 7, name: 'Harbor Finch Kitchen', portal_payroll_files_enabled: state.sends, client_payroll_approval_required: state.approves },
}) }));
vi.mock('@/hooks/useFirmContact', () => ({ useFirmContact: () => ({ ready: true, contact: { firm_name: 'Tasa Bookkeeping', support_phone: '(671) 555-0100', support_email: null } }) }));
afterEach(() => { cleanup(); state.viewer = false; state.sends = true; state.approves = true; state.loaded = true; });

const note = (): string => render(<MemoryRouter><NoSendByDaysNote /></MemoryRouter>).container.textContent ?? '';

it('names both days when the company sends files here and approves payroll', () => {
  expect(note()).toContain('Tasa Bookkeeping hasn’t put send-by or approve-by days here. Ask Tasa Bookkeeping which day to send your files and which day to approve payroll.');
  expect(screen.getByRole('heading', { name: 'Send-by and approve-by days' })).toBeTruthy();
});

it('leaves out the half the company doesn’t do', () => {
  state.approves = false;
  expect(note()).toContain('Tasa Bookkeeping hasn’t put send-by days here. Ask Tasa Bookkeeping which day to send your files.');
  cleanup();
  state.approves = true;
  state.sends = false;
  expect(note()).toContain('Tasa Bookkeeping hasn’t put approve-by days here. Ask Tasa Bookkeeping which day to approve payroll.');
  cleanup();
  state.approves = false;
  expect(note()).toBe('');
});

it('stops asking about files once they are in, and still asks about approval', () => {
  const done = (): string => render(<MemoryRouter><NoSendByDaysNote filesDone /></MemoryRouter>).container.textContent ?? '';
  expect(done()).toContain('Ask Tasa Bookkeeping which day to approve payroll.');
  cleanup();
  state.approves = false;
  expect(done()).toBe('');
});

it('shows a view-only login nothing', () => {
  state.viewer = true;
  expect(note()).toBe('');
});

it('waits for the company before it says anything', () => {
  state.loaded = false;
  expect(note()).toBe('');
});

it('counts an approved, paid, finalized or no-longer-active payday as finished', () => {
  expect(paydayIsFinished({ status: 'paid' })).toBe(true);
  expect(paydayIsFinished({ status: 'submitted', client_state: 'approved' })).toBe(true);
  expect(paydayIsFinished({ status: 'submitted', client_state: 'pending' })).toBe(false);
  expect(paydayIsFinished({ status: 'in_review', client_payroll_status: 'committed' })).toBe(true);
  expect(paydayIsFinished({ status: 'in_review', client_state: 'voided' })).toBe(true);
  expect(paydayIsFinished({ status: 'waiting_for_files', client_state: 'waiting_for_files' })).toBe(false);
});
