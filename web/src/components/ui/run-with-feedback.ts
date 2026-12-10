import { useCallback, useEffect, useRef } from 'react';
import { useFeedback } from './action-feedback';

type Notify = ReturnType<typeof useFeedback>['notify'];

export type FeedbackOutcome<T> = { ok: true; value: T } | { ok: false; error: unknown; message: string };

export interface RunWithFeedbackOptions<T> {
  /** What happened, in plain words. Return null to stay quiet (the result shows its own notice). */
  success: string | ((value: T) => string | null | undefined);
  /** Shown when the failure carries no message of its own. */
  error: string;
  /** Failures that need no toast, such as a cancelled re-verification. */
  silent?: (error: unknown) => boolean;
}

export function feedbackErrorMessage(error: unknown, fallback: string): string {
  return error instanceof Error && error.message.trim() ? error.message : fallback;
}

/** Runs a save, approval or other change and reports the outcome through the shared toast. */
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
