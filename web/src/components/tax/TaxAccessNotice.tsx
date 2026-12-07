import { useState, type ReactElement, type ReactNode } from 'react';
import { Link, useNavigate } from 'react-router';
import { ArrowLeft, LockKeyhole, RefreshCw, Settings2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { leaveSupportView } from '@/support/grant';
import { taxSetupPath, type TaxAccessProblem } from '@/lib/tax-practice';

interface TaxAccessNoticeProps {
  problem: TaxAccessProblem;
  onRetry?: () => void;
  /** Overrides the default "go back" action. */
  backAction?: ReactNode;
  /** Reloads the account, for a refusal the web knew from it (no grant yet, workspace off). */
  onCheckAgain?: () => void;
  checking?: boolean;
}

const SETUP_STATES = new Set(['grant_required', 'workspace_off']);

/**
 * Why Tax Practice can't open for this session, with the next step. Shown in
 * place of the workspace, never as a partial screen (AUTH-06, UX-01, UX-02).
 */
export function TaxAccessNotice({ problem, onRetry, backAction, onCheckAgain, checking = false }: TaxAccessNoticeProps): ReactElement {
  const { user, signOut } = useAuth();
  const navigate = useNavigate();
  const [leaving, setLeaving] = useState(false);
  const [leaveFailed, setLeaveFailed] = useState(false);
  const taxOnly = user?.role === 'tax_only';
  const canOpenSetup = !taxOnly && (user?.role === 'org_admin' || user?.role === 'super_admin') && SETUP_STATES.has(problem.state);
  const legacyEntrance = taxOnly && problem.state === 'workspace_off' ? user?.tax_staff_entrance_url : null;

  async function leave(): Promise<void> {
    setLeaving(true);
    setLeaveFailed(false);
    try {
      await signOut({ redirectUrl: '/login' });
      navigate('/login', { replace: true });
    } catch {
      setLeaveFailed(true);
      setLeaving(false);
    }
  }

  return (
    <section aria-labelledby="tax-access-title" className="mx-auto w-full max-w-xl rounded-2xl border border-neutral-200 bg-white p-5 shadow-sm sm:p-8">
      <div className="mb-4 flex h-11 w-11 items-center justify-center rounded-xl bg-primary-50 text-primary-700">
        <LockKeyhole aria-hidden="true" className="h-5 w-5" />
      </div>
      <h1 id="tax-access-title" className="font-display text-xl font-extrabold tracking-tight text-neutral-950 sm:text-2xl">{problem.title}</h1>
      <p className="mt-2 text-sm leading-6 text-neutral-700">
        {canOpenSetup && problem.state === 'grant_required'
          ? 'Every Tax Practice user needs their own Tax access, admins included. Give yourself access in Tax Practice setup, then come back.'
          : problem.detail}
      </p>
      {legacyEntrance && (
        <p className="mt-3 text-sm leading-6 text-neutral-700">
          Until then, keep using{' '}
          <a href={legacyEntrance} className="font-semibold text-primary-700 underline underline-offset-4">the current tax staff site</a>.
        </p>
      )}
      <div className="mt-6 flex flex-col gap-2 sm:flex-row sm:flex-wrap">
        {problem.retry && onRetry && (
          <Button type="button" onClick={onRetry}><RefreshCw aria-hidden="true" className="mr-2 h-4 w-4" />Try again</Button>
        )}
        {onCheckAgain && (
          <Button type="button" variant="outline" loading={checking} onClick={onCheckAgain}>
            <RefreshCw aria-hidden="true" className="mr-2 h-4 w-4" />Check again
          </Button>
        )}
        {problem.state === 'support_view' && (
          <Button type="button" onClick={() => leaveSupportView('/app')}>Leave support view</Button>
        )}
        {canOpenSetup && (
          <Link to={taxSetupPath()} className="inline-flex min-h-11 items-center justify-center rounded-full bg-primary-700 px-4 text-sm font-semibold text-white hover:bg-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2">
            <Settings2 aria-hidden="true" className="mr-2 h-4 w-4" />Open Tax Practice setup
          </Link>
        )}
        {backAction ?? (taxOnly || problem.state === 'support_view'
          ? (problem.state !== 'support_view' && <Button type="button" variant="outline" loading={leaving} onClick={() => { void leave(); }}>Sign out</Button>)
          : (
            <Link to="/app" className="inline-flex min-h-11 items-center justify-center rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2">
              <ArrowLeft aria-hidden="true" className="mr-2 h-4 w-4" />Back to Payroll
            </Link>
          ))}
      </div>
      {leaveFailed && <p role="alert" className="mt-3 text-sm text-danger-700">Couldn’t sign you out. Try again.</p>}
    </section>
  );
}
