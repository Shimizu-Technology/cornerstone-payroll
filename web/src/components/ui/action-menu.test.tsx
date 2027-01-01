// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { ActionMenu } from './action-menu';

afterEach(cleanup);

it('works by keyboard: opens, moves, closes, and hands focus back to its button', async () => {
  const user = userEvent.setup();
  const onVoid = vi.fn();
  render(<MemoryRouter><ActionMenu menuLabel="Payment to Harbor Supply Demo" items={[
    { key: 'print', label: 'Mark Printed', unavailable: 'Add a check number before printing', onSelect: vi.fn() },
    { key: 'open', label: 'Open', to: '/somewhere' },
    { key: 'void', label: 'Void', onSelect: onVoid },
  ]} /></MemoryRouter>);
  const more = screen.getByRole('button', { name: 'More' });
  more.focus();
  await user.keyboard('{ArrowDown}');
  expect(document.activeElement).toBe(screen.getByRole('menuitem', { name: /Mark Printed/ }));
  await user.keyboard('{End}');
  expect(document.activeElement).toBe(screen.getByRole('menuitem', { name: 'Void' }));
  await user.keyboard('{ArrowDown}');
  expect(document.activeElement).toBe(screen.getByRole('menuitem', { name: /Mark Printed/ }));
  await user.keyboard('{Escape}');
  expect(screen.queryByRole('menu')).toBeNull();
  expect(document.activeElement).toBe(more);

  await user.keyboard('{ArrowUp}{Enter}');
  expect(onVoid).toHaveBeenCalledExactlyOnceWith(more);
  expect(screen.queryByRole('menu')).toBeNull();
});

it('lists an action that has to wait, says why, and does nothing when it is chosen', async () => {
  const user = userEvent.setup();
  const onSelect = vi.fn();
  render(<MemoryRouter><ActionMenu menuLabel="Payment" items={[{ key: 'print', label: 'Mark Printed', unavailable: 'Add a check number before printing', onSelect }]} /></MemoryRouter>);
  await user.click(screen.getByRole('button', { name: 'More' }));
  const item = screen.getByRole('menuitem', { name: /Mark Printed.*Add a check number before printing/ });
  expect(item.getAttribute('aria-disabled')).toBe('true');
  await user.click(item);
  expect(onSelect).not.toHaveBeenCalled();
});

it('never grows taller than the screen when its button scrolls out of sight', async () => {
  const user = userEvent.setup();
  render(<MemoryRouter><ActionMenu menuLabel="Payment" items={[{ key: 'void', label: 'Void', onSelect: vi.fn() }]} /></MemoryRouter>);
  const more = screen.getByRole('button', { name: 'More' });
  let top = 300;
  vi.spyOn(more, 'getBoundingClientRect').mockImplementation(() => new DOMRect(300, top, 44, 44));
  await user.click(more);
  const menu = screen.getByRole('menu');
  vi.spyOn(menu, 'getBoundingClientRect').mockImplementation(() => new DOMRect(0, 0, 256, 2000));
  for (const offscreen of [window.innerHeight + 400, -400]) {
    top = offscreen;
    fireEvent(window, new Event('resize'));
    expect(parseFloat(menu.style.top)).toBeGreaterThanOrEqual(8);
    expect(parseFloat(menu.style.top) + parseFloat(menu.style.maxHeight)).toBeLessThanOrEqual(window.innerHeight - 8);
  }
});

it('shows no button when there is nothing to offer', () => {
  render(<MemoryRouter><ActionMenu menuLabel="Payment" items={[]} /></MemoryRouter>);
  expect(screen.queryByRole('button')).toBeNull();
});
