import type { useClerk } from '@clerk/react';
import { isClerkAPIResponseError } from '@clerk/react/errors';
import type { PhoneCodeProblem, PhoneCodeStep } from './contexts';

type Clerk = Pick<ReturnType<typeof useClerk>, 'client' | 'setActive'>;

function phoneCodeProblem(error: unknown): PhoneCodeProblem {
  if (!isClerkAPIResponseError(error)) return 'failed';
  const code = error.errors[0]?.code;
  if (code === 'form_code_incorrect') return 'wrong';
  if (error.status === 429 || code === 'too_many_requests' || code === 'user_locked') return 'too_many';
  if (code === 'verification_expired' || code === 'verification_failed') return 'expired';
  return 'failed';
}

/** The Clerk half of a phone sign-in (phoneSignIn.tsx). The ticket stands for the password; Clerk must still ask for the text code. */
export async function beginClerkPhoneSignIn(clerk: Clerk, ticket: string): Promise<PhoneCodeStep> {
  const client = clerk.client;
  if (!client) throw new Error('Clerk is not ready');
  const signIn = await client.signIn.create({ strategy: 'ticket', ticket });
  if (signIn.status !== 'needs_second_factor' || !signIn.supportedSecondFactors?.some((factor) => factor.strategy === 'phone_code')) {
    throw new Error('Clerk did not ask for the text code');
  }
  await signIn.prepareSecondFactor({ strategy: 'phone_code' });
  return {
    verify: async (code) => {
      try {
        const result = await signIn.attemptSecondFactor({ strategy: 'phone_code', code });
        if (result.status !== 'complete' || !result.createdSessionId) return 'failed';
        await clerk.setActive({ session: result.createdSessionId });
        return null;
      } catch (error) {
        return phoneCodeProblem(error);
      }
    },
    resend: async () => {
      try {
        await signIn.prepareSecondFactor({ strategy: 'phone_code' });
        return null;
      } catch (error) {
        return phoneCodeProblem(error);
      }
    },
  };
}
