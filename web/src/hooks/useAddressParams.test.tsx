// @vitest-environment jsdom

import { act, cleanup, render, renderHook, screen, waitFor } from '@testing-library/react';
import { createMemoryRouter, RouterProvider, type NavigationType } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { useAddressParams, type ChangeAddress } from './useAddressParams';

// A router whose drawing is up to the test, to draw an address later than it was asked for.
const held = vi.hoisted(() => ({ router: undefined as undefined | { search: string; state: unknown; type: string; setParams: ReturnType<typeof vi.fn> } }));
vi.mock('react-router', async (original) => {
  const real = await original<typeof import('react-router')>();
  return {
    ...real,
    useLocation: () => (held.router ?? real.useLocation()),
    useNavigationType: () => (held.router ? held.router.type as NavigationType : real.useNavigationType()),
    useSearchParams: (() => (held.router ? [new URLSearchParams(held.router.search), held.router.setParams] : real.useSearchParams())) as typeof real.useSearchParams,
  };
});
afterEach(() => { cleanup(); held.router = undefined; });

const setIn = (change: ChangeAddress, key: string, value: string, replace?: boolean) => change((next) => next.set(key, value), replace).toString();

describe('useAddressParams', () => {
  let change: ChangeAddress;
  const set = (key: string, value: string, replace?: boolean) => setIn(change, key, value, replace);
  function Page() {
    const [params, changeAddress] = useAddressParams();
    change = changeAddress;
    return <output>{params.toString()}</output>;
  }
  function open(...entries: string[]) {
    const router = createMemoryRouter([{ path: '*', element: <Page /> }], { initialEntries: entries, initialIndex: entries.length - 1 });
    render(<RouterProvider router={router} />);
    return router;
  }
  const shows = (search: string) => waitFor(() => expect(screen.getByRole('status').textContent).toBe(search));

  it('keeps both of two changes made in one go', async () => {
    const router = open('/returns?assigned=me');
    act(() => {
      set('q', 'o');
      expect(set('view', 'board')).toBe('assigned=me&q=o&view=board');
    });
    await shows('assigned=me&q=o&view=board');
    expect(router.state.location.search).toBe('?assigned=me&q=o&view=board');
  });

  it('starts from where Back or a link went, not from what was asked for before', async () => {
    const router = open('/returns?q=first', '/returns?q=second');
    act(() => { set('view', 'board'); });
    await shows('q=second&view=board');
    await act(() => router.navigate(-1));
    await shows('q=first');
    act(() => { set('page', '2', false); });
    await shows('q=first&page=2');
    await act(() => router.navigate('/returns?type=notice'));
    act(() => { set('view', 'list'); });
    await shows('type=notice&view=list');
  });

  it('isn’t taken back by an earlier change drawn late, and is by Back', () => {
    const setParams = vi.fn();
    const draw = (search: string, state: unknown, type = 'REPLACE') => { held.router = { search, state, type, setParams }; };
    draw('?assigned=me', null, 'POP');
    const { result, rerender } = renderHook(() => useAddressParams()[1]);
    setIn(result.current, 'q', 'o');
    setIn(result.current, 'view', 'board');
    const [first, second] = setParams.mock.calls.map(([, options]) => (options as { state: unknown }).state);

    draw('?assigned=me&q=o', first);
    rerender();
    expect(setIn(result.current, 'lane', '4')).toBe('assigned=me&q=o&view=board&lane=4');
    draw('?assigned=me&q=o&view=board', second);
    rerender();
    expect(setIn(result.current, 'page', '2')).toBe('assigned=me&q=o&view=board&lane=4&page=2');

    // Back to an entry made here earlier: a lower number, and still where the person went.
    draw('?assigned=me&q=o', first, 'POP');
    rerender();
    expect(setIn(result.current, 'page', '2')).toBe('assigned=me&q=o&page=2');
  });
});
