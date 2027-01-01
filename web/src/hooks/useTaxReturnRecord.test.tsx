// @vitest-environment jsdom

import { act, cleanup, renderHook, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import { useTaxReturnRecord } from './useTaxReturnRecord';

const api = vi.hoisted(() => ({ getReturn: vi.fn() }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: api }));

beforeEach(() => { vi.resetAllMocks(); });
afterEach(cleanup);

it('never shows a load error from one return on the next, even after a quiet refresh', async () => {
  api.getReturn.mockResolvedValueOnce({ id: 71 });
  const seen: { asked: number; error?: string }[] = [];
  const { result, rerender } = renderHook(({ id }) => {
    const state = useTaxReturnRecord(id, true);
    seen.push({ asked: id, error: state.loadError?.message });
    return state;
  }, { initialProps: { id: 71 } });
  await waitFor(() => expect(result.current.taxReturn?.id).toBe(71));
  api.getReturn.mockRejectedValueOnce(new ApiError('Offline', 0));
  act(() => result.current.reload());
  await waitFor(() => expect(result.current.loadError).toBeTruthy());

  // A refresh that hasn't answered yet leaves no trace on the next return either.
  api.getReturn.mockReturnValue(new Promise(() => undefined));
  act(() => result.current.refresh());
  rerender({ id: 72 });
  expect(seen.filter((item) => item.asked === 72 && item.error)).toEqual([]);
  expect(result.current.loadError).toBeUndefined();
});
