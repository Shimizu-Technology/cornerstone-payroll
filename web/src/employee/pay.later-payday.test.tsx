// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { EmployeeSessionContext, HideAmountsContext, type EmployeeSessionValue } from './contexts';
import { parseContext, parseStatementDetail } from './contracts';
import { StubDetailView } from './pay';

// Help contacts need a signed-in session; payProblem.test.tsx covers that section.
vi.mock('./payProblem', () => ({ SomethingLooksWrong: () => null }));

afterEach(cleanup);

const amounts = { hidden: false, setHidden: vi.fn(), explainerVisible: false, markExplainerShown: vi.fn(), dismissExplainer: vi.fn() };

function showStub(laterPaydayOn: string | null, workerType: 'w2' | '1099' = 'w2', readOnly = false): void {
  const info = parseContext({ worker_type: workerType, features: { stubs: true } });
  const session = { readOnly, isFormer: readOnly, state: { status: 'ready', link: { id: '42' }, info }, api: { request: vi.fn() } } as unknown as EmployeeSessionValue;
  const stub = parseStatementDetail({
    id: '10', source: 'payroll', check_date: '2026-12-17', gross_pay: '2000.00', net_pay: '1500.00', pdf_available: true,
    pay_period: { start_date: '2026-12-01', end_date: '2026-12-14', pay_date: '2026-12-17', run_purpose: 'regular' },
    earnings: [], taxes: [], deductions: [], other_pay: [], employer_contributions: [], earlier_versions: [],
    ytd: { gross: '46000.00', net: '35000.00' }, later_payday_on: laterPaydayOn,
  })!;
  render(<MemoryRouter>
    <EmployeeSessionContext.Provider value={session}>
      <HideAmountsContext.Provider value={amounts}>
        <StubDetailView state={{ status: 'ready', data: stub }} reload={vi.fn()} siblings={[]} />
      </HideAmountsContext.Provider>
    </EmployeeSessionContext.Provider>
  </MemoryRouter>);
}

it('says the year totals leave out a later payday the W-2GU counts, only when the server says one paid this person', () => {
  showStub('2026-12-31');
  expect(screen.getByRole('region', { name: 'This year so far' }).textContent)
    .toContain('These totals stop at this pay stub. Your 2026 W-2GU also counts what you were paid after it, through Dec 31.');
  cleanup();

  showStub(null);
  expect(screen.getByRole('region', { name: 'This year so far' }).textContent).not.toMatch(/stop at this pay stub/);
});

it('names the 1099-NEC for a contractor, and reads the same for a view-only look', () => {
  showStub('2026-12-31', '1099', true);
  expect(screen.getByText(/These totals stop at this pay stub/).textContent).toContain('Your 2026 1099-NEC also counts what you were paid after it, through Dec 31.');
});
