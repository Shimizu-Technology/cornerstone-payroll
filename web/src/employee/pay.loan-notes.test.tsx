// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { HideAmountsContext } from './contexts';
import { parseStatementDetail, type StatementDetail } from './contracts';
import { StubDetailView } from './pay';

// Help contacts need a signed-in session; payProblem.test.tsx covers that section.
vi.mock('./payProblem', () => ({ SomethingLooksWrong: () => null }));

const unhiddenAmounts = {
  hidden: false,
  setHidden: vi.fn(),
  explainerVisible: false,
  markExplainerShown: vi.fn(),
  dismissExplainer: vi.fn(),
};

afterEach(cleanup);

describe('Employee app statement loan notes', () => {
  it('parses deduction and statement loan_notes and defaults to [] when absent', () => {
    const base = {
      id: '10',
      source: 'payroll',
      pay_period: { start_date: '2026-12-16', end_date: '2026-12-31', pay_date: '2026-12-31', run_purpose: 'regular' },
      check_date: '2026-12-31',
      gross_pay: '2000.00',
      net_pay: '1500.00',
      total_hours: '80.00',
      payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-12-31', check_number_last4: null },
      pdf_available: true,
      original_pdf: false,
      corrected: false,
      posted_at: '2026-12-31T08:00:00Z',
      earnings: [],
      taxes: [],
      deductions: [{ label: 'Truck loan', amount: '150.00', ytd: '150.00' }],
      other_pay: [],
      employer_contributions: [],
      ytd: { gross: '2000.00', net: '1500.00' },
      earlier_versions: [],
      ytd_changed: false,
    };

    const withoutNotes = parseStatementDetail(base);
    expect(withoutNotes?.loanNotes).toEqual([]);

    const withNotes = parseStatementDetail({
      ...base,
      loan_notes: [
        {
          employee_loan_id: 3,
          loan_name: 'Truck loan',
          deduction_label: 'Truck loan',
          kind: 'deduction',
          lines: ['Includes $50.00 carried from Nov 25, 2026'],
        },
        {
          employee_loan_id: 4,
          loan_name: 'Gear loan',
          deduction_label: null,
          kind: 'statement',
          lines: ['Gear loan: $50.00 scheduled for this payday was not taken and carries to your next scheduled payday.'],
        },
      ],
    });
    expect(withNotes?.loanNotes).toEqual([
      {
        employeeLoanId: 3,
        loanName: 'Truck loan',
        deductionLabel: 'Truck loan',
        kind: 'deduction',
        lines: ['Includes $50.00 carried from Nov 25, 2026'],
      },
      {
        employeeLoanId: 4,
        loanName: 'Gear loan',
        deductionLabel: null,
        kind: 'statement',
        lines: ['Gear loan: $50.00 scheduled for this payday was not taken and carries to your next scheduled payday.'],
      },
    ]);
  });

  it('renders deduction-row notes under the matched deduction and statement notes even when deductions are empty', () => {
    const baseDetail = parseStatementDetail({
      id: '10',
      source: 'payroll',
      pay_period: { start_date: '2026-12-16', end_date: '2026-12-31', pay_date: '2026-12-31', run_purpose: 'regular' },
      check_date: '2026-12-31',
      gross_pay: '2000.00',
      net_pay: '1500.00',
      total_hours: '80.00',
      payment: { method: 'direct_deposit', status: 'issued', issued_on: '2026-12-31', check_number_last4: null },
      pdf_available: false,
      original_pdf: false,
      corrected: false,
      posted_at: '2026-12-31T08:00:00Z',
      earnings: [{ label: 'Regular', hours: '80.00', rate: '25.00', amount: '2000.00', ytd: '2000.00', kind: 'regular' }],
      taxes: [],
      deductions: [{ label: 'Truck loan', amount: '150.00', ytd: '150.00' }],
      other_pay: [],
      employer_contributions: [],
      loan_notes: [
        {
          employee_loan_id: 3,
          loan_name: 'Truck loan',
          deduction_label: 'Truck loan',
          kind: 'deduction',
          lines: ['Includes $50.00 carried from Nov 25, 2026'],
        },
        {
          employee_loan_id: 4,
          loan_name: 'Gear loan',
          deduction_label: null,
          kind: 'statement',
          lines: ['Gear loan: $50.00 scheduled for this payday was not taken and carries to your next scheduled payday.'],
        },
      ],
      ytd: { gross: '2000.00', net: '1500.00' },
      earlier_versions: [],
      ytd_changed: false,
    }) as StatementDetail;

    const { container, rerender } = render(
      <HideAmountsContext.Provider value={unhiddenAmounts}>
        <MemoryRouter>
          <StubDetailView
            state={{ status: 'ready', data: baseDetail }}
            reload={vi.fn()}
            siblings={[]}
          />
        </MemoryRouter>
      </HideAmountsContext.Provider>
    );

    expect(screen.getByText('Truck loan')).toBeTruthy();
    expect(container.textContent).toContain('Includes $50.00 carried from Nov 25, 2026');
    expect(container.textContent).toContain('Gear loan: $50.00 scheduled for this payday was not taken and carries to your next scheduled payday.');

    // Skipped loan note still renders when no deductions were taken on the paycheck
    rerender(
      <HideAmountsContext.Provider value={unhiddenAmounts}>
        <MemoryRouter>
          <StubDetailView
            state={{
              status: 'ready',
              data: {
                ...baseDetail,
                deductions: [],
                loanNotes: baseDetail.loanNotes.filter((note) => note.kind === 'statement'),
              },
            }}
            reload={vi.fn()}
            siblings={[]}
          />
        </MemoryRouter>
      </HideAmountsContext.Provider>
    );
    expect(container.textContent).toContain('Gear loan: $50.00 scheduled for this payday was not taken and carries to your next scheduled payday.');

    // With hide-amounts privacy enabled (default), dollar values inside notes are masked
    rerender(
      <MemoryRouter>
        <StubDetailView
          state={{ status: 'ready', data: baseDetail }}
          reload={vi.fn()}
          siblings={[]}
        />
      </MemoryRouter>
    );
    expect(container.textContent).not.toContain('$50.00');
    expect(container.textContent).toContain('carried from Nov 25, 2026');
  });
});
