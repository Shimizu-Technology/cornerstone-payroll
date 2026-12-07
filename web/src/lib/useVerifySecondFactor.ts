import { useCallback } from 'react';
import { useAuth, useClerk, useReverification } from '@clerk/react';
import { isReverificationCancelledError } from '@clerk/react/errors';
import {
  SECOND_FACTOR_REVERIFICATION_HINT,
  tokenShowsSecondFactorEnrolled,
  waitForSecondFactorToken,
} from '@/lib/secondFactorSession';

/**
 * - verified: the session now shows the second step, and `onVerified` ran.
 * - cancelled: the person closed Clerk's prompt.
 * - unverified: the prompt finished, but the session still doesn't show the
 *   second step (for example, Clerk accepted a first factor instead).
 * - not_enrolled: with `requireEnrollment`, the account has no second step
 *   set up yet, so no prompt opened.
 */
export type SecondFactorOutcome = 'verified' | 'cancelled' | 'unverified' | 'not_enrolled';

interface Attempt {
  asked: boolean;
}

/**
 * "Verify now" for a session that hasn't finished two-step sign-in: opens
 * Clerk's second-step prompt on this session, then waits for a fresh token
 * that shows it before calling `onVerified` (which asks the API again).
 * Nothing reaches the API before the token shows the second step, so a
 * cancelled or failed prompt doesn't add a denial.
 *
 * `requireEnrollment` first checks a fresh token for a second step set up on
 * the account (just after setup), since Clerk would otherwise accept a
 * password or email code, which can't finish two-step sign-in.
 */
export function useVerifySecondFactor(
  onVerified: () => Promise<void>,
  { requireEnrollment = false }: { requireEnrollment?: boolean } = {},
): () => Promise<SecondFactorOutcome> {
  const { getToken } = useAuth();
  const clerk = useClerk();

  const freshToken = useCallback(async (): Promise<string | null> => {
    const session = clerk?.session as { reload?: () => Promise<unknown> } | null | undefined;
    if (typeof session?.reload === 'function') {
      await session.reload().catch(() => undefined);
    }
    return getToken({ skipCache: true });
  }, [clerk, getToken]);

  // The first call only asks Clerk for the prompt; the screen already knows
  // this session lacks the second step. The retry after the prompt checks it.
  const verify = useReverification(async (attempt: Attempt) => {
    if (!attempt.asked) {
      attempt.asked = true;
      return { clerk_error: SECOND_FACTOR_REVERIFICATION_HINT };
    }
    return { verified: await waitForSecondFactorToken(freshToken) };
  });

  return useCallback(async (): Promise<SecondFactorOutcome> => {
    if (requireEnrollment && !await waitForSecondFactorToken(freshToken, undefined, tokenShowsSecondFactorEnrolled)) {
      return 'not_enrolled';
    }
    let result: { verified?: boolean };
    try {
      result = await verify({ asked: false }) as { verified?: boolean };
    } catch (error) {
      if (isReverificationCancelledError(error)) return 'cancelled';
      throw error;
    }
    if (result.verified !== true) return 'unverified';
    await onVerified();
    return 'verified';
  }, [verify, onVerified, requireEnrollment, freshToken]);
}
