import { useRef } from 'react';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { hasOpenChangeRequest } from '@/lib/payrollClientCommitReason';
import { payPeriodsApi } from '@/services/api';
import type { PayPeriod, PayrollReviewPackage } from '@/types';

const CHECK_EVERY_MS = 10_000;

/** Sent to the client, and the client can still approve, ask for changes or take a request back. */
export function waitingOnClientAnswer(period: PayPeriod | null): boolean {
  const review = period?.payroll_review;
  return period?.status === 'approved' && period.correction_status !== 'voided'
    && Boolean(period.client_payroll_approval_required) && Boolean(review?.published_at) && review?.status !== 'approved';
}

const answer = (review?: PayrollReviewPackage | null): string => review
  ? `${review.id}:${review.status}:${Boolean(review.published_at)}:${hasOpenChangeRequest(review)}` : 'none';

interface Options {
  payPeriod: PayPeriod | null;
  companyId: number;
  enabled: boolean;
  /** Something is being saved or filled in, so the page must not change under it. */
  paused: boolean;
  /** Reloads the payday and returns the new copy, or null if it didn't load. */
  reload: () => Promise<PayPeriod | null>;
  onAnswer: (review: PayrollReviewPackage) => void;
}

/**
 * While a payday waits on the client, asks only for the client's answer and
 * reloads the page when it changes, so Commit opens without leaving the page.
 */
export function useClientApprovalWatch({ payPeriod, companyId, enabled, paused, reload, onAnswer }: Options): void {
  const shown = answer(payPeriod?.payroll_review);
  const scope = `${companyId}:${payPeriod?.id ?? 'none'}:${shown}`;
  // An answer already reloaded for isn't reloaded for again, whatever came back.
  const reloadedFor = useRef('');
  useLiveRefresh({
    intervalMs: CHECK_EVERY_MS,
    enabled: enabled && waitingOnClientAnswer(payPeriod),
    paused,
    resetKey: scope,
    onRefresh: async signal => {
      if (!payPeriod) return;
      const { payroll_review: latest } = await payPeriodsApi.clientReview(payPeriod.id, companyId);
      const change = `${scope}>${answer(latest)}`;
      if (signal.aborted || answer(latest) === shown || reloadedFor.current === change) return;
      const loaded = await reload();
      if (!loaded) return;
      reloadedFor.current = change;
      // The client may have answered again meanwhile: say what the page now shows.
      if (loaded.payroll_review && answer(loaded.payroll_review) !== shown) onAnswer(loaded.payroll_review);
    },
  });
}
