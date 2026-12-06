import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent, type ReactElement, type ReactNode } from 'react';
import { Link } from 'react-router';
import { Briefcase, Clock, Timer, Wallet } from 'lucide-react';
import { createEmployeeApi, EmployeeApiError, problemFor, type EmployeeApi } from './api';
import { API_BASE_URL } from './config';
import { useBrand, useEmployeeAuth } from './contexts';
import { useSignOut } from './hooks';
import { ErrorState, NetworkErrorState, OfflineState, RateLimitedState, TwoStepScreen } from './StateScreens';
import type { TimeOnlyEntry, TimeOnlyState, WorkspaceDestinations } from './time-only-contracts';
import { BrandMark, Card, DemoPill, EmpButton, Field, FormMessage, Page, Placeholder, SkeletonRows } from './ui';

/** Time entry for costing (p2.01): outside the employee link session, so a time-only contributor can open it. */
export const TIME_ONLY_PATH = '/time';

type LoadState =
  | { status: 'loading' }
  | { status: 'problem'; error: unknown }
  | { status: 'none'; destinations: WorkspaceDestinations }
  | { status: 'ready'; destinations: WorkspaceDestinations; time: TimeOnlyState };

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
    case 'time_entry_key_reused': return 'This entry changed while it was saving. Check your list, then submit again.';
    case 'offline': return "You're offline. Your entry is still here: submit it again once you're connected.";
    case 'network': return "We couldn't reach the server. Your entry is still here: submit it again.";
    case 'not_found': return 'Time entry is no longer available for this sign-in.';
    default: return "We couldn't save this time. Try again.";
  }
}

function TimeOnlyFrame({ children }: { children: ReactNode }): ReactElement {
  const brand = useBrand();
  const signOut = useSignOut();
  return (
    <div className="emp-shell" data-nav="hidden">
      <header className="emp-header">
        <div className="emp-header-inner">
          <span className="emp-brand">
            <BrandMark />
            <span className="emp-brand-text">
              <span className="emp-brand-name-row">
                <span className="emp-brand-name">{brand.appName ?? brand.name}</span>
                {brand.demo && <DemoPill />}
              </span>
            </span>
          </span>
          <EmpButton variant="quiet" className="emp-time-signout" onClick={() => { void signOut(); }}>Sign out</EmpButton>
        </div>
      </header>
      <main id="emp-main" className="emp-main">
        <div className="emp-container">{children}</div>
      </main>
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
  const [saved, setSaved] = useState<string | null>(null);
  // One key per entry, reused when a lost response is retried so the API saves it once.
  const pendingKey = useRef<string | null>(null);

  const edit = <T,>(setter: (value: T) => void) => (value: T): void => {
    pendingKey.current = null;
    setSaved(null);
    setter(value);
  };

  const total = (Number(hours) || 0) * 60 + (Number(minutes) || 0);

  async function submit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    setError(null);
    setSaved(null);
    if (!Number.isInteger(total) || total < 1 || total > time.maxMinutes) {
      setError('Enter between 1 minute and 24 hours.');
      return;
    }
    if (!description.trim()) {
      setError('Describe the work you did.');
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
        onChange={(event) => edit(setWorkDate)(event.target.value)}
      />
      <fieldset className="space-y-2">
        <legend className="emp-label">Time worked</legend>
        <div className="grid grid-cols-2 gap-3">
          <Field label="Hours" type="number" inputMode="numeric" min={0} max={24} value={hours} onChange={(event) => edit(setHours)(event.target.value)} />
          <Field label="Minutes" type="number" inputMode="numeric" min={0} max={59} value={minutes} onChange={(event) => edit(setMinutes)(event.target.value)} />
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
          value={description}
          onChange={(event) => edit(setDescription)(event.target.value)}
        />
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

export function TimeOnlyScreen(): ReactElement {
  const { getToken } = useEmployeeAuth();
  const signOut = useSignOut();
  const api = useMemo(() => createEmployeeApi({ baseUrl: API_BASE_URL, getToken }), [getToken]);
  const [state, setState] = useState<LoadState>({ status: 'loading' });
  const [attempt, setAttempt] = useState(0);
  const retry = useCallback(() => setAttempt((count) => count + 1), []);

  useEffect(() => {
    const controller = new AbortController();
    setState({ status: 'loading' });
    void (async (): Promise<void> => {
      try {
        const destinations = await api.workspaces(controller.signal);
        const grant = destinations.timeOnlyGrants[0];
        if (!grant) {
          setState({ status: 'none', destinations });
          return;
        }
        const time = await api.timeOnly(grant.id, controller.signal);
        setState({ status: 'ready', destinations, time });
      } catch (error) {
        if (!controller.signal.aborted) setState({ status: 'problem', error });
      }
    })();
    return () => controller.abort();
  }, [api, attempt]);

  const onSaved = useCallback((entry: TimeOnlyEntry) => {
    setState((current) => current.status === 'ready'
      ? { ...current, time: { ...current.time, entries: [entry, ...current.time.entries.filter((row) => row.id !== entry.id)] } }
      : current);
  }, []);

  if (state.status === 'problem') {
    const problem = problemFor(state.error, { opened: false });
    const actions = { onRetry: retry, onSignOut: () => { void signOut(); } };
    if (problem === 'mfa_setup') return <TwoStepScreen kind="setup" {...actions} />;
    if (problem === 'mfa_required') return <TwoStepScreen kind="verify" {...actions} />;
    return (
      <TimeOnlyFrame>
        {problem === 'offline' ? <OfflineState {...actions} />
          : problem === 'network' ? <NetworkErrorState {...actions} />
            : problem === 'rate_limited' ? <RateLimitedState {...actions} />
              : <ErrorState {...actions} />}
      </TimeOnlyFrame>
    );
  }

  return (
    <TimeOnlyFrame>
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
            <Card title={state.time.grant.companyName}>
              <p className="mb-4 text-neutral-600">
                This time is used for client costing only. It isn&apos;t paid time and doesn&apos;t create a pay stub.
              </p>
              <EntryForm api={api} time={state.time} onSaved={onSaved} />
            </Card>
            <Card title="Submitted time">
              <EntryList entries={state.time.entries} />
            </Card>
            <OtherViews destinations={state.destinations} />
          </>
        )}
      </Page>
    </TimeOnlyFrame>
  );
}
