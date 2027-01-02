// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { UsualDeductionsNotice } from './UsualDeductionsNotice';

const list = vi.hoisted(() => vi.fn());
vi.mock('@/services/api', () => ({ payrollHistoryApi: { list } }));

const run = (id: number, start_date: string, end_date: string, pay_date: string, status = 'committed') => ({
  id, record_type: 'native', start_date, end_date, pay_date, status, correction_status: null, includes_recurring_items: true,
});
const byYear = (years: Record<number, unknown[] | 'fails'>) => list.mockImplementation(({ year }: { year: number }) =>
  years[year] === 'fails' ? Promise.reject(new Error('down')) : Promise.resolve({ data: years[year] ?? [] }));

beforeEach(() => { list.mockReset(); });
afterEach(cleanup);

it('finds the regular payday across the new year, either way round', async () => {
  byYear({ 2026: [run(1, '2026-12-14', '2026-12-27', '2026-12-31')], 2027: [run(2, '2026-12-28', '2027-01-10', '2027-01-15', 'draft')] });
  const { unmount } = render(<UsualDeductionsNotice companyId={7} startDate="2026-12-14" endDate="2026-12-27" payDate="2027-01-05" included />);
  expect(await screen.findByText(/already taken on the .*Dec 31, 2026 payday/)).toBeTruthy();
  unmount();
  // Dated for its own day in December, inside a period paid in January.
  render(<UsualDeductionsNotice companyId={7} startDate="2026-12-29" endDate="2026-12-29" payDate="2026-12-29" included={false} />);
  expect(await screen.findByText(/already set to come out on the .*Jan 15, 2027 payday/)).toBeTruthy();
});

it('looks at one year when the dates are nowhere near another', async () => {
  byYear({});
  render(<UsualDeductionsNotice companyId={7} startDate="2026-06-01" endDate="2026-06-14" payDate="2026-06-18" included />);
  await waitFor(() => expect(list.mock.calls.map(([query]) => query.year)).toEqual([2026]));
});

it('says when a year could not be checked, unless the other one answers it', async () => {
  byYear({ 2026: 'fails', 2027: [] });
  const { unmount } = render(<UsualDeductionsNotice companyId={7} startDate="2026-12-14" endDate="2026-12-27" payDate="2027-01-05" included />);
  expect(await screen.findByText(/We couldn’t check whether another payday/)).toBeTruthy();
  unmount();
  byYear({ 2026: 'fails', 2027: [run(3, '2026-12-14', '2026-12-27', '2027-01-04')] });
  render(<UsualDeductionsNotice companyId={7} startDate="2026-12-14" endDate="2026-12-27" payDate="2027-01-05" included />);
  expect(await screen.findByText(/already taken on the .*Jan 4, 2027 payday/)).toBeTruthy();
});
