import type { ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { safeExternalUrl } from '@/lib/safe-url';
import { useSignOutToLogin } from '@/hooks/useSignOutToLogin';

export function EmployeeAppAccessNotice(): ReactElement {
  const { user } = useAuth();
  const leave = useSignOutToLogin();
  const employeeAppUrl = safeExternalUrl(user?.employee_app_url);
  const timeEntryUrl = safeExternalUrl(user?.time_entry_url);

  return (
    <main className="grid min-h-dvh place-items-center bg-neutral-50 px-4 py-10">
      <div className="w-full max-w-md space-y-4 rounded-2xl border border-neutral-200 bg-white p-6 shadow-sm sm:p-8">
        <h1 className="text-xl font-semibold text-neutral-950">This sign-in is for your employee app.</h1>
        {employeeAppUrl ? (
          <a href={employeeAppUrl} className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-4">
            Go to your employee app
          </a>
        ) : timeEntryUrl ? (
          <a href={timeEntryUrl} className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-4">
            Go to time for costing
          </a>
        ) : (
          <p className="text-neutral-700">Open the employee app link from your employer to see your pay.</p>
        )}
        <div>
          <Button type="button" variant="outline" onClick={() => { void leave(); }}>Sign out</Button>
        </div>
      </div>
    </main>
  );
}
