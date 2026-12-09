import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { Link, useSearchParams } from 'react-router';
import { Briefcase, Clock, LogOut, RefreshCw, Timer, Wallet } from 'lucide-react';
import { createEmployeeApi, EmployeeApiError, problemFor, type EmployeeApi } from './api';
import { API_BASE_URL } from './config';
import { employerBrand } from './brand';
import { BrandContext, useBrand, useEmployeeAuth } from './contexts';
import { useSignOut } from './hooks';
import { ErrorState, NetworkErrorState, OfflineState, RateLimitedState, TwoStepScreen } from './StateScreens';
import type { TimeOnlyEntry, TimeOnlyGrant, TimeOnlyState, WorkspaceDestinations } from './time-only-contracts';
import { BrandMark, Card, DemoPill, EmpButton, Field, FormMessage, Page, Placeholder, SkeletonRows } from './ui';
import { TimeOnlySummary } from './work-summary';

/** Time entry for costing (p2.01): outside the employee link session, so a time-only contributor can open it. */
export const TIME_ONLY_PATH = '/time';

type LoadState =
  | { status: 'loading' }
  | { status: 'problem'; error: unknown; destinations: WorkspaceDestinations | null }
  | { status: 'none'; destinations: WorkspaceDestinations }
  | { status: 'ready'; destinations: WorkspaceDestinations; time: TimeOnlyState };

const NO_LONGER_AVAILABLE = "Time entry isn't available for this sign-in anymore.";

function durationLabel(minutes: number): string {
  const hours = Math.floor(minutes / 60);
  const rest = minutes % 60;
  if (hours === 0) return `${rest} min`;
  return rest === 0 ? `${hours} h` : `${hours} h ${rest} min`;
}

function dateLabel(isoDay: string): string {
  const [year, month, day] = isoDay.split('-').map(Number);
  return new Intl.DateTimeFormat('en-US', { weekday: 'short', month: 'short', day: 'numeric', timeZone: 'UTC' })
    .format(new Date(Date.UTC(year, month - 1, day)));
}

function createActionKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return `to_${crypto.randomUUID()}`;
  return `to_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 12)}`;
}

function submitErrorMessage(error: unknown): string {
  if (!(error instanceof EmployeeApiError)) return "We couldn't save this time. Try again.";
  switch (error.kind) {
    case 'invalid_work_date': return 'Choose a work date from the last 31 days, up to today.';
    case 'invalid_minutes': return 'Enter between 1 minute and 24 hours.';
    case 'invalid_description': return 'Describe the work in up to 500 characters.';
    case 'time_entry_key_reused': return 'This entry changed while it was saving. Check your list, then submit it again.';
    case 'offline': return "You're offline. Your entry is still here: submit it again once you're connected.";
    case 'network': return "We couldn't reach the server. Your entry is still here: submit it again.";
    case 'not_found': return `${NO_LONGER_AVAILABLE} This entry wasn't saved.`;
    default: return "We couldn't save this time. Try again.";
  }
}

/** Whole hours or minutes: digits only, so "-1", "1.5" and "1e2" are refused. */
function wholeNumber(value: string): number | null {
  if (value.trim() === '') return 0;
  return /^\d{1,4}$/.test(value.trim()) ? Number(value.trim()) : null;
}

interface FormErrors {
  workDate?: string;
  hours?: string;
  minutes?: string;
  description?: string;
}

function validate(time: TimeOnlyState, workDate: string, hours: string, minutes: string, description: string): { errors: FormErrors; total: number } {
  const errors: FormErrors = {};
  if (!/^\d{4}-\d{2}-\d{2}$/.test(workDate)) {
    errors.workDate = 'Choose the date you did the work.';
  } else if (workDate < time.earliestWorkDate || workDate > time.latestWorkDate) {
    errors.workDate = `Choose a date from ${dateLabel(time.earliestWorkDate)} to ${dateLabel(time.latestWorkDate)}.`;
  }
  const wholeHours = wholeNumber(hours);
  const wholeMinutes = wholeNumber(minutes);
  if (wholeHours === null || wholeHours > 24) errors.hours = 'Enter whole hours from 0 to 24.';
  if (wholeMinutes === null || wholeMinutes > 59) errors.minutes = 'Enter whole minutes from 0 to 59.';
  const total = (wholeHours ?? 0) * 60 + (wholeMinutes ?? 0);
  if (!errors.hours && !errors.minutes && (total < 1 || total > time.maxMinutes)) {
    errors.minutes = 'Enter between 1 minute and 24 hours in total.';
  }
  if (!description.trim()) errors.description = 'Describe the work you did.';
  return { errors, total };
}

