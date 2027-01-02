// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import type { ActiveYearEndStep, YearEndChecklist, YearEndPerson } from '@/lib/year-end';
import { PeopleStep } from './PeopleStep';

afterEach(cleanup);

const checklist = {
  company: { id: 42, name: 'Demo Bakery', demo: false, active: true, test_workspace: false }, tax_year: 2026, files_w2: true, files_1099: true,
} as unknown as YearEndChecklist;
const person = (id: number, over: Partial<YearEndPerson>): YearEndPerson => ({
  employee_id: id, name: `Worker ${id}`, kind: 'employee', printed_name: [`Worker ${id}`], printed_address: [`${id} Sample Street`, 'Test City, GU 96910'],
  tax_id_type: 'SSN', tax_id_last4: '0001', w9_on_file: null, missing_fields: [], details_checked: true,
  address_line1: `${id} Sample Street`, address_line2: null, city: 'Test City', state: 'GU', zip: '96910', edit_path: `/companies/42/employees/${id}/edit`, ...over,
});

function renderPeople(people: YearEndPerson[]) {
  const step = {
    key: 'people', number: 3, title: 'Employees and payees', status: 'done', summary: '', issues: [],
    data: { employees: [], contractors: [], one_off_payees: [], people_for_forms: people, w2_employee_count: 1, contractor_count: 1, contractor_error: null },
  } as unknown as ActiveYearEndStep<'people'>;
  render(<MemoryRouter><PeopleStep checklist={checklist} step={step} onSaved={vi.fn()} onRefresh={vi.fn()} /></MemoryRouter>);
}

it('lists everyone with their last four and address, and says what was checked', () => {
  renderPeople([person(1, {}), person(2, { kind: 'contractor', tax_id_type: 'EIN', tax_id_last4: '0002', w9_on_file: false })]);
  for (const text of [/0001/, /0002/, /1 Sample Street/, /2 Sample Street/, 'W-9 not on file']) expect(screen.getByText(text)).toBeTruthy();
  expect(screen.getByText(/We checked for a valid SSN or tax ID and a full address, and a W-9 for contractors\./)).toBeTruthy();
});

it('never claims a check on someone whose details were not checked', () => {
  renderPeople([person(1, {}), person(3, { details_checked: false })]);
  expect(screen.getAllByText(/We didn\u2019t check this person\u2019s number and address/)).toHaveLength(1);
  expect(screen.queryByText(/W-9 for contractors/)).toBeNull();

  // Nobody checked, then only the contractor unchecked.
  cleanup();
  renderPeople([person(1, { details_checked: false }), person(2, { kind: 'contractor', details_checked: false })]);
  expect(screen.queryByText(/We checked/)).toBeNull();
  expect(screen.getByText(/Compare the name, the last four digits and the address with their paperwork\./)).toBeTruthy();
  cleanup();
  renderPeople([person(1, {}), person(2, { kind: 'contractor', details_checked: false })]);
  expect(screen.getByText(/We checked for a valid SSN or tax ID and a full address\./)).toBeTruthy();
});

it('finds one person in a long list, and opens them so the way back lands on their row', () => {
  renderPeople(Array.from({ length: 25 }, (_, index) => person(index + 1, {})));
  expect(screen.queryByText('Worker 25')).toBeNull();
  fireEvent.change(screen.getByRole('searchbox', { name: 'Find a person' }), { target: { value: 'worker 25' } });
  expect(screen.getByText('Worker 25')).toBeTruthy();
  expect(screen.queryByText('Worker 1')).toBeNull();
  expect(decodeURIComponent(screen.getByRole('link', { name: 'Open Worker 25' }).getAttribute('href')!)).toContain('#employee-25');
  fireEvent.change(screen.getByRole('searchbox', { name: 'Find a person' }), { target: { value: 'nobody' } });
  expect(screen.getByRole('status').textContent).toContain('No one on the forms matches');
});
