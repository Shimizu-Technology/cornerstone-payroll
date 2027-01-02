// @vitest-environment jsdom

import { cleanup, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { FinanceOverview } from './FinanceOverview';

const state = vi.hoisted(() => ({ show: vi.fn() }));

vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: { id: 1, name: 'Example Client', test_workspace: false } }) }));
vi.mock('@/contexts/FinanceBookContext', () => ({
  useFinanceBook: () => ({ activeBook: { id: 1, organization_id: 1, name: 'Firm book' } }),
  FinanceBookSelector: () => null,
}));
vi.mock('@/services/api', () => ({ financeOverviewApi: { show: state.show } }));

const open = () => render(<MemoryRouter><FinanceOverview /></MemoryRouter>);

afterEach(cleanup);

describe('Finances overview', () => {
  it('shows the figures as $0.00 and a way to start when nothing is recorded', async () => {
    state.show.mockResolvedValue({ finance_book_id: 1, as_of: '2027-01-02', currencies: [] });
    open();
    const figures = within(await screen.findByRole('region', { name: 'USD finance summary' }));
    expect(figures.getByText('Owed to you')).toBeTruthy();
    expect(figures.getByText('You owe')).toBeTruthy();
    expect(figures.getAllByText('$0.00')).toHaveLength(4);
    expect(screen.getByRole('link', { name: 'Add a bill' }).getAttribute('href')).toBe('/tools/expenses?add=bill');
    expect(screen.getByRole('link', { name: 'New invoice' }).getAttribute('href')).toBe('/tools/invoices/new');
  });

  it('names what is overdue beside the amount', async () => {
    state.show.mockResolvedValue({ finance_book_id: 1, as_of: '2027-01-02', currencies: [{
      currency: 'USD', receivables: '500.00', overdue_receivables: '200.00', payments_received: '100.00', payables: '300.00',
      overdue_payables: '0.00', payments_made: '50.00', open_invoice_count: 2, overdue_invoice_count: 1, open_expense_count: 1, overdue_expense_count: 0,
    }] });
    open();
    expect(await screen.findByText('1 overdue, $200.00')).toBeTruthy();
    expect(screen.getByText('2 unpaid invoices')).toBeTruthy();
    expect(screen.getByText('1 unpaid bill')).toBeTruthy();
    expect(screen.queryByText('Nothing recorded yet')).toBeNull();
  });
});
