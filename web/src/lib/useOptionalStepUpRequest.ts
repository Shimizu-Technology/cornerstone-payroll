import { useCallback } from 'react';
import { useStepUpRequest } from '@/lib/useStepUpRequest';
import { practicePass } from '@/support/practice';

const clerkConfigured = Boolean(import.meta.env.VITE_CLERK_PUBLISHABLE_KEY);

/**
 * useStepUpRequest when Clerk is configured. In local development without
 * Clerk (auth off), the request goes out without a token and no step-up
 * prompt.
 */
function useDevRequest<Args extends unknown[]>(
  request: (token: string, ...args: Args) => Promise<Response>,
): (...args: Args) => Promise<Response> {
  return useCallback((...args: Args) => request('', ...args), [request]);
}

/** A practice tab has no Clerk. Its pass already counts as a fresh sign-in, so there is no prompt. */
function usePracticeRequest<Args extends unknown[]>(
  request: (token: string, ...args: Args) => Promise<Response>,
): (...args: Args) => Promise<Response> {
  return useCallback((...args: Args) => request(practicePass ?? '', ...args), [request]);
}

// Fixed when the page loads, so hook order never changes.
export const useOptionalStepUpRequest: typeof useStepUpRequest = practicePass ? usePracticeRequest
  : clerkConfigured ? useStepUpRequest : useDevRequest;
