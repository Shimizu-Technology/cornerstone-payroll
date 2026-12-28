// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { Link, Outlet, RouterProvider, createBrowserRouter, createMemoryRouter } from 'react-router';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { useRouteScroll } from './useRouteScroll';

// The app scroller is the document on a phone and <main> on a computer; here it is one stand-in.
// It clamps like a real scroller: a page shorter than `max` can't scroll past it.
const scroll = vi.hoisted(() => {
  const el = {
    top: 0, max: Infinity, clientHeight: 500,
    get scrollTop() { return this.top; },
    set scrollTop(value: number) { this.top = Math.min(value, this.max); },
    get scrollHeight() { return this.max === Infinity ? 100_000 : this.max + this.clientHeight; },
  };
  return { el, listeners: [] as Array<() => void> };
});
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

const routes = [{ element: <Shell />, children: [
  { path: '/', element: <><h1>Home</h1><Link to="/payday/9">Open payday</Link><Link to="/reports#cost">This year&apos;s cost</Link></> },
  { path: '/payday/9', element: <><h1>Payday</h1><Link to="/payday/9?who=2">Only Mia</Link><Link to="/payday/9/checks" preventScrollReset>Checks tab</Link></> },
  { path: '/payday/9/checks', element: <h1>Checks</h1> },
  { path: '/reports', element: <><h1>Reports</h1><Link to="#cost">See every year</Link><div id="cost">Cost</div></> },
] }];

function makeRouter(at: { initialEntries: string[]; initialIndex?: number } = { initialEntries: ['/'] }) {
  return createMemoryRouter(routes, at);
}

