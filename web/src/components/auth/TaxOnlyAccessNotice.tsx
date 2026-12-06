import { useState, type ReactElement } from 'react';
import { useNavigate } from 'react-router';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';

export function TaxOnlyAccessNotice(): ReactElement {
  const { user, signOut } = useAuth();
  const navigate = useNavigate();
  const [working, setWorking] = useState(false);
  const [failed, setFailed] = useState(false);
  const taxEntranceUrl = user?.tax_staff_entrance_url;

  async function leave(): Promise<void> {
    setWorking(true);
    setFailed(false);
    try {
      await signOut({ redirectUrl: '/login' });
      navigate('/login', { replace: true });
    } catch {
      setFailed(true);
      setWorking(false);
    }
  }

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
          <p className="text-sm text-neutral-700">Open the Cornerstone Tax staff entrance link to sign in to your Tax practice work.</p>
        )}
        <div>
          <Button type="button" variant="outline" loading={working} onClick={() => { void leave(); }}>Sign out</Button>
        </div>
        {failed && <p role="alert" className="text-sm text-danger-700">Couldn&apos;t sign you out. Try again.</p>}
      </div>
    </main>
  );
}
