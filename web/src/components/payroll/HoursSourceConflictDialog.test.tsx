// @vitest-environment jsdom
import { act, cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it } from 'vitest';
import { requestHoursSourceChoice, type HoursSourceConflict } from '@/services/hours-source-choice';
import { HoursSourceConflictDialog } from './HoursSourceConflictDialog';

afterEach(cleanup);

const conflict: HoursSourceConflict = {
  employee_id: 1,
  employee_name: 'Example Worker',
  saved_source: 'Manual entry',
  incoming_source: 'Revel hours',
  saved_regular_hours: '26.0',
  saved_overtime_hours: '3.0',
  can_keep: true,
  keep_skips_row: true,
  can_replace: true,
  replacement_hold: null,
  token: 'signed-choice',
};

it('shows both hours sources and resolves the staff choice', async () => {
  render(<MemoryRouter><HoursSourceConflictDialog /></MemoryRouter>);
  let pending: ReturnType<typeof requestHoursSourceChoice>;
  act(() => { pending = requestHoursSourceChoice(conflict); });
  const dialog = within(screen.getByRole('dialog', { name: 'Choose hours for Example Worker' }));
  expect(dialog.getByText(/Manual entry.*Revel hours/)).toBeTruthy();
  expect(dialog.getByText(/26.0 regular and 3.0 overtime/)).toBeTruthy();
  expect(dialog.getByText(/skips this employee’s import row/)).toBeTruthy();
  await userEvent.click(dialog.getByRole('button', { name: 'Use Revel hours' }));
  await expect(pending).resolves.toBe('replace');
});

it('allows Keep when retained evidence holds Replace, and resolves cancellation', async () => {
  render(<MemoryRouter><HoursSourceConflictDialog /></MemoryRouter>);
  let pending: ReturnType<typeof requestHoursSourceChoice>;
  act(() => { pending = requestHoursSourceChoice({ ...conflict, can_replace: false, replacement_hold: 'Use payroll corrections.' }); });
  expect(screen.queryByRole('button', { name: 'Use Revel hours' })).toBeNull();
  expect(screen.getByText('Use payroll corrections.')).toBeTruthy();
  await userEvent.click(screen.getByRole('button', { name: 'Keep saved hours' }));
  await expect(pending).resolves.toBe('keep');

  act(() => { pending = requestHoursSourceChoice({ ...conflict, can_keep: false }); });
  expect(screen.queryByRole('button', { name: 'Keep saved hours' })).toBeNull();
  await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
  await expect(pending).resolves.toBeNull();
});
