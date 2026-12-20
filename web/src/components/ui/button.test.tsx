// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { MemoryRouter, Route, Routes } from 'react-router';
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

it('gives size sm a real minimum at every width: 44px on phones, 36px from 640px, 44px on touch', () => {
  render(<Button size="sm">Approve</Button>);
  const classes = screen.getByRole('button', { name: 'Approve' }).classList;
  expect(classes.contains('min-h-11')).toBe(true);
  expect(classes.contains('sm:min-h-9')).toBe(true);
  expect(classes.contains('sm:pointer-coarse:min-h-11')).toBe(true);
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
    expect(el.classList.contains('sm:min-h-9'), el.textContent ?? '').toBe(true);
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

it.each([
  ['disabled', { disabled: true }],
  ['aria-disabled', { 'aria-disabled': true }],
  ['aria-disabled="true"', { 'aria-disabled': 'true' }],
] as const)('gives a ButtonLink with %s no address to open, dims it and takes it out of the Tab order', (_name, off) => {
  const click = vi.fn();
  render(
    <MemoryRouter initialEntries={['/start']}>
      <Routes>
        <Route path="/start" element={<ButtonLink to="/next" replace tabIndex={0} data-testid="next" {...off} onClick={click}>Next</ButtonLink>} />
        <Route path="/next" element={<p>Next page</p>} />
      </Routes>
    </MemoryRouter>,
  );
  const link = screen.getByRole('link', { name: 'Next' });
  expect(link.getAttribute('aria-disabled')).toBe('true');
  // Without an href the browser can't focus it, open it in a new tab or follow a middle-click.
  expect(link.hasAttribute('href')).toBe(false);
  expect(link.hasAttribute('tabindex')).toBe(false);
  expect(link.getAttribute('data-testid')).toBe('next');
  expect([...link.classList]).toEqual(expect.arrayContaining(['aria-disabled:opacity-60', 'aria-disabled:pointer-events-none']));
  fireEvent.click(link);
  expect(click).not.toHaveBeenCalled();
  expect(screen.queryByText('Next page')).toBeNull();
});

it('navigates from an enabled ButtonLink and calls its onClick', () => {
  const click = vi.fn();
  render(
    <MemoryRouter initialEntries={['/start']}>
      <Routes>
        <Route path="/start" element={<ButtonLink to="/next" onClick={click}>Next</ButtonLink>} />
        <Route path="/next" element={<p>Next page</p>} />
      </Routes>
    </MemoryRouter>,
  );
  const link = screen.getByRole('link', { name: 'Next' });
  expect(link.hasAttribute('aria-disabled')).toBe(false);
  fireEvent.click(link);
  expect(click).toHaveBeenCalledOnce();
  expect(screen.getByText('Next page')).toBeTruthy();
});

it('makes size icon a square: 44px on phones and touch, 36px with a mouse from 640px', () => {
  render(<Button size="icon" aria-label="Edit Demo Owner">✎</Button>);
  const classes = [...screen.getByRole('button', { name: 'Edit Demo Owner' }).classList];
  expect(classes).toEqual(expect.arrayContaining([
    'min-h-11', 'min-w-11', 'p-0', 'sm:min-h-9', 'sm:min-w-9', 'sm:pointer-coarse:min-h-11', 'sm:pointer-coarse:min-w-11',
  ]));
});