/**
 * Outside the employee shell, so it has its own skip link, and the page
 * heading takes focus each time the view settles (loaded, switched company,
 * or a problem), so a screen reader hears where it landed.
 */
function TimeOnlyFrame({ focusKey, children }: { focusKey: string; children: ReactNode }): ReactElement {
  const brand = useBrand();
  const signOut = useSignOut();
  const main = useRef<HTMLElement>(null);

  useEffect(() => {
    if (focusKey === 'loading') return;
    const heading = main.current?.querySelector<HTMLElement>('h1');
    if (!heading) return;
    if (!heading.hasAttribute('tabindex')) heading.setAttribute('tabindex', '-1');
    heading.focus({ preventScroll: true });
  }, [focusKey]);

  return (
    <div className="emp-shell" data-nav="hidden">
      <a href="#emp-main" className="emp-skip-link">Skip to main content</a>
      <header className="emp-header">
        <div className="emp-header-inner">
          {/* On the shared host, before the grant's company is known, no platform name stands in for it. */}
          {!brand.isFallback && (
            <span className="emp-brand">
              <BrandMark />
              <span className="emp-brand-text">
                <span className="emp-brand-name-row">
                  <span className="emp-brand-name">{brand.appName ?? brand.name}</span>
                  {brand.demo && <DemoPill />}
                </span>
              </span>
            </span>
          )}
          <EmpButton variant="quiet" className="emp-time-signout" onClick={() => { void signOut(); }}>Sign out</EmpButton>
        </div>
      </header>
      <main ref={main} id="emp-main" className="emp-main" tabIndex={-1}>
        <div className="emp-container">{children}</div>
      </main>
    </div>
  );
}

/** The grant was revoked or the phone clock switched off while this was open. */
function NoLongerAvailable({ destinations, onRetry, onSignOut }: {
  destinations: WorkspaceDestinations | null; onRetry: () => void; onSignOut: () => void;
}): ReactElement {
  return (
    <Page title="Time for costing">
      <Card>
        <Placeholder icon={Timer} title={NO_LONGER_AVAILABLE}>
          <p>Your firm may have ended time entry for this sign-in, or switched it off for now. Ask your manager if you still need to record time.</p>
        </Placeholder>
        <div className="mt-4 flex flex-wrap gap-2">
          <EmpButton variant="secondary" onClick={onRetry}>
            <RefreshCw aria-hidden="true" className="size-5" />
            Try again
          </EmpButton>
          {destinations?.staffConsoleUrl && (
            <a href={destinations.staffConsoleUrl} className="emp-btn emp-btn-secondary">
              <Briefcase aria-hidden="true" className="size-5" />
              Staff console
            </a>
          )}
          <EmpButton variant="quiet" onClick={onSignOut}>
            <LogOut aria-hidden="true" className="size-5" />
            Sign out
          </EmpButton>
        </div>
      </Card>
    </Page>
  );
}

/** A contributor authorized at more than one company picks which one this time is for. */
function GrantPicker({ grants, selectedId, onSelect }: { grants: TimeOnlyGrant[]; selectedId: string; onSelect: (id: string) => void }): ReactElement {
  return (
    <div className="emp-field">
      <label htmlFor="emp-time-grant" className="emp-label">Company</label>
      <select id="emp-time-grant" className="emp-input min-h-11" value={selectedId} onChange={(event) => onSelect(event.target.value)}>
        {grants.map((grant) => <option key={grant.id} value={grant.id}>{grant.companyName}</option>)}
      </select>
    </div>
  );
}

/** The other views this login may open. Each one checks its own access again. */
function OtherViews({ destinations }: { destinations: WorkspaceDestinations }): ReactElement | null {
  if (!destinations.employeeApp && !destinations.staffConsoleUrl) return null;
  return (
    <Card title="Switch view">
      <div className="flex flex-wrap gap-2">
        {destinations.employeeApp && (
          <Link to="/" className="emp-btn emp-btn-secondary">
            <Wallet aria-hidden="true" className="size-5" />
            My pay
          </Link>
        )}
        {destinations.staffConsoleUrl && (
          <a href={destinations.staffConsoleUrl} className="emp-btn emp-btn-secondary">
            <Briefcase aria-hidden="true" className="size-5" />
            Staff console
          </a>
        )}
      </div>
    </Card>
  );
}

function EntryList({ entries }: { entries: TimeOnlyEntry[] }): ReactElement {
  if (entries.length === 0) return <p className="text-neutral-600">Nothing submitted in the last 31 days.</p>;
  return (
    <ul className="emp-time-list" aria-label="Submitted time">
      {entries.map((entry) => (
        <li key={entry.id} className="emp-time-row">
          <div className="min-w-0">
            <p className="font-semibold">{dateLabel(entry.workDate)}</p>
            <p className="text-sm text-neutral-600 [overflow-wrap:anywhere]">{entry.description}</p>
          </div>
          <span className="shrink-0 font-semibold tabular-nums">{durationLabel(entry.minutes)}</span>
        </li>
      ))}
    </ul>
  );
}

