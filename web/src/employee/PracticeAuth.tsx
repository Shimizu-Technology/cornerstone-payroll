// "Practice as" in the employee app: this tab is signed in with its practice
// pass, with no Clerk. Everything an employee does works; sign-in settings don't open.
import { useCallback, useMemo, useRef, useState, type ReactElement, type ReactNode } from 'react';
import { leavePractice, practicePass, practiceReturnUrl, PRACTICE_SIGN_IN_NOTE, type PracticeDetails } from '@/support/practice';
import { useBarHeight } from '@/support/useBarHeight';
import { usePractice } from '@/support/usePractice';
import { API_BASE_URL } from './config';
import { EmployeeAuthContext, type EmployeeAuthValue } from './contexts';
import { BootScreen } from './StateScreens';
import { EmpButton } from './ui';

const getToken = async (): Promise<string | null> => practicePass;
const notHere = async (): Promise<never> => { throw new Error('Not available while practicing'); };
const NoForm = (): null => null;

function PracticeSecurityPanel(): ReactElement {
  return <p>{PRACTICE_SIGN_IN_NOTE}</p>;
}

export function PracticeAuthProvider({ children }: { children: ReactNode }): ReactElement {
  const [note, setNote] = useState(false);
  const leave = useCallback((details: PracticeDetails | null): boolean => {
    const home = practiceReturnUrl(details?.staff_url ?? null);
    if (home) leavePractice(home);
    return home !== null;
  }, []);
  const { details, problem, stopping, stopFailed, stop, retry } = usePractice(API_BASE_URL, leave);
  const over = useRef(false);
  over.current = problem === 'ended';
  const bar = useRef<HTMLElement>(null);
  useBarHeight(bar, '--practice-bar-height', Boolean(details));

  const value = useMemo<EmployeeAuthValue>(() => ({
    isSignedIn: true,
    email: null,
    getToken,
    signOut: async () => {
      // The session screen signs out after a refused request; the ended screen already says why.
      if (!over.current && !await stop()) throw new Error('Practice session not stopped');
    },
    SignInForm: NoForm,
    SignUpForm: NoForm,
    beginPhoneSignIn: notHere,
    // The server counts this session as freshly verified, so there is nothing to confirm.
    stepUp: (attempt) => attempt(),
    openAccountSettings: () => setNote(true),
    AccountSecurityPanel: PracticeSecurityPanel,
  }), [stop]);

  if (!details) {
    if (!problem) return <BootScreen />;
    const home = practiceReturnUrl(null);
    return (
      <main className="emp-auth emp-auth-top space-y-4">
        <p role="status">{problem === 'ended' ? 'This practice session has ended.' : 'Couldn’t open this practice session.'}</p>
        <div className="emp-form-buttons">
          {problem === 'failed' && <EmpButton onClick={retry}>Try again</EmpButton>}
          {home && <EmpButton variant={problem === 'failed' ? 'secondary' : 'primary'} onClick={() => leavePractice(home)}>Back to Demo access</EmpButton>}
        </div>
        {!home && <p>You can close this tab.</p>}
      </main>
    );
  }

  return (
    <EmployeeAuthContext.Provider value={value}>
      <section ref={bar} className="emp-practice" aria-label="Practicing">
        <div className="min-w-0 flex-1 [overflow-wrap:anywhere]">
          <p><strong>Practicing as {details.name} ({details.company_name}).</strong> Nothing here is real.</p>
          {note && <p role="status">{PRACTICE_SIGN_IN_NOTE}</p>}
          {stopFailed && <p role="alert">Couldn’t stop practicing. Check your connection and try again.</p>}
        </div>
        <EmpButton variant="secondary" className="emp-btn-small shrink-0" onClick={() => void stop()} disabled={stopping}>
          {stopping ? 'Stopping…' : 'Stop practicing'}
        </EmpButton>
      </section>
      {children}
    </EmployeeAuthContext.Provider>
  );
}
