// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { StrictMode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { AppErrorFallback } from './AppErrorFallback';
import { reloadPage } from '@/lib/reload-page';
import { STALE_CHUNK_RELOAD_KEY, STALE_RELOAD_STALL_MS } from '@/lib/stale-chunk-reload';

// jsdom cannot reload; the stand-in records the call and leaves the page in place,
// as a cancelled "Leave site?" prompt or a stalled request would.
vi.mock('@/lib/reload-page', () => ({ reloadPage: vi.fn() }));

const staleChunk = new TypeError('Failed to fetch dynamically imported module: https://payroll.example.test/assets/Reports-abc123.js');

function renderFallback(error: unknown) {
  return render(<StrictMode><AppErrorFallback error={error} /></StrictMode>);
}

beforeEach(() => {
  vi.useFakeTimers();
  sessionStorage.clear();
  vi.mocked(reloadPage).mockClear();
});

afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

describe('AppErrorFallback', () => {
  it('shows the update state and reloads once, after commit, for a stale chunk', () => {
    const reloadedDuringRender: boolean[] = [];
    vi.mocked(reloadPage).mockImplementation(() => {
      reloadedDuringRender.push(screen.queryByRole('status') === null);
    });

    renderFallback(staleChunk);

    expect(screen.getByRole('status').textContent).toBe('Updating to the latest version…');
    expect(screen.queryByText('Something went wrong')).toBeNull();
    expect(reloadPage).toHaveBeenCalledTimes(1);
    // The update screen was already on the page when the reload began.
    expect(reloadedDuringRender).toEqual([false]);
    expect(sessionStorage.getItem(STALE_CHUNK_RELOAD_KEY)).toBe(__APP_BUILD_ID__);
  });

  it('offers a manual reload when the reload was cancelled or stalled', () => {
    renderFallback(staleChunk);
    act(() => { vi.advanceTimersByTime(STALE_RELOAD_STALL_MS); });

    expect(screen.queryByRole('status')).toBeNull();
    expect(screen.getByRole('heading', { name: 'A new version is ready' })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Reload page' }));
    expect(reloadPage).toHaveBeenCalledTimes(2);
  });

  it('shows the error screen without reloading when this build already had its reload', () => {
    sessionStorage.setItem(STALE_CHUNK_RELOAD_KEY, __APP_BUILD_ID__);
    renderFallback(staleChunk);

    expect(screen.getByRole('heading', { name: 'Something went wrong' })).toBeTruthy();
    expect(reloadPage).not.toHaveBeenCalled();
  });

  it('shows the error screen for other errors', () => {
    renderFallback(new Error('boom'));

    expect(screen.getByRole('heading', { name: 'Something went wrong' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Reload page' })).toBeTruthy();
    expect(reloadPage).not.toHaveBeenCalled();
    expect(sessionStorage.getItem(STALE_CHUNK_RELOAD_KEY)).toBeNull();
  });

  it('leaves a later boundary on the error screen, not stuck updating, after a cancelled reload', () => {
    renderFallback(staleChunk);
    act(() => { vi.advanceTimersByTime(STALE_RELOAD_STALL_MS); });
    cleanup();
    // Same build: the guard already holds it, so no second automatic reload.
    renderFallback(staleChunk);
    expect(screen.getByRole('heading', { name: 'Something went wrong' })).toBeTruthy();
    expect(reloadPage).toHaveBeenCalledTimes(1);
  });
});