const scrolledInto = vi.fn();
beforeEach(() => {
  scroll.el.max = Infinity;
  scroll.el.scrollTop = 0;
  scrolledInto.mockReset();
  // A section sits 700 down the page.
  Element.prototype.scrollIntoView = function scrollIntoView(this: Element) { scrolledInto(this.id); scroll.el.scrollTop = 700; };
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

  // Neither entry was scrolled, but each kept 300 as its own place: Back and Forward return there.
  scroll.el.scrollTop = 0;
  await act(() => router.navigate(-1));
  expect(router.state.location.search).toBe('?who=2');
  expect(scroll.el.scrollTop).toBe(300);
  scroll.el.scrollTop = 0;
  await act(() => router.navigate(1));
  expect(screen.getByRole('heading', { name: 'Checks' })).toBeTruthy();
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

// A memory router's first entry is always keyed "default", which earlier tests saved; these start later in the history.
it('goes Back to the top of a page that was never scrolled, and after a reload', async () => {
  const router = makeRouter({ initialEntries: ['/reports', '/'], initialIndex: 1 });
  render(<RouterProvider router={router} />);
  fireEvent.click(screen.getByRole('link', { name: 'Open payday' }));
  await screen.findByRole('heading', { name: 'Payday' });
  scrollTo(400);
  await act(() => router.navigate(-1));
  expect(screen.getByRole('heading', { name: 'Home' })).toBeTruthy();
  expect(scroll.el.scrollTop).toBe(0);
  cleanup();

  // A reloaded tab: the history entries are there, but nothing was saved for them.
  const reloaded = makeRouter({ initialEntries: ['/reports', '/', '/payday/9'], initialIndex: 2 });
  render(<RouterProvider router={reloaded} />);
  scrollTo(520);
  await act(() => reloaded.navigate(-1));
  expect(screen.getByRole('heading', { name: 'Home' })).toBeTruthy();
  expect(scroll.el.scrollTop).toBe(0);
});

it("keeps a page's saved place when the person moves on before a restore could reach it", async () => {
  const router = makeRouter({ initialEntries: ['/reports', '/'], initialIndex: 1 });
  render(<RouterProvider router={router} />);
  scrollTo(640);
  fireEvent.click(screen.getByRole('link', { name: 'Open payday' }));
  await screen.findByRole('heading', { name: 'Payday' });
  scrollTo(120);

  // Back while Home is still loading and too short to reach 640, then Forward before it loads.
  scroll.el.max = 100;
  await act(() => router.navigate(-1));
  expect(scroll.el.scrollTop).toBe(100);
  await act(() => router.navigate(1));
  scroll.el.max = Infinity;
  await act(() => router.navigate(-1));
  expect(screen.getByRole('heading', { name: 'Home' })).toBeTruthy();
  expect(scroll.el.scrollTop).toBe(640);
});

it('goes Back to the top after a section link on a page that was never scrolled', async () => {
  const router = makeRouter({ initialEntries: ['/', '/reports'], initialIndex: 1 });
  render(<RouterProvider router={router} />);
  fireEvent.click(screen.getByRole('link', { name: 'See every year' }));
  expect(scrolledInto).toHaveBeenCalledWith('cost');
  expect(scroll.el.scrollTop).toBe(700);

  await act(() => router.navigate(-1));
  expect(router.state.location.hash).toBe('');
  expect(scroll.el.scrollTop).toBe(0);
});

it('goes to the section again when the same link is pressed after scrolling away', async () => {
  const router = makeRouter({ initialEntries: ['/', '/reports'], initialIndex: 1 });
  render(<RouterProvider router={router} />);
  fireEvent.click(screen.getByRole('link', { name: 'See every year' }));
  expect(scroll.el.scrollTop).toBe(700);
  fireEvent.wheel(window);
  scrollTo(0);
  scrolledInto.mockReset();
  fireEvent.click(screen.getByRole('link', { name: 'See every year' }));
  expect(scrolledInto).toHaveBeenCalledWith('cost');
  expect(scroll.el.scrollTop).toBe(700);

  // A filter keeps the place, with the section still in the address.
  fireEvent.wheel(window);
  scrollTo(120);
  await act(() => router.navigate('/reports?year=2026#cost'));
  expect(scroll.el.scrollTop).toBe(120);
});

it('goes Back to the top of the first page opened, when a filter was chosen before any scrolling', async () => {
  const router = makeRouter({ initialEntries: ['/payday/9?first=1'] });
  render(<RouterProvider router={router} />);
  fireEvent.click(screen.getByRole('link', { name: 'Only Mia' }));
  scrollTo(500);
  await act(() => router.navigate(-1));
  expect(router.state.location.search).toBe('?first=1');
  expect(scroll.el.scrollTop).toBe(0);
});

const pause = (ms: number) => act(() => new Promise<void>(resolve => { setTimeout(resolve, ms); }));

it('keeps trying while a page that fits the screen is still loading', async () => {
  const router = makeRouter({ initialEntries: ['/reports', '/'], initialIndex: 1 });
  render(<RouterProvider router={router} />);
  scrollTo(640);
  fireEvent.click(screen.getByRole('link', { name: 'Open payday' }));
  await screen.findByRole('heading', { name: 'Payday' });

  // Back to Home while it shows only a loading line: it fits the screen, so it sits at its top.
  scroll.el.max = 0;
  await act(() => router.navigate(-1));
  expect(scroll.el.scrollTop).toBe(0);
  await pause(1100);
  // Its data arrives a second later: the place is still reached.
  scroll.el.max = Infinity;
  await pause(100);
  expect(scroll.el.scrollTop).toBe(640);
});

it("doesn't save a half-way place when a link is clicked while a page is still settling", async () => {
  const router = makeRouter({ initialEntries: ['/reports', '/'], initialIndex: 1 });
  render(<RouterProvider router={router} />);
  scrollTo(640);
  fireEvent.click(screen.getByRole('link', { name: 'Open payday' }));
  await screen.findByRole('heading', { name: 'Payday' });

  // Back while Home is still too short to reach 640, then a click on a link straight away.
  scroll.el.max = 100;
  await act(() => router.navigate(-1));
  fireEvent.pointerDown(screen.getByRole('link', { name: 'Open payday' }));
  fireEvent.click(screen.getByRole('link', { name: 'Open payday' }));
  await screen.findByRole('heading', { name: 'Payday' });

  scroll.el.max = Infinity;
  await act(() => router.navigate(-1));
  expect(screen.getByRole('heading', { name: 'Home' })).toBeTruthy();
  expect(scroll.el.scrollTop).toBe(640);
});

// What a browser does for a plain <a href="#cost">: it adds an entry with no router state, which the
// router keys "default" like the page's own first entry, scrolls to the section, and fires popstate.
it('goes Back to where the page was after a plain #link, like the browser does without the app', async () => {
  window.history.replaceState(null, '', '/reports');
  const router = createBrowserRouter(routes);
  render(<RouterProvider router={router} />);
  await screen.findByRole('heading', { name: 'Reports' });
  const plainLink = async (): Promise<void> => {
    await act(async () => {
      window.history.pushState(null, '', '/reports#cost');
      scrollTo(700); // the browser's scroll to the section can come before the router has caught up
      window.dispatchEvent(new PopStateEvent('popstate', { state: null }));
    });
    expect(router.state.location.hash).toBe('#cost');
    expect(router.state.location.key).toBe('default');
  };
  const back = async (): Promise<void> => {
    await act(async () => { window.history.back(); await new Promise(resolve => { setTimeout(resolve, 30); }); });
    expect(router.state.location.hash).toBe('');
  };

  // Never scrolled: Back to its top.
  await plainLink();
  await back();
  expect(scroll.el.scrollTop).toBe(0);

  // Scrolled to 300 first: Back to 300.
  fireEvent.wheel(window);
  scrollTo(300);
  await plainLink();
  await back();
  expect(scroll.el.scrollTop).toBe(300);
  router.dispose();
  window.history.replaceState(null, '', '/');
});

it('goes to a plain #link section again after the person scrolled away from it', async () => {
  window.history.replaceState(null, '', '/reports');
  const router = createBrowserRouter(routes);
  render(<><a href="#cost">Address</a><RouterProvider router={router} /></>);
  await screen.findByRole('heading', { name: 'Reports' });
  // What a browser does with a plain #link, to one section and then another.
  const press = async (hash: string): Promise<void> => {
    await act(async () => {
      if (hash === '#cost') fireEvent.click(screen.getByRole('link', { name: 'Address' }));
      window.history.pushState(null, '', `/reports${hash}`);
      if (hash === '#cost') scrollTo(700);
      window.dispatchEvent(new PopStateEvent('popstate', { state: null }));
    });
  };
  await press('#cost');
  expect(scroll.el.scrollTop).toBe(700);
  fireEvent.wheel(window);
  scrollTo(0);
  await press('#other');
  fireEvent.wheel(window);
  scrollTo(40);
  await press('#cost');
  expect(scroll.el.scrollTop).toBe(700);
  router.dispose();
  window.history.replaceState(null, '', '/');
});
