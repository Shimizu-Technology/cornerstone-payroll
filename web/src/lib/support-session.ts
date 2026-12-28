import { useSyncExternalStore } from 'react';
import { supportToken } from '@/support/grant';

/**
 * Said once on a page whose invite, login, PIN, key or access buttons are
 * hidden during a support session. The server refuses the same actions with
 * code "impersonated" (SupportSessionRefusal, config/support_session_access.yml).
 */
export const SUPPORT_SESSION_ACCESS_NOTE =
  'You’re using Sign in as, so invites, PINs, keys, sign-offs and changes to someone’s sign-in or access are hidden here. They go out under your own sign-in: exit Sign in as first.';

/**
 * View As, or Clerk's Sign in as: the server sees the other person's login,
 * so nothing that gives or changes access is sent as them.
 */
export function isSupportSession(clerkImpersonating: boolean | undefined): boolean {
  return Boolean(supportToken) || clerkImpersonating === true;
}

// AuthProvider publishes Clerk's Sign in as state here, so any page can ask
// without needing the auth context (and pages render the same in tests that
// mock it).
let clerkImpersonating = false;
const listeners = new Set<() => void>();

export function setClerkImpersonating(value: boolean): void {
  if (value === clerkImpersonating) return;
  clerkImpersonating = value;
  listeners.forEach((listener) => listener());
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

/** True during View As or Sign in as. */
export function useSupportSession(): boolean {
  const impersonating = useSyncExternalStore(subscribe, () => clerkImpersonating, () => false);
  return isSupportSession(impersonating);
}