function EntryForm({ api, time, onSaved }: { api: EmployeeApi; time: TimeOnlyState; onSaved: (entry: TimeOnlyEntry) => void }): ReactElement {
  const [workDate, setWorkDate] = useState(time.latestWorkDate);
  const [hours, setHours] = useState('');
  const [minutes, setMinutes] = useState('');
  const [description, setDescription] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [fieldErrors, setFieldErrors] = useState<FormErrors>({});
  const [saved, setSaved] = useState<string | null>(null);
  // One key per entry, reused when a lost response is retried so the API saves it once.
  const pendingKey = useRef<string | null>(null);

  const edit = <T,>(setter: (value: T) => void) => (value: T): void => {
    pendingKey.current = null;
    setSaved(null);
    setter(value);
  };

  async function submit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    setError(null);
    setSaved(null);
    const { errors, total } = validate(time, workDate, hours, minutes, description);
    setFieldErrors(errors);
    if (Object.keys(errors).length > 0) {
      setError('Check the highlighted fields.');
      return;
    }
    pendingKey.current ??= createActionKey();
    setSaving(true);
    try {
      const result = await api.submitTimeOnlyEntry(time.grant.id, pendingKey.current, { workDate, minutes: total, description: description.trim() });
      pendingKey.current = null;
      setHours('');
      setMinutes('');
      setDescription('');
      setSaved(`Saved ${durationLabel(result.entry.minutes)} for ${dateLabel(result.entry.workDate)}.`);
      onSaved(result.entry);
    } catch (submitError) {
      // The API refused this key for different work: the next try needs a new one.
      if (submitError instanceof EmployeeApiError && submitError.kind === 'time_entry_key_reused') pendingKey.current = null;
      setError(submitErrorMessage(submitError));
    } finally {
      setSaving(false);
    }
  }

  return (
    <form className="max-w-xl space-y-4" onSubmit={(event) => { void submit(event); }} noValidate>
      <Field
        label="Work date"
        type="date"
        required
        min={time.earliestWorkDate}
        max={time.latestWorkDate}
        value={workDate}
        error={fieldErrors.workDate}
        onChange={(event) => edit(setWorkDate)(event.target.value)}
      />
      <fieldset className="space-y-2">
        <legend className="emp-label">Time worked</legend>
        <div className="grid grid-cols-2 gap-3">
          <Field label="Hours" type="text" inputMode="numeric" value={hours} error={fieldErrors.hours}
            onChange={(event) => edit(setHours)(event.target.value)} />
          <Field label="Minutes" type="text" inputMode="numeric" value={minutes} error={fieldErrors.minutes}
            onChange={(event) => edit(setMinutes)(event.target.value)} />
        </div>
      </fieldset>
      <div className="emp-field">
        <label htmlFor="emp-time-description" className="emp-label">What did you work on?</label>
        <textarea
          id="emp-time-description"
          className="emp-input emp-time-textarea"
          rows={3}
          maxLength={500}
          required
          aria-invalid={fieldErrors.description ? true : undefined}
          aria-describedby={fieldErrors.description ? 'emp-time-description-error' : undefined}
          value={description}
          onChange={(event) => edit(setDescription)(event.target.value)}
        />
        {fieldErrors.description && <p id="emp-time-description-error" className="emp-field-error">{fieldErrors.description}</p>}
      </div>
      {error && <FormMessage tone="bad">{error}</FormMessage>}
      {saved && <FormMessage tone="good">{saved}</FormMessage>}
      <EmpButton type="submit" block disabled={saving}>
        <Clock aria-hidden="true" className="size-5" />
        {saving ? 'Saving…' : 'Submit time'}
      </EmpButton>
    </form>
  );
}

function grantFor(destinations: WorkspaceDestinations | null, requestedId: string | null): TimeOnlyGrant | undefined {
  const grants = destinations?.timeOnlyGrants ?? [];
  return grants.find((row) => row.id === requestedId) ?? grants[0];
}

