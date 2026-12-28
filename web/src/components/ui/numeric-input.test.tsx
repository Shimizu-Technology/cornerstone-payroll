// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState } from 'react';
import { afterEach, expect, it, vi } from 'vitest';
import { NumericInput } from './numeric-input';

afterEach(cleanup);

function Controlled({ initial, onValueChange, ...props }: { initial: number; onValueChange: (value: number | null) => void; restoreOnEmpty?: boolean; readOnly?: boolean }) {
  const [value, setValue] = useState<number | null>(initial);
  return <NumericInput aria-label="Amount" value={value} onValueChange={(next) => { setValue(next); onValueChange(next); }} {...props} />;
}

it('does not report a change when the field is left untouched', () => {
  const onValueChange = vi.fn();
  render(<Controlled initial={12} onValueChange={onValueChange} />);
  const input = screen.getByRole('textbox', { name: 'Amount' });
  fireEvent.focus(input);
  fireEvent.blur(input);
  expect(onValueChange).not.toHaveBeenCalled();
});

it('restores the value from before editing when a restoreOnEmpty field is cleared digit by digit', () => {
  const onValueChange = vi.fn();
  render(<Controlled initial={2026} onValueChange={onValueChange} restoreOnEmpty />);
  const input = screen.getByRole('textbox', { name: 'Amount' }) as HTMLInputElement;
  fireEvent.focus(input);
  for (const draft of ['202', '20', '2', '']) fireEvent.change(input, { target: { value: draft } });
  // A blank field already reports the restored value, so Enter would save 2026.
  expect(onValueChange).toHaveBeenLastCalledWith(2026);
  fireEvent.blur(input);
  expect(input.value).toBe('2026');
});

it.each([['a click', (user: ReturnType<typeof userEvent.setup>, input: HTMLElement) => user.click(input)], ['Tab', (user: ReturnType<typeof userEvent.setup>) => user.tab()]])('replaces the old number when typing after %s', async (_how, enter) => {
  const user = userEvent.setup();
  const onValueChange = vi.fn();
  render(<Controlled initial={80} onValueChange={onValueChange} />);
  const input = screen.getByRole('textbox', { name: 'Amount' }) as HTMLInputElement;
  await enter(user, input);
  await user.keyboard('90');
  expect(input.value).toBe('90');
  expect(onValueChange).toHaveBeenLastCalledWith(90);
});

it('lets a second click place the cursor to edit part of the number', async () => {
  const user = userEvent.setup();
  render(<Controlled initial={80} onValueChange={vi.fn()} />);
  const input = screen.getByRole('textbox', { name: 'Amount' }) as HTMLInputElement;
  await user.click(input);
  expect([input.selectionStart, input.selectionEnd]).toEqual([0, 2]);
  await user.click(input);
  expect(input.selectionStart).toBe(input.selectionEnd);
});

it('replaces the number on the first click even when the window focused the box by itself', async () => {
  const user = userEvent.setup();
  render(<Controlled initial={80} onValueChange={vi.fn()} />);
  const input = screen.getByRole('textbox', { name: 'Amount' }) as HTMLInputElement;
  input.focus();
  await user.click(input);
  await user.keyboard('90');
  expect(input.value).toBe('90');
  // Typing counts as being in the box: the next click places the cursor.
  await user.click(input);
  expect(input.selectionStart).toBe(input.selectionEnd);
});

it('keeps what someone dragged over, and stops Safari from dropping the selection', () => {
  render(<Controlled initial={8055} onValueChange={vi.fn()} />);
  const input = screen.getByRole('textbox', { name: 'Amount' }) as HTMLInputElement;
  fireEvent.mouseDown(input);
  input.focus();
  // fireEvent answers false when the default was stopped.
  expect(fireEvent.mouseUp(input)).toBe(false);
  expect([input.selectionStart, input.selectionEnd]).toEqual([0, 4]);
  input.blur();
  fireEvent.mouseDown(input);
  input.focus();
  input.setSelectionRange(1, 3);
  expect(fireEvent.mouseUp(input)).toBe(true);
  expect([input.selectionStart, input.selectionEnd]).toEqual([1, 3]);
});

it('leaves a read-only number alone', async () => {
  const user = userEvent.setup();
  const onValueChange = vi.fn();
  render(<Controlled initial={80} onValueChange={onValueChange} readOnly />);
  const input = screen.getByRole('textbox', { name: 'Amount' }) as HTMLInputElement;
  await user.click(input);
  await user.keyboard('90');
  expect(input.selectionStart).toBe(input.selectionEnd);
  expect(input.value).toBe('80');
  expect(onValueChange).not.toHaveBeenCalled();
});

it('a right click does not use up the first click', () => {
  render(<Controlled initial={80} onValueChange={vi.fn()} />);
  const input = screen.getByRole('textbox', { name: 'Amount' }) as HTMLInputElement;
  input.focus();
  fireEvent.mouseDown(input, { button: 2 });
  fireEvent.mouseUp(input, { button: 2 });
  input.setSelectionRange(1, 1);
  fireEvent.mouseDown(input);
  fireEvent.mouseUp(input);
  expect([input.selectionStart, input.selectionEnd]).toEqual([0, 2]);
});
