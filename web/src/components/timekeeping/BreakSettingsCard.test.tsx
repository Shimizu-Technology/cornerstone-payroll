// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { BreakSettingsCard, type BreakOption, type BreakPolicy } from './BreakSettingsCard';

const builtInLunch: BreakOption = {
  id: 'built_in:unpaid_meal',
  company_break_type_id: null,
  built_in_key: 'unpaid_meal',
  name: 'Lunch',
  kind: 'unpaid_meal',
  paid: false,
  expected_minutes: 30,
  minimum_unpaid_minutes: 30,
};

const value: BreakPolicy = {
  break_types: ['paid_rest', 'unpaid_meal'],
  rest_break_minutes: 15,
  minimum_unpaid_meal_minutes: 30,
  long_rest_threshold_minutes: 30,
  long_meal_threshold_minutes: 90,
  meal_relief_question: false,
  version: 7,
};

const lunchOnly: BreakPolicy = { ...value, break_types: ['unpaid_meal'], break_options: [builtInLunch] };

afterEach(cleanup);

describe('Break settings', () => {
  it.each(['client', 'staff'] as const)('shows live pay rules and saves only edits for %s', async (audience) => {
    const save = vi.fn().mockResolvedValue(undefined);
    render(<BreakSettingsCard audience={audience} value={value} save={save} reload={vi.fn()} />);
    const meal = screen.getByLabelText('Minimum unpaid lunch (minutes)') as HTMLInputElement;
    expect(meal.min).toBe('30');
    expect(screen.getByText(/A lunch of at least 30 minutes counts as unpaid with no question asked/)).toBeTruthy();
    fireEvent.change(meal, { target: { value: '45' } });
    fireEvent.click(screen.getByLabelText(/^On-duty meal \(advanced\)/));
    expect(screen.getByText(/A lunch of at least 45 minutes/)).toBeTruthy();
    expect(screen.getByText('How breaks are paid under federal and Guam rules')).toBeTruthy();
    expect(screen.getByText(/29 CFR 785.18/)).toBeTruthy();
    expect(screen.getByText(/29 CFR 785.19/)).toBeTruthy();
    fireEvent.click(screen.getByText('Save break settings'));
    expect(save).toHaveBeenCalledWith({ minimum_unpaid_meal_minutes: 45, break_types: [...value.break_types, 'on_duty_meal'] }, 7);
    expect(await screen.findByText('Break settings saved.')).toBeTruthy();
  });

  it('offers lunch only by default, with short paid breaks opt-in and on-duty meals advanced', () => {
    render(<BreakSettingsCard audience="client" value={lunchOnly} save={vi.fn()} reload={vi.fn()} />);
    expect((screen.getByLabelText(/^Lunch break \(unpaid, 30\+ min\)/) as HTMLInputElement).checked).toBe(true);
    expect((screen.getByLabelText(/^Short paid breaks \(rest\)/) as HTMLInputElement).checked).toBe(false);
    expect((screen.getByLabelText(/^On-duty meal \(advanced\)/) as HTMLInputElement).checked).toBe(false);
  });

  it('turns the "I did no work" question on and off and explains each mode', async () => {
    const save = vi.fn().mockResolvedValue(undefined);
    render(<BreakSettingsCard audience="client" value={lunchOnly} save={save} reload={vi.fn()} />);
    const toggle = screen.getByLabelText(/^Ask “I did no work” after lunch/) as HTMLInputElement;
    expect(toggle.checked).toBe(false);
    expect(screen.getByText(/Off: lunches that meet the minimum count as unpaid/)).toBeTruthy();
    fireEvent.click(toggle);
    expect(screen.getByText(/Workers answer after each lunch/)).toBeTruthy();
    expect(screen.getByText(/did no work for the entire break/)).toBeTruthy();
    expect(screen.getByText(/lasting at least 30 minutes/)).toBeTruthy();
    fireEvent.click(screen.getByText('Save break settings'));
    expect(save).toHaveBeenCalledWith({ meal_relief_question: true }, 7);
    expect(await screen.findByText('Break settings saved.')).toBeTruthy();
  });

  it('guards the floor, whole minutes and long-break limits, even for a disabled option', () => {
    render(<BreakSettingsCard audience="client" value={value} save={vi.fn()} reload={vi.fn()} />);
    const button = screen.getByText('Save break settings').closest('button')!;
    fireEvent.click(screen.getByLabelText(/^Lunch break \(unpaid/));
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

  it('adds a custom paid break, refuses an unpaid break under 30 minutes in plain words, and saves the list', async () => {
    const saveBreakTypes = vi.fn().mockResolvedValue(undefined);
    render(<BreakSettingsCard audience="client" value={lunchOnly} save={vi.fn()} saveBreakTypes={saveBreakTypes} reload={vi.fn()} />);
    fireEvent.click(screen.getByText('Customize break types'));
    const form = screen.getByRole('form', { name: 'Your own break types' });
    expect((within(form).getAllByLabelText('Name')[0] as HTMLInputElement).value).toBe('Lunch');
    fireEvent.click(within(form).getByText('Add a break'));
    const names = within(form).getAllByLabelText('Name');
    fireEvent.change(names[1], { target: { value: 'Dinner' } });
    const kinds = within(form).getAllByLabelText('Paid or unpaid');
    fireEvent.change(kinds[1], { target: { value: 'unpaid_meal' } });
    const minimums = within(form).getAllByLabelText('Unpaid minimum (min)');
    fireEvent.change(minimums[1], { target: { value: '20' } });
    expect(within(form).getByText(/An unpaid break needs a minimum of at least 30 minutes/)).toBeTruthy();
    const saveButton = within(form).getByText('Save break types').closest('button')!;
    expect(saveButton.disabled).toBe(true);
    fireEvent.change(kinds[1], { target: { value: 'paid_rest' } });
    fireEvent.change(within(form).getAllByLabelText('Length (min)')[1], { target: { value: '10' } });
    expect(saveButton.disabled).toBe(false);
    fireEvent.click(saveButton);
    expect(saveBreakTypes).toHaveBeenCalledWith([
      { built_in_key: 'unpaid_meal', name: 'Lunch', kind: 'unpaid_meal', expected_minutes: 30, minimum_unpaid_minutes: 30 },
      { name: 'Dinner', kind: 'paid_rest', expected_minutes: 10, minimum_unpaid_minutes: null },
    ], 7);
    expect(await screen.findByText('Break types saved.')).toBeTruthy();
  });

  it('drops the built-in key when an unsaved built-in changes paid or unpaid, even if changed back', async () => {
    const saveBreakTypes = vi.fn().mockResolvedValue(undefined);
    render(<BreakSettingsCard audience="client" value={lunchOnly} save={vi.fn()} saveBreakTypes={saveBreakTypes} reload={vi.fn()} />);
    fireEvent.click(screen.getByText('Customize break types'));
    const form = screen.getByRole('form', { name: 'Your own break types' });
    const kind = within(form).getAllByLabelText('Paid or unpaid')[0];
    fireEvent.change(kind, { target: { value: 'paid_rest' } });
    fireEvent.change(within(form).getAllByLabelText('Length (min)')[0], { target: { value: '15' } });
    fireEvent.click(within(form).getByText('Save break types').closest('button')!);
    expect(saveBreakTypes).toHaveBeenLastCalledWith([
      { name: 'Lunch', kind: 'paid_rest', expected_minutes: 15, minimum_unpaid_minutes: null },
    ], 7);
    expect(await screen.findByText('Break types saved.')).toBeTruthy();

    fireEvent.click(screen.getByText('Customize break types'));
    const again = screen.getByRole('form', { name: 'Your own break types' });
    const select = within(again).getAllByLabelText('Paid or unpaid')[0];
    fireEvent.change(select, { target: { value: 'paid_rest' } });
    fireEvent.change(select, { target: { value: 'unpaid_meal' } });
    fireEvent.click(within(again).getByText('Save break types').closest('button')!);
    expect(saveBreakTypes).toHaveBeenLastCalledWith([
      { name: 'Lunch', kind: 'unpaid_meal', expected_minutes: 30, minimum_unpaid_minutes: 30 },
    ], 7);
  });

  it('blocks duplicate names and locks paid or unpaid once a type is saved', () => {
    const custom: BreakPolicy = {
      ...lunchOnly,
      custom_break_types: true,
      break_options: [
        { ...builtInLunch, id: '12', company_break_type_id: '12', name: 'Lunch' },
        { id: '13', company_break_type_id: '13', built_in_key: null, name: 'Coffee', kind: 'paid_rest', paid: true, expected_minutes: 10, minimum_unpaid_minutes: null },
      ],
    };
    render(<BreakSettingsCard audience="staff" value={custom} save={vi.fn()} saveBreakTypes={vi.fn()} reload={vi.fn()} />);
    const offered = screen.getByRole('list', { name: 'Offered breaks' });
    expect(within(offered).getByText('Coffee')).toBeTruthy();
    expect(within(offered).getByText('Paid · about 10 min')).toBeTruthy();
    expect(screen.queryByLabelText(/^Short paid breaks/)).toBeNull();
    fireEvent.click(screen.getByText('Edit break types'));
    const form = screen.getByRole('form', { name: 'Your own break types' });
    for (const select of within(form).getAllByLabelText('Paid or unpaid')) expect((select as HTMLSelectElement).disabled).toBe(true);
    fireEvent.change(within(form).getAllByLabelText('Name')[1], { target: { value: 'lunch' } });
    expect(within(form).getByText('Each break needs its own name.')).toBeTruthy();
    expect(within(form).getByText('Save break types').closest('button')!.disabled).toBe(true);
  });

  const customDinner: BreakPolicy = {
    ...lunchOnly,
    custom_break_types: true,
    break_options: [
      { ...builtInLunch, id: '12', company_break_type_id: '12', name: 'Lunch' },
      { ...builtInLunch, id: '14', company_break_type_id: '14', built_in_key: null, name: 'Dinner', expected_minutes: 60, minimum_unpaid_minutes: 45 },
    ],
  };

  it('quotes each custom unpaid break’s own minimum in both question modes', () => {
    render(<BreakSettingsCard audience="staff" value={customDinner} save={vi.fn()} reload={vi.fn()} />);
    expect(screen.getByText(/A lunch of at least the break’s configured minimum \(Lunch: 30 min, Dinner: 45 min\) counts as unpaid/)).toBeTruthy();
    expect(screen.queryByText(/A lunch of at least 30 minutes/)).toBeNull();
    fireEvent.click(screen.getByLabelText(/^Ask “I did no work” after lunch/));
    expect(screen.getByText(/lasting at least the break’s configured minimum \(Lunch: 30 min, Dinner: 45 min\)/)).toBeTruthy();
  });

  it('locks every editor control while a save is pending and while the editor is disabled', async () => {
    let finish: () => void = () => {};
    const saveBreakTypes = vi.fn(() => new Promise<void>((resolve) => { finish = resolve; }));
    render(<BreakSettingsCard audience="staff" value={customDinner} save={vi.fn()} saveBreakTypes={saveBreakTypes} reload={vi.fn()} />);
    fireEvent.click(screen.getByText('Edit break types'));
    const form = screen.getByRole('form', { name: 'Your own break types' });
    const controls = () => [
      ...within(form).getAllByLabelText('Name'),
      ...within(form).getAllByLabelText('Length (min)'),
      ...within(form).getAllByLabelText('Unpaid minimum (min)'),
      within(form).getByText('Add a break').closest('button')!,
      within(form).getByText('Archive Dinner').closest('button')!,
      within(form).getByText('Cancel').closest('button')!,
    ];
    for (const control of controls()) expect(control.matches(':disabled')).toBe(false);

    // The settings form above has unsaved edits: the editor is disabled and can't save.
    const relief = screen.getByLabelText(/^Ask “I did no work” after lunch/);
    fireEvent.click(relief);
    for (const control of controls()) expect(control.matches(':disabled')).toBe(true);
    fireEvent.submit(form);
    expect(saveBreakTypes).not.toHaveBeenCalled();
    fireEvent.click(relief);

    fireEvent.change(within(form).getAllByLabelText('Length (min)')[1], { target: { value: '50' } });
    fireEvent.click(within(form).getByText('Save break types').closest('button')!);
    expect(saveBreakTypes).toHaveBeenCalledTimes(1);
    for (const control of controls()) expect(control.matches(':disabled')).toBe(true);
    finish();
    expect(await screen.findByText('Break types saved.')).toBeTruthy();
  });
});