export function TimeOnlyScreen(): ReactElement {
  const brand = useBrand();
  const { getToken } = useEmployeeAuth();
  const signOut = useSignOut();
  const api = useMemo(() => createEmployeeApi({ baseUrl: API_BASE_URL, getToken }), [getToken]);
  const [searchParams, setSearchParams] = useSearchParams();
  const requestedGrantId = searchParams.get('grant');
  const [state, setState] = useState<LoadState>({ status: 'loading' });
  const [attempt, setAttempt] = useState(0);
  // Bumped after each saved entry, so the work summary includes it.
  const [savedCount, setSavedCount] = useState(0);
  const retry = useCallback(() => setAttempt((count) => count + 1), []);

  useEffect(() => {
    const controller = new AbortController();
    setState({ status: 'loading' });
    void (async (): Promise<void> => {
      let destinations: WorkspaceDestinations | null = null;
      try {
        destinations = await api.workspaces(controller.signal);
        // ?grant= picks a company when the login has more than one; an unknown id falls back to the first.
        const grant = grantFor(destinations, requestedGrantId);
        if (!grant) {
          setState({ status: 'none', destinations });
          return;
        }
        const time = await api.timeOnly(grant.id, controller.signal);
        setState({ status: 'ready', destinations, time });
      } catch (error) {
        if (!controller.signal.aborted) setState({ status: 'problem', error, destinations });
      }
    })();
    return () => controller.abort();
  }, [api, attempt, requestedGrantId]);

  const onSaved = useCallback((entry: TimeOnlyEntry) => {
    setSavedCount((count) => count + 1);
    setState((current) => current.status === 'ready'
      ? { ...current, time: { ...current.time, entries: [entry, ...current.time.entries.filter((row) => row.id !== entry.id)] } }
      : current);
  }, []);

  const selectGrant = useCallback((id: string) => setSearchParams({ grant: id }, { replace: true }), [setSearchParams]);
  const focusKey = state.status === 'ready' ? `ready:${state.time.grant.id}` : state.status;
  // On the shared host, the grant's company stands in for client branding,
  // as the chosen employer does in the employee app.
  const employer = state.status === 'ready' ? state.time.grant
    : state.status === 'loading' ? undefined : grantFor(state.destinations, requestedGrantId);
  const shown = employer ? employerBrand(brand, employer.companyName, employer.demo) : brand;

  if (state.status === 'problem') {
    const problem = problemFor(state.error, { opened: false });
    const actions = { onRetry: retry, onSignOut: () => { void signOut(); } };
    if (problem === 'mfa_setup') return <TwoStepScreen kind="setup" {...actions} />;
    if (problem === 'mfa_required') return <TwoStepScreen kind="verify" {...actions} />;
    return (
      <BrandContext.Provider value={shown}>
        <TimeOnlyFrame focusKey={`problem:${problem}`}>
          {problem === 'unavailable' ? <NoLongerAvailable destinations={state.destinations} {...actions} />
            : problem === 'offline' ? <OfflineState {...actions} />
              : problem === 'network' ? <NetworkErrorState {...actions} />
                : problem === 'rate_limited' ? <RateLimitedState {...actions} />
                  : <ErrorState {...actions} />}
        </TimeOnlyFrame>
      </BrandContext.Provider>
    );
  }

  return (
    <BrandContext.Provider value={shown}>
      <TimeOnlyFrame focusKey={focusKey}>
        <Page title="Time for costing">
          {state.status === 'loading' && <Card><SkeletonRows label="Loading time entry" /></Card>}
          {state.status === 'none' && (
            <>
              <Card>
                <Placeholder icon={Timer} title="Time entry isn't set up for this sign-in">
                  <p>Ask your manager if you should be recording time for client costing.</p>
                </Placeholder>
              </Card>
              <OtherViews destinations={state.destinations} />
            </>
          )}
          {state.status === 'ready' && (
            <>
              {state.destinations.timeOnlyGrants.length > 1 && (
                <Card>
                  <GrantPicker grants={state.destinations.timeOnlyGrants} selectedId={state.time.grant.id} onSelect={selectGrant} />
                </Card>
              )}
              <Card title={state.time.grant.companyName}>
                <p className="mb-4 text-neutral-600">
                  This time is used for client costing only. It isn&apos;t paid time and doesn&apos;t create a pay stub.
                </p>
                <EntryForm key={state.time.grant.id} api={api} time={state.time} onSaved={onSaved} />
              </Card>
              <Card title="Submitted time">
                <EntryList entries={state.time.entries} />
              </Card>
              <section aria-labelledby="emp-time-summary-heading" className="space-y-4">
                <h2 id="emp-time-summary-heading" className="emp-h2">Work summary</h2>
                <TimeOnlySummary key={state.time.grant.id} api={api} grantId={state.time.grant.id} refreshKey={savedCount} />
              </section>
              <OtherViews destinations={state.destinations} />
            </>
          )}
        </Page>
      </TimeOnlyFrame>
    </BrandContext.Provider>
  );
}
