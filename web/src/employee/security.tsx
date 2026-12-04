// "Sign-in & security" (/security): where an employee sets up two-step sign-in,
// the employee app's version of the staff Account & security page. It opens
// without the employee session, because once REQUIRE_MFA is on the API refuses
// pay screens (mfa_enrollment_required) until the second step is set up here.
import type { ReactElement } from 'react';
import { TwoStepSignInGuide } from '@/components/account/TwoStepSignInGuide';
import { askManager } from './brand';
import { useBrand, useEmployeeAuth } from './contexts';
import { useDocumentTitle } from './hooks';
import { EmpButtonLink } from './ui';

export const SECURITY_PATH = '/security';

export function SecurityScreen(): ReactElement {
  useDocumentTitle('Sign-in & security');
  const brand = useBrand();
  const { AccountSecurityPanel } = useEmployeeAuth();
  return (
    <main className="emp-auth emp-auth-top emp-auth-wide space-y-4">
      <h1 className="emp-h1">Sign-in &amp; security</h1>
      <TwoStepSignInGuide recovery={askManager(brand, 'Lost your phone? Use a backup code, or ask your manager')}>
        <p>
          When you're done, select <strong>Done</strong>. If the app asks you to sign in again, sign out and sign
          back in with your text code, passkey or authenticator app.
        </p>
      </TwoStepSignInGuide>
      <div className="emp-security-profile min-w-0">
        <AccountSecurityPanel />
      </div>
      <EmpButtonLink block to="/">Done</EmpButtonLink>
    </main>
  );
}
