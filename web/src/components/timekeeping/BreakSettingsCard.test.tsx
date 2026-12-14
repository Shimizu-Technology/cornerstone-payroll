// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { BreakSettingsCard, type BreakPolicy } from './BreakSettingsCard';

const value: BreakPolicy = {
  break_types: ['paid_rest', 'unpaid_meal'],
  rest_break_minutes: 15,
  minimum_unpaid_meal_minutes: 30,
  long_rest_threshold_minutes: 30,
  long_meal_threshold_minutes: 90,
  version: 7,
};

afterEach(cleanup);

describe('Break settings', () => {
  it.each(['client', 'staff'] as const)('shows live pay rules and saves only edits for %s', async (audience) => {
    const save = vi.fn().mockResolvedValue(undefined);
    render(<BreakSettingsCard audience={audience} value={value} save={save} reload={vi.fn()} />);
    const meal = screen.getByLabelText('Minimum unpaid lunch (minutes)') as HTMLInputElement;
    expect(meal.min).toBe('30');
    expect(screen.getByText(/lasting at least 30 minutes/)).toBeTruthy();
    fireEvent.change(meal, { target: { value: '45' } });
    fireEvent.click(screen.getByLabelText('On-duty meal'));
    expect(screen.getByText(/lasting at least 45 minutes/)).toBeTruthy();
    expect(screen.getByText(/did no work for the entire break/)).toBeTruthy();
    fireEvent.click(screen.getByText('Save break settings'));
    expect(save).toHaveBeenCalledWith({ minimum_unpaid_meal_minutes: 45, break_types: [...value.break_types, 'on_duty_meal'] }, 7);
    expect(await screen.findByText('Break settings saved.')).toBeTruthy();
  });

  it('guards the floor, whole minutes and long-break limits, even for a disabled option', () => {
    render(<BreakSettingsCard audience="client" value={value} save={vi.fn()} reload={vi.fn()} />);
    const button = screen.getByText('Save break settings').closest('button')!;
    fireEvent.click(screen.getByLabelText('Lunch break'));
    for (const [field, invalid] of [['Minimum unpaid lunch', ['0', '29', '30.5', '91']], ['Paid rest length', ['', '0', '1.5', '31']]] as const) {
      const input = screen.getByLabelText(new RegExp(field)) as HTMLInputElement;
      const original = input.value;
      for (const raw of invalid) {
        fireEvent.change(input, { target: { value: raw } });
        expect(button.disabled).toBe(true);
      }
      fireEvent.change(input, { target: { value: original } });
      expect(button.disabled).toBe(false);
    }
  });

  it('keeps unsaved values on a conflict and allows a reload', async () => {
    const reload = vi.fn();
    render(<BreakSettingsCard audience="staff" value={value} save={vi.fn().mockRejectedValue(new Error('Policy changed.'))} reload={reload} />);
    const rest = screen.getByLabelText(/Paid rest length/) as HTMLInputElement;
    fireEvent.change(rest, { target: { value: '10' } });
    fireEvent.click(screen.getByText('Save break settings'));
    expect((await screen.findByRole('alert')).textContent).toContain('Policy changed.');
    expect(rest.value).toBe('10');
    fireEvent.click(screen.getByText('Reload settings'));
    expect(reload).toHaveBeenCalledOnce();
  });
});
