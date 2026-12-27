import { supportToken } from '@/support/grant';

/**
 * Said once on a page whose invite and login buttons are hidden during a
 * support session. The server refuses the same actions with code
 * "impersonated" (SupportSessionRefusal).
 */
export const SUPPORT_SESSION_ACCESS_NOTE =
  'You’re using Sign in as, so you can look but not change anything here. Invites and changes to someone’s sign-in or access go out under your own sign-in: exit Sign in as first.';

/**
 * View As, or Clerk's Sign in as (useAuth().isClerkImpersonating): the server
 * sees the other person's login, so nothing is sent or changed as them.
 */
export function isSupportSession(clerkImpersonating: boolean | undefined): boolean {
  return Boolean(supportToken) || clerkImpersonating === true;
}
