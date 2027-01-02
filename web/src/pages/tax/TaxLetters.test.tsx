// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { TaxLetters } from './TaxLetters';

const mocks = vi.hoisted(() => ({ listLetters: vi.fn(), getClient: vi.fn(), listStaffMembers: vi.fn() }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: null }) }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' as const };

beforeEach(() => {
  vi.resetAllMocks();
  mocks.listStaffMembers.mockResolvedValue([]);
  mocks.listLetters.mockResolvedValue({
    letters: [], counts: { to_answer: 0, mine: 0, answered: 0 }, meta: { today: '2027-01-02', after: null, can_open_payroll: false, can_log_payroll: false },
  });
});
afterEach(cleanup);

describe('Letters', () => {
  const show = (path = '/tax/letters') => render(<MemoryRouter initialEntries={[path]}><TaxPracticeContextProvider value={context}><TaxLetters /></TaxPracticeContextProvider></MemoryRouter>);
  const answer = (over: object, meta: object = {}) => mocks.listLetters.mockResolvedValue({
    letters: [], counts: { to_answer: 2, mine: 0, answered: 0 }, meta: { today: '2027-01-02', after: null, can_open_payroll: false, can_log_payroll: false, ...meta }, ...over,
  });

  it('asks someone to find the date a letter came without', async () => {
    answer({ letters: [{ kind: 'tax', id: 78, client_name: 'Rosa Demo', agency: 'irs', number: 'SAMPLE-20', subject: null, due_on: null, assignee_name: null, assigned_to_id: null, answered: false }] });
    show();
    expect(await screen.findByText('Find the answer-by date')).toBeTruthy();
    expect(screen.getByText('No date yet')).toBeTruthy();
  });

  it('says why Answered is empty and leads back to the ones to answer', async () => {
    answer({});
    show('/tax/letters?tab=answered');
    expect(await screen.findByText(/No answered letters yet/)).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Show letters to answer (2)' }));
    await waitFor(() => expect(screen.queryByText(/No answered letters yet/)).toBeNull());
  });

  it('says where payroll’s letters are, only to someone who can open them', async () => {
    answer({}, { can_open_payroll: true });
    show();
    expect((await screen.findByRole('link', { name: 'Tax agency letters' })).getAttribute('href')).toBe('/app/agency-notices');
    cleanup();
    answer({});
    show();
    await screen.findByText(/Letters from tax agencies appear here/);
    expect(screen.queryByRole('link', { name: 'Tax agency letters' })).toBeNull();
  });
});

describe('Letters search', () => {
  it('searches by name or letter number, and never for a tax number', async () => {
    render(<MemoryRouter><TaxPracticeContextProvider value={context}><TaxLetters /></TaxPracticeContextProvider></MemoryRouter>);
    const box = screen.getByRole('searchbox', { name: 'Search letters' }) as HTMLInputElement;
    const searched = () => mocks.listLetters.mock.calls.map(([filters]) => filters.q);
    await userEvent.type(box, 'CP2000');
    await waitFor(() => expect(searched()).toContain('CP2000'));
    await userEvent.clear(box);
    await userEvent.type(box, 'Mina 123-45-6789');
    expect(await screen.findByText('You can’t search by tax number. Use a name, phone or letter number.')).toBeTruthy();
    await act(async () => { await new Promise((resolve) => { setTimeout(resolve, 300); }); });
    expect(searched().at(-1)).toBeUndefined();
    expect(searched().join(' ')).not.toMatch(/123/);
    expect(box.value).toBe('Mina 123-45-6789');
  });
});
