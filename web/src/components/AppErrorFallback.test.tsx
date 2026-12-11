// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AppErrorFallback } from './AppErrorFallback';
import { reloadForStaleChunk } from '@/lib/stale-chunk-reload';

vi.mock('@/lib/stale-chunk-reload', () => ({ reloadForStaleChunk: vi.fn() }));

describe('AppErrorFallback', () => {
  afterEach(cleanup);

  it('shows the update state while a stale chunk reloads the page', () => {
    vi.mocked(reloadForStaleChunk).mockReturnValue(true);
    const error = new TypeError('Failed to fetch dynamically imported module: https://payroll.example.test/assets/Reports-abc123.js');
    render(<AppErrorFallback error={error} />);
    expect(reloadForStaleChunk).toHaveBeenCalledWith(error);
    expect(screen.getByRole('status').textContent).toBe('Updating to the latest version…');
    expect(screen.queryByText('Something went wrong')).toBeNull();
  });

  it('shows the error screen when no reload happens', () => {
    vi.mocked(reloadForStaleChunk).mockReturnValue(false);
    render(<AppErrorFallback error={new Error('boom')} />);
    expect(screen.getByRole('heading', { name: 'Something went wrong' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Reload page' })).toBeTruthy();
  });
});
