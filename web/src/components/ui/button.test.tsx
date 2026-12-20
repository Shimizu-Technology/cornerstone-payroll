// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { ActionGroup, Button, ButtonLink } from './button';
import { BusyStatus } from './busy-status';

afterEach(cleanup);

it('keeps both label footprints, exposes only the current label, and blocks repeated clicks while busy', () => {
  const click = vi.fn();
  const view = render(<Button loading={false} loadingLabel="Recalculating…" onClick={click}>Recalculate</Button>);
  const button = screen.getByRole('button', { name: 'Recalculate' });
  expect(button.querySelector('[aria-hidden="true"]')?.textContent).toBe('Recalculating…');
  fireEvent.click(button);
  view.rerender(<Button loading loadingLabel="Recalculating…" onClick={click}>Recalculate</Button>);
  expect(screen.getByRole('button', { name: 'Recalculating…' })).toBe(button);
  expect(button).toHaveProperty('disabled', true);
  expect(button.getAttribute('aria-busy')).toBe('true');
  expect(button.querySelector('svg')?.classList.contains('motion-reduce:animate-none')).toBe(true);
  expect(button.querySelector('[aria-hidden="true"]')?.textContent).toBe('Recalculate');
  fireEvent.click(button);
  expect(click).toHaveBeenCalledOnce();
  view.rerender(<Button loading={false} loadingLabel="Recalculating…" onClick={click}>Recalculate</Button>);
  expect(screen.getByRole('button', { name: 'Recalculate' })).toHaveProperty('disabled', false);
});

it('mounts an empty polite live region before work starts and keeps its sizing copy out of announcements', () => {
  const view = render(<BusyStatus busy={false}>Calculating payroll for 52 employees…</BusyStatus>);
  const status = screen.getByRole('status');
  expect(status.getAttribute('aria-live')).toBe('polite');
  expect(status.getAttribute('aria-atomic')).toBe('true');
  expect(status.firstElementChild?.getAttribute('aria-hidden')).toBe('true');
  expect(status.lastElementChild?.textContent).toBe('');
  view.rerender(<BusyStatus busy>Calculating payroll for 52 employees…</BusyStatus>);
  expect(screen.getByRole('status')).toBe(status);
  expect(status.lastElementChild?.textContent).toBe('Calculating payroll for 52 employees…');
});

it('stays on one line by default and wraps a long label only when asked', () => {
  const view = render(<Button>Record decision</Button>);
  const button = screen.getByRole('button', { name: 'Record decision' });
  expect(button.classList.contains('whitespace-nowrap')).toBe(true);
  expect(button.classList.contains('whitespace-normal')).toBe(false);
  view.rerender(<Button wrap>Record decision</Button>);
  expect(button.classList.contains('whitespace-normal')).toBe(true);
  expect(button.classList.contains('whitespace-nowrap')).toBe(false);
  expect(button.hasAttribute('wrap')).toBe(false);
});

it('gives size sm a real minimum at every width: 36px, and 44px on a touch screen', () => {
  render(<Button size="sm">Approve</Button>);
  const classes = screen.getByRole('button', { name: 'Approve' }).classList;
  expect(classes.contains('min-h-9')).toBe(true);
  expect(classes.contains('pointer-coarse:min-h-11')).toBe(true);
  // The old size dropped its minimum above 640px, leaving a ~30px button.
  expect(classes.contains('sm:min-h-0')).toBe(false);
});

it('has success and warning variants with white text on a dark fill', () => {
  const view = render(<Button variant="success">Approve</Button>);
  const button = screen.getByRole('button', { name: 'Approve' });
  expect([...button.classList]).toEqual(expect.arrayContaining(['bg-success-700', 'text-white', 'hover:bg-success-800']));
  view.rerender(<Button variant="warning">Approve</Button>);
  expect([...button.classList]).toEqual(expect.arrayContaining(['bg-warning-700', 'text-white', 'hover:bg-warning-800']));
  expect(button.classList.contains('bg-primary-700')).toBe(false);
});

it('renders a ButtonLink with exactly the classes of the matching Button', () => {
  render(
    <MemoryRouter>
      <Button variant="outline" size="sm">Open</Button>
      <ButtonLink to="/supervisor" variant="outline" size="sm">Open</ButtonLink>
    </MemoryRouter>,
  );
  const link = screen.getByRole('link', { name: 'Open' });
  expect(link.getAttribute('href')).toBe('/supervisor');
  expect(link.className).toBe(screen.getByRole('button', { name: 'Open' }).className);
});

it('gives every action in an ActionGroup the group size, whatever size each one asks for', () => {
  render(
    <MemoryRouter>
      <ActionGroup aria-label="Shift actions" size="sm">
        <Button variant="success">Approve</Button>
        <Button variant="outline" size="lg">Review</Button>
        <ButtonLink to="/history" variant="ghost" size="md">History</ButtonLink>
      </ActionGroup>
    </MemoryRouter>,
  );
  const group = screen.getByRole('group', { name: 'Shift actions' });
  expect([...group.classList]).toEqual(expect.arrayContaining(['flex', 'flex-wrap', 'items-stretch', 'gap-2']));
  for (const el of [...group.children]) {
    expect(el.classList.contains('min-h-9'), el.textContent ?? '').toBe(true);
    expect(el.classList.contains('min-h-12'), el.textContent ?? '').toBe(false);
  }
});

it('lays an equal ActionGroup out as equal columns, and a Button outside a group keeps its own size', () => {
  render(
    <>
      <ActionGroup aria-label="Equal" equal>
        <Button>Approve</Button>
      </ActionGroup>
      <Button size="lg">Alone</Button>
    </>,
  );
  const group = screen.getByRole('group', { name: 'Equal' });
  expect(group.classList.contains('grid')).toBe(true);
  expect(group.className).toContain('grid-cols-[repeat(auto-fit,minmax(min(100%,8rem),1fr))]');
  expect(screen.getByRole('button', { name: 'Alone' }).classList.contains('min-h-12')).toBe(true);
});
