// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, expect, it } from 'vitest';
import { FilterField, FilterRow } from './FilterRow';

afterEach(cleanup);

const row = (activeCount: number) => (
  <FilterRow label="Filter payments" activeCount={activeCount}
    search={<input type="search" aria-label="Search payments" />} actions={<button type="button">Export CSV</button>}>
    <FilterField label="From"><input type="date" aria-label="Payments from" /></FilterField>
  </FilterRow>
);

it('keeps the search and actions out, and folds the filters behind one Filter button', async () => {
  const user = userEvent.setup();
  render(row(0));
  const filter = screen.getByRole('button', { name: 'Filter' });
  const panel = document.getElementById(filter.getAttribute('aria-controls')!)!;
  expect(panel.contains(screen.getByRole('searchbox', { name: 'Search payments' }))).toBe(false);
  expect(panel.contains(screen.getByRole('button', { name: 'Export CSV' }))).toBe(false);
  expect(panel.contains(screen.getByLabelText('Payments from'))).toBe(true);
  expect(filter.getAttribute('aria-expanded')).toBe('false');
  expect(panel.classList.contains('hidden')).toBe(true);

  await user.click(filter);
  expect(filter.getAttribute('aria-expanded')).toBe('true');
  expect(panel.classList.contains('hidden')).toBe(false);
});

it('says how many filters are set', () => {
  const view = render(row(0));
  view.rerender(row(2));
  expect(screen.getByRole('button', { name: 'Filter · 2 set' })).toBeTruthy();
});
