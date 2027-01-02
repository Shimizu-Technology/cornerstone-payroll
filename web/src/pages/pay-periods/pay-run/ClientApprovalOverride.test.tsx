// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { PAYROLL_SOURCE_FRESHNESS_EVENT } from '@/lib/payroll-source-freshness-event';
import { ClientApprovalOverride } from './ClientApprovalOverride';

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

it('points staff to the time check when employee time changed after Cornerstone approved', async () => {
  const staffMessage = "Time changed after Cornerstone approval. Recalculate payroll and approve it again, or record an approved late-correction plan that pays the change through one later payroll. Open the time check on this pay run's Payroll tab to review the changes.";
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response(JSON.stringify({ code: 'payroll_time_changed', error: staffMessage }), { status: 409 })));
  const onDone = vi.fn();
  const refreshed = vi.fn();
  window.addEventListener(PAYROLL_SOURCE_FRESHNESS_EVENT, refreshed);
  try {
    render(<ClientApprovalOverride companyId={3} periodId={12} revisionId={91} onDone={onDone} />);
    fireEvent.click(screen.getByRole('button', { name: 'Approve for client' }));
    fireEvent.change(screen.getByLabelText(/Override reason/), { target: { value: 'Client requested staff approval.' } });
    fireEvent.click(screen.getByRole('checkbox'));
    fireEvent.click(screen.getByRole('button', { name: 'Confirm approval' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('Time changed after Cornerstone approval');
    expect(alert.textContent).toContain("Open the time check on this pay run's Payroll tab");
    await waitFor(() => expect(refreshed).toHaveBeenCalledOnce());
    expect(onDone).not.toHaveBeenCalled();
    expect(screen.getByLabelText(/Override reason/)).toHaveProperty('value', 'Client requested staff approval.');
  } finally {
    window.removeEventListener(PAYROLL_SOURCE_FRESHNESS_EVENT, refreshed);
  }
});

it('stays open, and says so, until the payday has reloaded', async () => {
  vi.stubGlobal('fetch', vi.fn().mockResolvedValue(new Response('{}', { status: 200 })));
  let reloaded!: () => void;
  const onOpenChange = vi.fn();
  render(<ClientApprovalOverride companyId={3} periodId={12} revisionId={91} onOpenChange={onOpenChange}
    onDone={() => new Promise<void>(resolve => { reloaded = resolve; })} />);
  expect(onOpenChange).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: 'Approve for client' }));
  expect(onOpenChange.mock.calls).toEqual([[true]]);
  fireEvent.change(screen.getByLabelText(/Override reason/), { target: { value: 'Client said yes by phone.' } });
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.click(screen.getByRole('button', { name: 'Confirm approval' }));
  await waitFor(() => expect(reloaded).toBeTypeOf('function'));
  expect(onOpenChange.mock.calls).toEqual([[true]]);
  reloaded();
  await waitFor(() => expect(onOpenChange.mock.calls).toEqual([[true], [false]]));
  expect(screen.getByRole('button', { name: 'Approve for client' })).toBeTruthy();
});
