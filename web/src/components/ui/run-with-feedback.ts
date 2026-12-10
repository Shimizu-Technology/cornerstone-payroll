import { useCallback, useEffect, useRef } from 'react';
import { useFeedback } from './action-feedback';

type Notify = ReturnType<typeof useFeedback>['notify'];

export type FeedbackOutcome<T> = { ok: true; value: T } | { ok: false; error: unknown; message: string };

export interface RunWithFeedbackOptions<T> {
  /** What happened, in plain words. Return null to stay quiet (the result shows its own notice). */
  success: string | null | ((value: T) => string | null | undefined);
  /** Shown when the failure carries no message of its own. */
  error: string;
  /** Failures that need no toast: a cancelled re-verification, or one the caller shows itself. */
  silent?: (error: unknown) => boolean;
  /**
   * Reloads what the change affected. The change is already saved, so a
   * failure here is one warning ("Saved. … reload"), never an error.
   */
  refresh?: (value: T) => unknown;
}

export function refreshWarning(saved: string | null | undefined): string {
  return `${saved || 'Saved.'} The page couldn't refresh; reload to see the latest.`;
}

export function feedbackErrorMessage(error: unknown, fallback: string): string {
  return error instanceof Error && error.message.trim() ? error.message : fallback;
}

/**
 * Runs a save, approval or other change and reports the outcome through the
 * shared toast. Toasts belong to the component that called the hook: its
 * errors close when it unmounts, its successes stay, and a later toast from
 * the same component replaces its earlier error, so a repeated failure shows again.
 */
export async function runWithFeedback<T>(notify: Notify, action: () => Promise<T>, options: RunWithFeedbackOptions<T>): Promise<FeedbackOutcome<T>> {
  let value: T;
  try {
    value = await action();
  } catch (error) {
    const message = feedbackErrorMessage(error, options.error);
    if (!options.silent?.(error)) notify({ tone: 'error', message });
    return { ok: false, error, message };
  }
  const message = typeof options.success === 'function' ? options.success(value) : options.success;
  if (options.refresh) {
    try {
      await options.refresh(value);
    } catch {
      notify({ tone: 'warning', message: refreshWarning(message) });
      return { ok: true, value };
    }
  }
  if (message) notify({ tone: 'success', message });
  return { ok: true, value };
}

export function useRunWithFeedback(): <T>(action: () => Promise<T>, options: RunWithFeedbackOptions<T>) => Promise<FeedbackOutcome<T>> {
  const { notify } = useFeedback();
  return useCallback(<T,>(action: () => Promise<T>, options: RunWithFeedbackOptions<T>) => runWithFeedback(notify, action, options), [notify]);
}

/**
 * Shows a confirmation held in state as a toast. Clearing or replacing the
 * state withdraws the old toast, so a new attempt never shows a stale success.
 */
export function useNoticeToast(message: string | null | undefined, tone: 'success' | 'info' = 'success'): void {
  const { notify, dismiss } = useFeedback();
  const shown = useRef<{ message: string; tone: 'success' | 'info' } | null>(null);
  useEffect(() => {
    const previous = shown.current;
    if (previous && (previous.message !== message || previous.tone !== tone)) dismiss(previous);
    shown.current = message ? { message, tone } : null;
    if (message && (previous?.message !== message || previous.tone !== tone)) notify({ tone, message });
  }, [dismiss, message, notify, tone]);
}
