// @vitest-environment jsdom
import { renderHook } from '@testing-library/react';
import { expect, it, vi } from 'vitest';
import { useGuamToday } from './useGuamToday';

const clock = vi.hoisted(() => ({ reads: [] as string[] }));
vi.mock('@/lib/payrollBusinessDate', () => ({ guamBusinessDate: () => clock.reads.shift() ?? '2026-12-08' }));

it('catches up at once when Guam midnight passed between the first render and the effect', () => {
  // The first read (initial state) is still Dec 7; by the time the effect runs it is Dec 8.
  clock.reads = ['2026-12-07'];
  const { result } = renderHook(() => useGuamToday());
  expect(result.current).toBe('2026-12-08');
});
