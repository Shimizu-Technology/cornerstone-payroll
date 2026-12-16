import type { ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { useSignOutToLogin } from '@/hooks/useSignOutToLogin';

export function TaxOnlyAccessNotice(): ReactElement {
  const { user } = useAuth();
  const leave = useSignOutToLogin();
  const taxEntranceUrl = user?.tax_staff_entrance_url;

  return (
    <main className="grid min-h-dvh place-items-center bg-neutral-50 px-4 py-10">
      <div className="w-full max-w-md space-y-4 rounded-2xl border border-neutral-200 bg-white p-6 shadow-sm sm:p-8">
        <h1 className="text-xl font-semibold text-neutral-950">This sign-in is for Cornerstone Tax staff access.</h1>
        <p className="text-sm text-neutral-700">
          Your account and two-step sign-in are ready for Cornerstone Tax. This account does not open Cornerstone Payroll or payroll records.
        </p>
        {taxEntranceUrl ? (
          <a href={taxEntranceUrl} className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-4">
            Go to the Cornerstone Tax staff entrance
          </a>
        ) : (
          <p className="text-sm text-neutral-700">Ask your administrator for the Cornerstone Tax staff entrance URL.</p>
        )}
        <div>
          <Button type="button" variant="outline" onClick={() => { void leave(); }}>Sign out</Button>
        </div>
      </div>
    </main>
  );
}
