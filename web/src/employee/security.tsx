// "Sign-in & security" (/security): where an employee sets up two-step sign-in,
// the employee app's version of the staff Account & security page. It opens
// without the employee session, because once REQUIRE_MFA is on the API refuses
// pay screens (mfa_enrollment_required) until the second step is set up here.
import type { ReactElement } from 'react';
import { ChevronLeft } from 'lucide-react';
import { Link, useLocation } from 'react-router';
import { askManager } from './brand';
import { useBrand, useEmployeeAuth } from './contexts';
import { useDocumentTitle } from './hooks';
import { BrandMark, DemoPill, EmpButtonLink } from './ui';

export { SECURITY_PATH } from './routing';

export function SecurityScreen(): ReactElement {
  useDocumentTitle('Sign-in & security');
  const brand = useBrand();
  const { AccountSecurityPanel } = useEmployeeAuth();
  // A contractor has no manager to ask (review 2, point 7). This screen opens before the employee
  // session, so the app's own links say who is asking (securityLinkState); otherwise it's an employee.
  const contractor = (useLocation().state as { contractor?: unknown } | null)?.contractor === true;
  return (
    <main className="emp-auth emp-auth-top emp-auth-wide space-y-4">
      <div className="emp-auth-bar">
        <Link to="/" className="emp-back">
          <ChevronLeft aria-hidden="true" className="size-[26px]" />
          Back
        </Link>
        <span className="flex min-w-0 items-center gap-2">
          <BrandMark />
          <span className="min-w-0 [overflow-wrap:anywhere] font-display text-[1.06rem] font-bold leading-tight">{brand.name}</span>
          {brand.demo && <DemoPill />}
        </span>
      </div>
      <div>
        <h1 className="emp-h1">Sign-in &amp; security</h1>
        <p className="mt-2 text-neutral-700">Change how you sign in, or add a second step so only you can open your pay.</p>
      </div>
      <div className="emp-security-profile min-w-0">
        <AccountSecurityPanel recovery={askManager(brand, 'Lost your phone? Use a backup code or ask your manager', contractor)} />
      </div>
      <p className="text-sm text-neutral-700">
        When you finish, tap Done.
      </p>
      <EmpButtonLink block to="/">Done</EmpButtonLink>
    </main>
  );
}
