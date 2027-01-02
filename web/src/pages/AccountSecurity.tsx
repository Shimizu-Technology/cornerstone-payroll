import type { ReactElement } from 'react';
import { AccountSecurityProfile } from '@/components/account/AccountSecurityProfile';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { useAuth } from '@/contexts/AuthContext';
import { practicePass, PRACTICE_SIGN_IN_NOTE } from '@/support/practice';

export function AccountSecurity(): ReactElement {
  const { user } = useAuth();
  const clerkConfigured = Boolean(import.meta.env.VITE_CLERK_PUBLISHABLE_KEY);

  return (
    <div>
      <Header
        title="Account & security"
        description="Check your two-step sign-in or update your account details."
        contextLabel="Account"
        contextValue={user?.email || user?.name || 'Your account'}
        mobileSticky={false}
      />
      <div className="mx-auto max-w-4xl space-y-6 p-4 sm:p-6 lg:p-8">
        {practicePass ? (
          <Card><CardContent className="p-4 text-sm text-neutral-800">{PRACTICE_SIGN_IN_NOTE}</CardContent></Card>
        ) : clerkConfigured ? (
          <AccountSecurityProfile recovery="Lost your phone? Use a backup code or ask your Cornerstone administrator." />
        ) : (
          <Card>
            <CardHeader>
              <CardTitle>Account &amp; security settings</CardTitle>
              <CardDescription>
                Password, text-message code, passkey, and backup code settings are managed through Clerk when sign-in is configured.
              </CardDescription>
            </CardHeader>
            <CardContent className="space-y-2 text-sm text-neutral-700">
              <p>
                <span className="font-semibold text-neutral-900">Signed in as:</span>{' '}
                {user?.name || 'User'}{user?.email ? ` (${user.email})` : ''}
              </p>
              <p className="text-xs text-neutral-600">
                Clerk is not enabled in this local development session, so the embedded account security panel is hidden.
              </p>
            </CardContent>
          </Card>
        )}
      </div>
    </div>
  );
}
