import { describe, expect, it, vi } from 'vitest';
import { tokenHasVerifiedSecondFactor, tokenShowsSecondFactorEnrolled, tokenShowsUnfinishedSecondFactor, waitForSecondFactorToken } from './secondFactorSession';

function jwt(claims: unknown): string {
  const part = (value: unknown) => btoa(JSON.stringify(value)).replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
  return `${part({ alg: 'RS256' })}.${part(claims)}.signature`;
}

describe('second-step token hints', () => {
  it('match MfaPolicy.verified_second_factor?: enrolled and fva[1] >= 0', () => {
    expect(tokenHasVerifiedSecondFactor(jwt({ two_factor_enabled: true, fva: [5, 0] }))).toBe(true);
    expect(tokenHasVerifiedSecondFactor(jwt({ two_factor_enabled: true, fva: [-1, 12] }))).toBe(true);
    for (const claims of [
      { two_factor_enabled: true, fva: [5, -1] },
      { two_factor_enabled: false, fva: [5, 0] },
      { two_factor_enabled: 'true', fva: [5, 0] },
      { fva: [5, 0] },
      { two_factor_enabled: true, fva: [5] },
      { two_factor_enabled: true, fva: [5, '0'] },
      { two_factor_enabled: true, fva: [5, 0.5] },
      { two_factor_enabled: true },
      { two_factor_enabled: true, fva: ['5', 0] },
      { two_factor_enabled: true, fva: [-2, 0] },
    ]) {
      expect(tokenHasVerifiedSecondFactor(jwt(claims)), JSON.stringify(claims)).toBe(false);
    }
    for (const token of [null, undefined, '', 'not-a-jwt', 'a.%%%.c', jwt(null), jwt([1])]) {
      expect(tokenHasVerifiedSecondFactor(token)).toBe(false);
    }
  });

  it('read enrollment from the token claim', () => {
    expect(tokenShowsSecondFactorEnrolled(jwt({ two_factor_enabled: true, fva: [0, -1] }))).toBe(true);
    expect(tokenShowsSecondFactorEnrolled(jwt({ two_factor_enabled: false }))).toBe(false);
    expect(tokenShowsSecondFactorEnrolled(null)).toBe(false);
  });

  it('only call a second step unfinished when the token can be read', () => {
    expect(tokenShowsUnfinishedSecondFactor(jwt({ two_factor_enabled: true, fva: [5, -1] }))).toBe(true);
    expect(tokenShowsUnfinishedSecondFactor(jwt({ two_factor_enabled: false, fva: [5, 0] }))).toBe(true);
    expect(tokenShowsUnfinishedSecondFactor(jwt({ two_factor_enabled: true, fva: [5, 0] }))).toBe(false);
    for (const token of [null, '', 'dev-preview-token-verified', 'a.%%%.c']) {
      expect(tokenShowsUnfinishedSecondFactor(token)).toBe(false);
    }
  });

  it('try a fresh token three times, waiting between tries, before giving up', async () => {
    const wait = vi.fn().mockResolvedValue(undefined);
    const stale = jwt({ two_factor_enabled: true, fva: [5, -1] });
    const fresh = jwt({ two_factor_enabled: true, fva: [5, 0] });

    const caughtUp = vi.fn().mockResolvedValueOnce(stale).mockResolvedValueOnce(fresh);
    await expect(waitForSecondFactorToken(caughtUp, wait)).resolves.toBe(true);
    expect(caughtUp).toHaveBeenCalledTimes(2);
    expect(wait.mock.calls).toEqual([[250]]);

    wait.mockClear();
    const never = vi.fn().mockResolvedValue(stale);
    await expect(waitForSecondFactorToken(never, wait)).resolves.toBe(false);
    expect(never).toHaveBeenCalledTimes(3);
    expect(wait.mock.calls).toEqual([[250], [600]]);
  });
});
