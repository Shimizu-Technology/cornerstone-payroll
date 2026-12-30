// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import type { ReactElement } from 'react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { NewHireHoursNextStep } from './NewHireHoursNextStep';
import type { NewHireLink } from '@/lib/newHireLink';

const mocks = vi.hoisted(() => ({ list: vi.fn(), get: vi.fn() }));
vi.mock('@/services/payrollSubmissions', () => ({ clientPayrollSubmissionsApi: { list: mocks.list, get: mocks.get } }));

// Two open paydays: Dec 14–27 (paid Jan 1) and Dec 28–Jan 10 (paid Jan 15).
const first = { ref: '9', id: 9, start_date: '2026-12-14', end_date: '2026-12-27', label: 'Dec 14 – 27, 2026', pay_date: '2027-01-01', accepts_files: true, open_for_files: true };
const second = { ref: '10', id: 10, start_date: '2026-12-28', end_date: '2027-01-10', label: 'Dec 28 – Jan 10', pay_date: '2027-01-15', accepts_files: true, open_for_files: true };
const details: Record<string, Record<string, unknown>> = {};
const detailFor = (summary: typeof first) => ({ data: { ...summary, allowed_actions: ['submit', 'message'], submissions: [], ...details[summary.ref] } });
beforeEach(() => {
  vi.clearAllMocks();
  for (const key of Object.keys(details)) delete details[key];
  mocks.list.mockResolvedValue({ data: [second, first], meta: { derives_from_schedule: false } });
  mocks.get.mockImplementation(async (ref: string) => detailFor(ref === '9' ? first : second));
});
afterEach(cleanup);

function Landing(): ReactElement {
  const state = useLocation().state as { newHire?: NewHireLink } | null;
  return <p data-testid="landed">{JSON.stringify(state?.newHire ?? null)}</p>;
}
const hire: NewHireLink = { name: 'Paul Sample', hireDate: '2026-12-20', wageUnit: 'hourly', wage: '15.50' };
const mount = (link: NewHireLink = hire) => render(<MemoryRouter initialEntries={['/change-requests']}>
  <Routes>
    <Route path="/change-requests" element={<NewHireHoursNextStep link={link} />} />
    <Route path="/payroll-files/:ref" element={<Landing />} />
  </Routes>
</MemoryRouter>);
const settle = async (): Promise<void> => {
  await waitFor(() => expect(mocks.list).toHaveBeenCalled());
  await new Promise(resolve => setTimeout(resolve, 0));
};

it('names each payday they could have worked, and carries the pay in router state, never the URL', async () => {
  mount();
  expect(await screen.findByText('Did Paul Sample already work?')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Send their hours for the Jan 15, 2027 payday' })).toBeTruthy();
  const link = screen.getByRole('link', { name: 'Send their hours for the Jan 1, 2027 payday' });
  expect(link.getAttribute('href')).toBe('/payroll-files/9');
  fireEvent.click(link);
  expect(JSON.parse(screen.getByTestId('landed').textContent!)).toEqual(hire);
});

it('offers only paydays whose work ends on or after the hire date, with one link when one fits', async () => {
  mount({ ...hire, hireDate: '2026-12-29' });
  const link = await screen.findByRole('link', { name: 'Send their hours for the Jan 15, 2027 payday' });
  expect(link.getAttribute('href')).toBe('/payroll-files/10');
  expect(screen.queryByText(/Jan 1, 2027/)).toBeNull();
  expect(screen.getAllByRole('link')).toHaveLength(1);
});

it('looks at every open payday, not just the first three', async () => {
  const many = Array.from({ length: 5 }, (_, index) => ({ ...first, ref: String(20 + index), id: 20 + index, end_date: `2027-0${index + 1}-10`, pay_date: `2027-0${index + 1}-15` }));
  mocks.list.mockResolvedValue({ data: many, meta: { derives_from_schedule: false } });
  mocks.get.mockImplementation(async (ref: string) => ({ data: { ...many.find(item => item.ref === ref), allowed_actions: ['submit'], submissions: [] } }));
  mount();
  expect(await screen.findByRole('link', { name: 'Send their hours for the May 15, 2027 payday' })).toBeTruthy();
  expect(mocks.get).toHaveBeenCalledTimes(5);
});

it('says the row is already there when the payday has their New hire row with hours, with a link to look', async () => {
  mocks.list.mockResolvedValue({ data: [first], meta: { derives_from_schedule: false } });
  details['9'] = { submissions: [{ id: 3, current: true, changes: [{ kind: 'new_hire', name: ' paul  sample ', hours: '12' }] }] };
  mount();
  expect(await screen.findByText('A New hire row for paul sample is already on the Jan 1, 2027 payday.')).toBeTruthy();
  const look = screen.getByRole('link', { name: 'Look at the Jan 1, 2027 payday' });
  fireEvent.click(look);
  expect(screen.getByTestId('landed').textContent).toBe('null');
});

it('opens a New hire row sent without hours, even a middle initial apart, to add their hours', async () => {
  mocks.list.mockResolvedValue({ data: [first], meta: { derives_from_schedule: false } });
  details['9'] = { submissions: [{ id: 3, current: true, changes: [{ kind: 'new_hire', name: 'Paul M. Sample' }] }] };
  mount();
  expect(await screen.findByText('A New hire row for Paul M. Sample is already on the Jan 1, 2027 payday, without hours.')).toBeTruthy();
  fireEvent.click(screen.getByRole('link', { name: 'Add their hours for the Jan 1, 2027 payday' }));
  expect(JSON.parse(screen.getByTestId('landed').textContent!)).toEqual(hire);
});

it('says nothing when no payday takes files from this login now', async () => {
  mocks.get.mockImplementation(async (ref: string) => ({ data: { ...(ref === '9' ? first : second), allowed_actions: ['message'], submissions: [] } }));
  const { unmount } = mount();
  await settle();
  expect(screen.queryByText(/already work/)).toBeNull();
  unmount();
  mocks.list.mockResolvedValue({ data: [{ ...first, open_for_files: false }], meta: { derives_from_schedule: false } });
  mocks.get.mockClear();
  mount();
  await settle();
  expect(mocks.get).not.toHaveBeenCalled();
  expect(screen.queryByText(/already work/)).toBeNull();
});

it('says nothing when every open payday ended before the hire date', async () => {
  mount({ ...hire, hireDate: '2027-02-01' });
  await settle();
  expect(mocks.get).not.toHaveBeenCalled();
  expect(screen.queryByText(/already work/)).toBeNull();
});
