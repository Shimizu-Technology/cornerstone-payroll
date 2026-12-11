// @vitest-environment jsdom
import { cleanup, renderHook, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { TaxPracticeContext } from '@/services/tax-practice';
import { useTaxStaffPeople } from './useTaxStaffPeople';

const mocks = vi.hoisted(() => ({
  api: { listStaffMembers: vi.fn(), listReturns: vi.fn() },
}));

vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));

const context: TaxPracticeContext = {
  organization_id: 1, organization_name: 'Sample Practice', demo: false, user_id: 5, grant_id: 9, tax_role: 'employee',
};

beforeEach(() => {
  vi.resetAllMocks();
});

afterEach(cleanup);

describe('useTaxStaffPeople', () => {
  it('lists the firm from the Tax staff directory for non-admin staff, without the returns fallback', async () => {
    mocks.api.listStaffMembers.mockResolvedValue([
      { id: 7, name: 'Sample Reviewer', tax_role: 'admin' },
      { id: 5, name: 'Avery Preparer', tax_role: 'employee' },
    ]);

    const { result } = renderHook(() => useTaxStaffPeople(context));

    await waitFor(() => expect(result.current).toEqual([
      { id: 5, name: 'Avery Preparer' },
      { id: 7, name: 'Sample Reviewer' },
    ]));
    expect(mocks.api.listStaffMembers).toHaveBeenCalledWith(expect.any(AbortSignal));
    expect(mocks.api.listReturns).not.toHaveBeenCalled();
  });

  it('keeps a currently assigned person whose grant has ended', async () => {
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 5, name: 'Avery Preparer', tax_role: 'employee' }]);

    const { result } = renderHook(() => useTaxStaffPeople(context, { extras: [{ id: 42, name: 'Former Colleague' }] }));

    await waitFor(() => expect(result.current).toEqual([
      { id: 5, name: 'Avery Preparer' },
      { id: 42, name: 'Former Colleague' },
    ]));
  });

  it('does not re-fetch the staff directory when seedReturns gets a new array reference', async () => {
    mocks.api.listStaffMembers.mockResolvedValue([{ id: 5, name: 'Avery Preparer', tax_role: 'employee' }]);
    const firstItems = [{ assigned_to: { id: 5, name: 'Avery Preparer' }, reviewed_by: null }] as never;
    const secondItems = [{ assigned_to: { id: 9, name: 'Second Preparer' }, reviewed_by: null }] as never;

    const { result, rerender } = renderHook(
      ({ items }) => useTaxStaffPeople(context, { seedReturns: items, skipReturnsFetch: true }),
      { initialProps: { items: firstItems } },
    );

    await waitFor(() => expect(result.current).toEqual([{ id: 5, name: 'Avery Preparer' }]));
    rerender({ items: secondItems });
    await waitFor(() => expect(result.current).toEqual([
      { id: 5, name: 'Avery Preparer' },
      { id: 9, name: 'Second Preparer' },
    ]));
    expect(mocks.api.listStaffMembers).toHaveBeenCalledTimes(1);
  });

  it('falls back to people seen on returns when the directory cannot be read', async () => {
    mocks.api.listStaffMembers.mockRejectedValue(new Error('offline'));
    mocks.api.listReturns.mockResolvedValue({
      items: [{ assigned_to: { id: 3, name: 'Return Preparer' }, reviewed_by: null }], page: 1, perPage: 100, total: 1,
    });

    const { result } = renderHook(() => useTaxStaffPeople(context));

    await waitFor(() => expect(result.current).toEqual([{ id: 3, name: 'Return Preparer' }]));
  });
});
