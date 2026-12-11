import { beforeEach, describe, expect, it, vi } from 'vitest';

const mocks = vi.hoisted(() => ({
  prefetchReads: vi.fn((reads: () => void) => reads()),
  appAccess: vi.fn(),
  rollout: vi.fn(),
  notes: vi.fn(),
  tipped: vi.fn(),
  switches: vi.fn(),
}));

vi.mock('@/services/api', () => ({ prefetchReads: mocks.prefetchReads, tippedOccupationsApi: { history: mocks.tipped } }));
vi.mock('@/services/employee-notes-api', () => ({ employeeNotesApi: { list: mocks.notes } }));
vi.mock('@/services/module-switches', () => ({ moduleSwitchesApi: { get: mocks.switches } }));
vi.mock('@/services/employee-app-rollout-api', () => ({
  employeeAppRolloutApi: (...args: unknown[]) => { mocks.rollout(...args); return { employee: mocks.appAccess }; },
}));

import { prefetchEmployeeOverview } from './prefetchEmployeeOverview';

describe('prefetchEmployeeOverview', () => {
  beforeEach(() => vi.clearAllMocks());

  it('starts each Overview panel read with the arguments the panel itself uses', () => {
    prefetchEmployeeOverview(7, 42, true);
    expect(mocks.rollout).toHaveBeenCalledWith(7, 'admin');
    expect(mocks.appAccess).toHaveBeenCalledWith(42);
    expect(mocks.notes).toHaveBeenCalledWith(7, 42);
    expect(mocks.tipped).toHaveBeenCalledWith(42, 7);
    expect(mocks.switches).toHaveBeenCalledWith(7);
  });

  it('leaves the time clock read to people who can see that card', () => {
    prefetchEmployeeOverview(7, 42, false);
    expect(mocks.switches).not.toHaveBeenCalled();
  });

  it('never throws, so a prefetch cannot stop the workspace from loading', () => {
    mocks.notes.mockImplementationOnce(() => { throw new Error('boom'); });
    expect(() => prefetchEmployeeOverview(7, 42, true)).not.toThrow();
  });
});
