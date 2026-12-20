// @vitest-environment jsdom
// The entry-change list has two ways to load, the ordinary read and an in-place refresh. Whichever
// order they finish in, the newer one stays on screen.
import { act, cleanup, renderHook, waitFor } from '@testing-library/react';
import type { ReactNode } from 'react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EmployeeApiError } from './api';
import { EmployeeSessionContext, type EmployeeSessionValue } from './contexts';
import { useEntryChanges } from './entry-changes-hooks';
import type { EntryChangesState } from './entry-changes-contracts';

interface Read { signal?: AbortSignal; resolve: (data: EntryChangesState) => void; reject: (error: unknown) => void }

const list = (name: string) => ({ name }) as unknown as EntryChangesState;

function open() {
  const reads: Read[] = [];
  const memory = new Map<string, unknown>();
  const reportError = vi.fn();
  const value = {
    state: { status: 'ready', link: { id: '40' } },
    api: {
      entryChanges: (_id: string, signal?: AbortSignal) => new Promise<EntryChangesState>((resolve, reject) => { reads.push({ signal, resolve, reject }); }),
    },
    memory,
    reportError,
  } as unknown as EmployeeSessionValue;
  const wrapper = ({ children }: { children: ReactNode }) => <EmployeeSessionContext.Provider value={value}>{children}</EmployeeSessionContext.Provider>;
  return { reads, memory, reportError, ...renderHook(() => useEntryChanges(true), { wrapper }) };
}

afterEach(cleanup);

describe('useEntryChanges', () => {
  for (const late of ['answers', 'fails'] as const) {
    it(`keeps a finished refresh when the first load ${late} late`, async () => {
      const { reads, memory, reportError, result } = open();
      await waitFor(() => expect(reads).toHaveLength(1));
      let refreshed: Promise<void> | undefined;
      act(() => { refreshed = result.current.refresh(); });
      await act(async () => { reads[1].resolve(list('newer')); await refreshed; });
      expect(result.current.state).toEqual({ status: 'ready', data: list('newer') });
      expect(reads[0].signal?.aborted).toBe(true);

      await act(async () => {
        if (late === 'answers') reads[0].resolve(list('older'));
        else reads[0].reject(new EmployeeApiError('network'));
      });
      expect(result.current.state).toEqual({ status: 'ready', data: list('newer') });
      expect([...memory.values()]).toEqual([list('newer')]);
      expect(reportError).not.toHaveBeenCalled();
    });
  }

  it('keeps the newest of two refreshes', async () => {
    const { reads, result } = open();
    await waitFor(() => expect(reads).toHaveLength(1));
    act(() => { void result.current.refresh(); void result.current.refresh(); });
    await act(async () => { reads[2].resolve(list('newest')); });
    await act(async () => { reads[1].resolve(list('older refresh')); });
    expect(result.current.state).toEqual({ status: 'ready', data: list('newest') });
  });
});
