// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from './action-feedback';
import { feedbackErrorMessage, runWithFeedback, useRunWithFeedback } from './run-with-feedback';

afterEach(() => { cleanup(); vi.useRealTimers(); });

describe('runWithFeedback', () => {
  it('reports success in plain words and returns the value', async () => {
    const notify = vi.fn();
    const outcome = await runWithFeedback(notify, async () => 3, { success: count => `Saved ${count} changes.`, error: 'Changes were not saved.' });
    expect(outcome).toEqual({ ok: true, value: 3 });
    expect(notify).toHaveBeenCalledWith({ tone: 'success', message: 'Saved 3 changes.' });
  });

  it('stays quiet when the success message is empty', async () => {
    const notify = vi.fn();
    await runWithFeedback(notify, async () => null, { success: () => null, error: 'Not saved.' });
    expect(notify).not.toHaveBeenCalled();
  });

  it('reports the failure message, or the fallback when there is none', async () => {
    const notify = vi.fn();
    const failed = await runWithFeedback(notify, async () => { throw new Error('Pay date is closed.'); }, { success: 'Saved.', error: 'Not saved.' });
    expect(failed).toMatchObject({ ok: false, message: 'Pay date is closed.' });
    await runWithFeedback(notify, async () => { throw { status: 500 }; }, { success: 'Saved.', error: 'Not saved.' });
    expect(notify.mock.calls).toEqual([[{ tone: 'error', message: 'Pay date is closed.' }], [{ tone: 'error', message: 'Not saved.' }]]);
  });

  it('keeps silent failures out of the toast but still returns them', async () => {
    const notify = vi.fn();
    const cancelled = new Error('cancelled');
    const outcome = await runWithFeedback(notify, async () => { throw cancelled; }, { success: 'Saved.', error: 'Not saved.', silent: error => error === cancelled });
    expect(outcome).toMatchObject({ ok: false, error: cancelled });
    expect(notify).not.toHaveBeenCalled();
  });

  it('saves, then refreshes; a failed refresh is one warning that the change was saved', async () => {
    const notify = vi.fn();
    const refreshed = await runWithFeedback(notify, async () => 'ok', { success: 'Check voided.', error: 'Not voided.', refresh: async () => undefined });
    expect(refreshed).toEqual({ ok: true, value: 'ok' });
    expect(notify).toHaveBeenLastCalledWith({ tone: 'success', message: 'Check voided.' });
    notify.mockClear();
    const stale = await runWithFeedback(notify, async () => 'ok', { success: 'Check voided.', error: 'Not voided.', refresh: async () => { throw new Error('offline'); } });
    expect(stale.ok).toBe(true);
    expect(notify.mock.calls).toEqual([[{ tone: 'warning', message: "Check voided. The page couldn't refresh; reload to see the latest." }]]);
  });

  it('uses the fallback for blank messages', () => {
    expect(feedbackErrorMessage(new Error('  '), 'Try again.')).toBe('Try again.');
  });
});

describe('useRunWithFeedback', () => {
  function Approve({ fail = false }: { fail?: boolean }) {
    const run = useRunWithFeedback();
    return <button onClick={() => void run(async () => { if (fail) throw new Error('Approval failed. Reload the run.'); }, { success: 'Payroll approved.', error: 'Payroll was not approved.' })}>Approve</button>;
  }

  it('shows a polite success toast that dismisses itself', async () => {
    vi.useFakeTimers();
    render(<FeedbackProvider><Approve /></FeedbackProvider>);
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Approve' })); });
    const toast = screen.getByRole('status');
    expect(toast.textContent).toContain('Payroll approved.');
    expect(toast.getAttribute('aria-live')).toBe('polite');
    await act(async () => { vi.advanceTimersByTime(10_000); });
    expect(screen.queryByRole('status')).toBeNull();
  });

  it('names the Dismiss button without the message, so it never matches a record named in the toast', async () => {
    function Save() {
      const run = useRunWithFeedback();
      return <><button>Truck loan</button><button onClick={() => void run(async () => undefined, { success: 'Truck loan added.', error: 'Not added.' })}>Save</button></>;
    }
    render(<FeedbackProvider><Save /></FeedbackProvider>);
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Save' })); });
    expect(screen.getAllByRole('button', { name: /Truck loan/ })).toHaveLength(1);
    expect(screen.getByRole('button', { name: 'Dismiss notification', description: 'Truck loan added.' })).toBeTruthy();
  });

  it('shows an error toast that stays until dismissed', async () => {
    vi.useFakeTimers();
    render(<FeedbackProvider><Approve fail /></FeedbackProvider>);
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: 'Approve' })); });
    expect(screen.getByRole('alert').textContent).toContain('Approval failed. Reload the run.');
    await act(async () => { vi.advanceTimersByTime(30_000); });
    expect(screen.getByRole('alert')).toBeTruthy();
  });
});
