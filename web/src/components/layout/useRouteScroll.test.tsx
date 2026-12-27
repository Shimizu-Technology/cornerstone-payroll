// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { Link, Outlet, RouterProvider, createMemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { useRouteScroll } from './useRouteScroll';

// The app scroller is the document on a phone and <main> on a computer; here it is one stand-in.
const scroll = vi.hoisted(() => ({ el: { scrollTop: 0 }, listeners: [] as Array<() => void> }));
vi.mock('@/lib/app-scroll', () => ({
  appScroller: () => scroll.el,
  onAppScroll: (_from: unknown, listener: () => void) => {
    scroll.listeners.push(listener);
    return () => { scroll.listeners = scroll.listeners.filter(item => item !== listener); };
  },
}));

function scrollTo(y: number): void {
  scroll.el.scrollTop = y;
  scroll.listeners.forEach(listener => listener());
}

function Shell() {
  useRouteScroll();
  return <Outlet />;
}

function makeRouter() {
  return createMemoryRouter([{ element: <Shell />, children: [
    { path: '/', element: <><h1>Home</h1><Link to="/payday/9">Open payday</Link><Link to="/reports#cost">This year&apos;s cost</Link></> },
    { path: '/payday/9', element: <><h1>Payday</h1><Link to="/payday/9?who=2">Only Mia</Link><Link to="/payday/9/checks" preventScrollReset>Checks tab</Link></> },
    { path: '/payday/9/checks', element: <h1>Checks</h1> },
    { path: '/reports', element: <><h1>Reports</h1><div id="cost">Cost</div></> },
  ] }], { initialEntries: ['/'] });
}

const scrolledInto = vi.fn();
beforeEach(() => {
  scroll.el.scrollTop = 0;
  scrolledInto.mockReset();
  Element.prototype.scrollIntoView = function scrollIntoView(this: Element) { scrolledInto(this.id); };
});
afterEach(cleanup);

it('opens another page at the top, and Back returns to where the person left', async () => {
  const router = makeRouter();
  render(<RouterProvider router={router} />);
  scrollTo(640);
  fireEvent.click(screen.getByRole('link', { name: 'Open payday' }));
  expect(await screen.findByRole('heading', { name: 'Payday' })).toBeTruthy();
  expect(scroll.el.scrollTop).toBe(0);

  scrollTo(120);
  await act(() => router.navigate(-1));
  expect(screen.getByRole('heading', { name: 'Home' })).toBeTruthy();
  expect(scroll.el.scrollTop).toBe(640);

  await act(() => router.navigate(1));
  expect(screen.getByRole('heading', { name: 'Payday' })).toBeTruthy();
  expect(scroll.el.scrollTop).toBe(120);
});

it('keeps the place when only a filter in the address changes, or a tab asks to', async () => {
  const router = makeRouter();
  render(<RouterProvider router={router} />);
  fireEvent.click(screen.getByRole('link', { name: 'Open payday' }));
  await screen.findByRole('heading', { name: 'Payday' });
  scrollTo(300);
  fireEvent.click(screen.getByRole('link', { name: 'Only Mia' }));
  expect(router.state.location.search).toBe('?who=2');
  expect(scroll.el.scrollTop).toBe(300);
  fireEvent.click(screen.getByRole('link', { name: 'Checks tab' }));
  expect(await screen.findByRole('heading', { name: 'Checks' })).toBeTruthy();
  expect(scroll.el.scrollTop).toBe(300);
});

it('goes to the section a link names', async () => {
  const router = makeRouter();
  render(<RouterProvider router={router} />);
  scrollTo(500);
  fireEvent.click(screen.getByRole('link', { name: "This year's cost" }));
  expect(await screen.findByRole('heading', { name: 'Reports' })).toBeTruthy();
  expect(scrolledInto).toHaveBeenCalledWith('cost');
});
