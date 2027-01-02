import { UNNAMED_FIRM } from '@/lib/firmName';
import { createContext, useContext, type ComponentType } from 'react';
import { brandFrom, type EmployeeBrand } from './brand';
import type { EmployeeApi, EmployeeLink, EmployeeProblem } from './api';
import type { EmployeeContextInfo } from './contracts';

export const BrandContext = createContext<EmployeeBrand>(brandFrom(null));

export function useBrand(): EmployeeBrand {
  return useContext(BrandContext);
}

/** Where signing out lands; /sign-up/done signs in again and finishes a sign-up. */
export type SignOutDestination = '/' | '/activate' | '/sign-up/done';

/** Why a texted code didn't finish a phone sign-in. */
export type PhoneCodeProblem = 'wrong' | 'expired' | 'too_many' | 'failed';

/** A phone sign-in waiting for its texted code. Each answers null when it worked. */
export interface PhoneCodeStep {
  verify: (code: string) => Promise<PhoneCodeProblem | null>;
  resend: () => Promise<PhoneCodeProblem | null>;
}

export interface EmployeeAuthValue {
  isSignedIn: boolean;
  /**
   * A password or Google worked, but Clerk still wants two-step sign-in set up
   * (a "pending" session). Not signed in yet: the sign-up or sign-in form shows that step.
   */
  setupPending?: boolean;
  /** The signed-in account's email, or its phone number for a phone sign-in login. For display only. */
  email?: string | null;
  /** `fresh` skips the token cache, so a reverification that just finished counts. */
  getToken: (options?: { fresh?: boolean }) => Promise<string | null>;
  /** The account has a second sign-in step set up (Clerk's twoFactorEnabled). Unknown in the preview. */
  secondStepSetUp?: boolean;
  signOut: (redirectTo?: SignOutDestination) => Promise<void>;
  /** The sign-in form. `redirectTo` is the app path to open after signing in. */
  SignInForm: ComponentType<{ redirectTo: string }>;
  /**
   * Starts a phone sign-in from the API's ticket and texts the code (phoneSignIn.tsx).
   * Throws when Clerk won't start it, or doesn't ask for the code.
   */
  beginPhoneSignIn: (ticket: string) => Promise<PhoneCodeStep>;
  /** Clerk's sign-up, opened from the invitation link the API returns. `redirectTo` opens after. */
  SignUpForm: ComponentType<{ redirectTo: string }>;
  /**
   * Runs a change behind step-up. When `attempt` throws StepUpRequiredError,
   * this asks the person to confirm it's them (Clerk reverification at the
   * level the API names: a password or email code while two-step sign-in is
   * off, the second step once REQUIRE_MFA is on), then runs `attempt` again.
   * Throws StepUpCancelledError if they close the prompt.
   */
  stepUp: <T>(attempt: () => Promise<T>) => Promise<T>;
  /**
   * Opens the account settings where two-step sign-in is set up (Clerk's user
   * profile) over the current screen, so a form in progress keeps its input.
   */
  openAccountSettings: () => void;
  /** The account settings themselves, embedded on the Sign-in & security page (/security). */
  AccountSecurityPanel: ComponentType<{ recovery: string }>;
  /** Development preview only: signs in without Clerk. */
  previewSignIn?: () => void;
}

export interface HideAmountsValue {
  hidden: boolean;
  setHidden: (hidden: boolean) => void;
  /** True while the one-time explainer note should be visible on screen. */
  explainerVisible: boolean;
  /** Persists that the one-time explainer has been shown on this device. */
  markExplainerShown: () => void;
  /** Hides the one-time explainer after its first screen unmounts or navigates away. */
  dismissExplainer: () => void;
}

/** "Hide amounts": every amount on screen shows as "$•••" while this is on (masked by default). */
export const HideAmountsContext = createContext<HideAmountsValue>({
  hidden: true,
  setHidden: () => undefined,
  explainerVisible: false,
  markExplainerShown: () => undefined,
  dismissExplainer: () => undefined,
});

export function useHideAmounts(): HideAmountsValue {
  return useContext(HideAmountsContext);
}

export const EmployeeAuthContext = createContext<EmployeeAuthValue | null>(null);

export function useEmployeeAuth(): EmployeeAuthValue {
  const value = useContext(EmployeeAuthContext);
  if (!value) throw new Error('useEmployeeAuth needs an employee auth provider');
  return value;
}

export type EmployeeSessionState =
  | { status: 'loading' }
  /** More than one employer on a shared host: the person picks one. */
  | { status: 'choose'; links: EmployeeLink[] }
  | { status: 'ready'; link: EmployeeLink; links: EmployeeLink[]; info: EmployeeContextInfo }
  | { status: 'problem'; problem: EmployeeProblem };

export interface EmployeeSessionValue {
  state: EmployeeSessionState;
  api: EmployeeApi;
  retry: () => void;
  /** Data screens pass API failures here so a mid-session 404 shows "access ended". */
  reportError: (error: unknown) => void;
  /** Opens one employer's pay (the picker, or "Switch employer"). Null goes back to the picker. */
  chooseLink: (linkId: string | null) => void;
  switchFailure?: boolean;
  /** The open link is a former job: past pay only, no next payday, nothing can change. */
  isFormer: boolean;
  /** A Cornerstone admin's view-only "Sign in as" (M4-9): nothing can change, whatever the job's status. */
  isViewOnly: boolean;
  /** Either of the two: changes are off. */
  readOnly: boolean;
  /** Session memory for data screens. Cleared on sign-out, reload and employer switch; never stored on the device. */
  memory: Map<string, unknown>;
}

/** The open session. Only screens inside the ready shell use this. */
export function useReadySession(): EmployeeSessionValue & { state: Extract<EmployeeSessionState, { status: 'ready' }> } {
  const session = useEmployeeSession();
  if (session.state.status !== 'ready') throw new Error('useReadySession needs an open session');
  return session as EmployeeSessionValue & { state: Extract<EmployeeSessionState, { status: 'ready' }> };
}

export const EmployeeSessionContext = createContext<EmployeeSessionValue | null>(null);

export function useEmployeeSession(): EmployeeSessionValue {
  const value = useContext(EmployeeSessionContext);
  if (!value) throw new Error('useEmployeeSession needs EmployeeSessionProvider');
  return value;
}

/** The active job's payroll firm, using neutral copy on older servers. */
export function usePayrollFirmName(): string {
  const session = useContext(EmployeeSessionContext);
  return (session?.state.status === 'ready' && session.state.info.payrollFirmName) || UNNAMED_FIRM;
}

/** A 1099 contractor (context worker_type). False outside a session, so it is safe anywhere. */
export function useIsContractor(): boolean {
  const session = useContext(EmployeeSessionContext);
  return session?.state.status === 'ready' && session.state.info.workerType === '1099';
}

export interface SignOutValue {
  /** Signs out and resolves true, or shows "Couldn't sign you out" and resolves false. */
  signOut: (redirectTo?: SignOutDestination) => Promise<boolean>;
}

export const SignOutContext = createContext<SignOutValue | null>(null);
