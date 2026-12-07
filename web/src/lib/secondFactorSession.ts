/**
 * Finishing two-step sign-in on the current session, without signing out.
 *
 * A session that started before two-step sign-in was set up (or that never
 * used it) carries fva[1] = -1, so the API's MfaPolicy refuses it. Clerk's
 * second_factor reverification asks for the second step (text code, passkey,
 * backup code or authenticator app) on that same session, after which Clerk
 * issues tokens with fva[1] >= 0. The API still makes the decision: these
 * helpers only decide when it's worth asking it again.
 */

/** Clerk's reverification hint, as the API's render_reverification_required sends it for the second step. */
export const SECOND_FACTOR_REVERIFICATION_HINT = {
  type: 'forbidden',
  reason: 'reverification-error',
  metadata: { reverification: { level: 'second_factor', afterMinutes: 10 } },
} as const;

/** Waits between fresh-token checks while Clerk catches up after the prompt closes. */
export const SECOND_FACTOR_TOKEN_RETRY_DELAYS_MS = [250, 600] as const;

function tokenClaims(token: string): Record<string, unknown> | null {
  const payload = token.split('.')[1];
  if (!payload) return null;
  try {
    const base64 = payload.replace(/-/g, '+').replace(/_/g, '/');
    const claims: unknown = JSON.parse(globalThis.atob(base64.padEnd(Math.ceil(base64.length / 4) * 4, '=')));
    return claims && typeof claims === 'object' ? claims as Record<string, unknown> : null;
  } catch {
    return null;
  }
}

/**
 * Whether a Clerk session token says a second step is set up on the account
 * (MfaPolicy.second_factor_enrolled?). Read without checking the signature:
 * a hint only.
 */
export function tokenShowsSecondFactorEnrolled(token: string | null | undefined): boolean {
  return Boolean(token) && tokenClaims(token as string)?.two_factor_enabled === true;
}

/**
 * Whether a token can be read and shows no second step set up yet. A token
 * that can't be read (the local preview's) says nothing either way.
 */
export function tokenShowsSecondFactorNotEnrolled(token: string | null | undefined): boolean {
  return Boolean(token) && tokenClaims(token as string) !== null && !tokenShowsSecondFactorEnrolled(token);
}

/**
 * Whether a Clerk session token shows a finished second step, by the same
 * rule as MfaPolicy.verified_second_factor? (enrolled, and fva[1] >= 0). It
 * reads the token without checking its signature, so it's only a hint for
 * when to ask the API again.
 */
export function tokenHasVerifiedSecondFactor(token: string | null | undefined): boolean {
  if (!tokenShowsSecondFactorEnrolled(token)) return false;
  const fva = tokenClaims(token as string)?.fva;
  return Array.isArray(fva)
    && fva.length === 2
    && fva.every((age) => Number.isInteger(age) && (age as number) >= -1)
    && (fva[1] as number) >= 0;
}

/**
 * Whether a token can be read and shows the second step still unfinished.
 * A token that can't be read (the local preview's) says nothing either way,
 * so the API decides.
 */
export function tokenShowsUnfinishedSecondFactor(token: string | null | undefined): boolean {
  return Boolean(token) && tokenClaims(token as string) !== null && !tokenHasVerifiedSecondFactor(token);
}

/**
 * Fetches fresh tokens until one shows the second step (or, with another
 * `shows`, the setup), trying a few times because Clerk can hand back the old
 * token just after its prompt or account settings close.
 */
export async function waitForSecondFactorToken(
  freshToken: () => Promise<string | null>,
  wait: (ms: number) => Promise<void> = (ms) => new Promise((resolve) => globalThis.setTimeout(resolve, ms)),
  shows: (token: string | null) => boolean = tokenHasVerifiedSecondFactor,
): Promise<boolean> {
  for (let retry = 0; ; retry += 1) {
    if (shows(await freshToken())) return true;
    if (retry >= SECOND_FACTOR_TOKEN_RETRY_DELAYS_MS.length) return false;
    await wait(SECOND_FACTOR_TOKEN_RETRY_DELAYS_MS[retry]);
  }
}
