import { useCallback, useEffect, useId, useMemo, useRef, useState, type FormEvent } from 'react';
import { Link } from 'react-router';
import { CalendarClock, Info } from 'lucide-react';
import { settingValueLabel } from '@/components/platform/layered/settingLabels';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Textarea } from '@/components/ui/textarea';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useCompany } from '@/contexts/CompanyContext';
import { formatDate } from '@/lib/display-date';
import { isTestWorkspaceCompany } from '@/lib/company-write-access';
import { FIRM_CHECKLISTS_TAB, companyOperatingProfilePath } from '@/lib/routes';
import { readSessionDraft, writeSessionDraft } from '@/lib/session-draft';
import { useSupportSession } from '@/lib/support-session';
import { useGuamToday } from '@/lib/useGuamToday';
import { cn } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  FIRM_DEFAULTS_REASON_MAX_LENGTH, OVERTIME_PAIR, firmConfigDefaultsApi, incompatibleOvertimePair, isPayPeriodImmutableError,
  type FirmConfigDefaults, type FirmDefaultOption, type FirmDefaultOptions, type FirmDefaultSetting, type FirmDefaultValue,
  type PayPeriodImmutableError,
} from '@/services/firm-config-defaults';
import type { OrganizationPanelProps } from './access';

const DRAFT_PREFIX = 'firm-defaults-draft:';
const OVERTIME_OPTION = 'overtime.mode+workweek.alignment';

/** Only what the user changed, by setting (null: no firm default); applied over the version in effect on the chosen date. */
type Edits = Record<string, FirmDefaultValue | null>;
interface Draft { edits: Edits; effectiveOn: string; reason: string }
interface StoredDraft extends Draft { base: number | null }

type Failure =
  | { kind: 'overlap'; detail: PayPeriodImmutableError }
  | { kind: 'stale'; message: string }
  | { kind: 'message'; message: string };

const storageKey = (userId: number, organizationId: number) => `${DRAFT_PREFIX}${userId}:${organizationId}`;
const sorted = (options: FirmDefaultOptions) => JSON.stringify(Object.keys(options).sort().map((key) => [key, options[key]]));
const guamDate = (date: string) => `${formatDate(date)} · Guam (ChST)`;
const clientsFollow = (count: number) => (count === 1 ? '1 client follows' : `${count} clients follow`);

/** Each setting as the question it answers. Its formal name, the one a client's own page and payroll's messages use, labels the choice. */
const QUESTIONS: Record<string, string> = {
  'tips.default': 'Are tips on an imported payroll paid on the check?',
  [OVERTIME_OPTION]: 'How is overtime worked out?',
  'payday.non_business_day_rule': 'What happens when payday lands on a weekend or holiday?',
  'payday.calendar': 'Which holidays count as bank holidays?',
  'withholding.supplemental_method': 'How is income tax taken from bonuses and commissions?',
  'client_portal.sensitive_documents_visible': 'Can client users see documents marked sensitive?',
  'employee_portal.former_access_years': 'How long can former employees still sign in?',
};
const questionFor = (option: FirmDefaultOption) => QUESTIONS[option.key] ?? option.settings[0]?.label ?? option.key;

/** A setting's current firm value, or undefined when the firm doesn't set it. */
const firmValue = (data: FirmConfigDefaults, key: string) => data.effective?.options[key];

/**
 * The firm's options in effect on a date: the latest current or scheduled version starting on or before it.
 * A save replaces the timeline from its date, so it has to start from this, not today's version, or it
 * would quietly undo a change already scheduled before that date.
 */
function optionsOn(data: FirmConfigDefaults, date: string): FirmDefaultOptions {
  const on = /^\d{4}-\d{2}-\d{2}$/.test(date) ? date : data.as_of;
  const versions = [data.effective, ...data.scheduled].filter((version): version is NonNullable<typeof version> => Boolean(version));
  return versions.filter((version) => version.effective_on <= on).sort((left, right) => left.effective_on.localeCompare(right.effective_on)).at(-1)?.options ?? {};
}

function applyEdits(base: FirmDefaultOptions, edits: Edits): FirmDefaultOptions {
  const next = { ...base };
  for (const [key, value] of Object.entries(edits)) {
    if (value === null) delete next[key]; else next[key] = value;
  }
  return next;
}

function settingError(setting: FirmDefaultSetting, value: FirmDefaultValue | undefined): string | null {
  if (setting.type !== 'integer' || value === undefined) return null;
  const range = setting.allowed as { min: number; max: number };
  return typeof value === 'number' && Number.isInteger(value) && value >= range.min && value <= range.max
    ? null : `Enter a whole number from ${range.min} to ${range.max}.`;
}

function loadFailure(problem: unknown): { message: string; retry: boolean } {
  if (problem instanceof ApiError) {
    if (problem.status === 401) return { message: 'Your sign-in has ended. Sign in again to see the firm defaults.', retry: false };
    if (problem.status === 403 || problem.status === 404) {
      return { message: 'Firm defaults aren’t available to your login. An organization admin or platform administrator can review them.', retry: false };
    }
    if (problem.status === 429) return { message: 'Too many tries in a short time. Wait a minute, then try again.', retry: true };
  }
  return { message: 'Firm defaults could not be loaded. Check your connection and try again.', retry: true };
}

/** A refused save in plain English, with what to do next. Nothing is saved on any of these. */
function saveFailure(problem: unknown): Failure {
  const uncertain: Failure = { kind: 'message', message: 'Payroll couldn’t confirm whether the firm defaults saved. Reload them to see where they stand before trying again.' };
  // No answer (status 0) or a server error: the save may have happened, so never say nothing was saved.
  if (!(problem instanceof ApiError) || problem.status === 0 || (problem.status >= 500 && problem.status !== 503)) return uncertain;
  const data = problem.data && typeof problem.data === 'object' ? problem.data as Record<string, unknown> : {};
  const code = typeof data.code === 'string' ? data.code : undefined;
  if (problem.status === 422 && isPayPeriodImmutableError(data)) return { kind: 'overlap', detail: data };
  if (problem.status === 409) {
    return code === 'config_defaults_lock_conflict'
      ? { kind: 'message', message: 'Payroll or another firm default change was in progress, so nothing was saved. Try again in a moment.' }
      : { kind: 'stale', message: 'Someone changed the firm defaults since this page loaded, so nothing was saved. Reload them; your edits stay here to review.' };
  }
  if (problem.status === 403) {
    if (code === 'view_as_forbidden') return { kind: 'message', message: 'Support views can’t change firm defaults. Nothing was changed.' };
    if (code === 'contained_company_restricted') {
      return { kind: 'message', message: 'A demo or practice company is selected, so organization changes are turned off. Switch to a live client, then try again.' };
    }
    return { kind: 'message', message: `${problem.message || 'Your login isn’t allowed to change firm defaults.'} Nothing was changed.` };
  }
  if (problem.status === 401) return { kind: 'message', message: 'Your sign-in has ended, so nothing was saved. Sign in again, then try again.' };
  if (problem.status === 429) return { kind: 'message', message: 'Too many tries in a short time, so nothing was saved. Wait a minute, then try again.' };
  if (problem.status === 503) return { kind: 'message', message: `${problem.message || 'Payroll is briefly paused for maintenance.'} Nothing was saved.` };
  return { kind: 'message', message: `${problem.message || 'The firm defaults could not be saved.'} Nothing was saved.` };
}

function roleExplanation(role: OrganizationPanelProps['access']['role']): string {
  return role === 'admin'
    ? 'Firm defaults apply to every client that follows them, so only organization admins and platform administrators can see and change them. Ask an organization admin if one needs to change. Each client’s own values, and where they come from, are on its How this client runs page.'
    : 'Only organization admins and platform administrators can see and change firm defaults.';
}

export function FirmDefaultsPanel({ access }: OrganizationPanelProps) {
  const { organizationId } = access;
  const { activeCompany } = useCompany();
  const supportSession = useSupportSession();
  const [data, setData] = useState<FirmConfigDefaults>();
  const [loadError, setLoadError] = useState<{ message: string; retry: boolean }>();
  const [attempt, setAttempt] = useState(0);
  const [saved, setSaved] = useState<string>();
  const liveCompany = activeCompany && activeCompany.organization_id === organizationId && !activeCompany.demo && !isTestWorkspaceCompany(activeCompany)
    ? activeCompany : null;

  useEffect(() => {
    if (!access.canReadFirmDefaults) return;
    const controller = new AbortController();
    firmConfigDefaultsApi.get(organizationId, controller.signal).then(
      (next) => { if (!controller.signal.aborted) setData(next); },
      (problem: unknown) => { if (!controller.signal.aborted) setLoadError(loadFailure(problem)); },
    );
    return () => controller.abort();
  }, [access.canReadFirmDefaults, organizationId, attempt]);

  // At Guam midnight a scheduled version can take effect: fetch again in place, so the current defaults stay right while any
  // unsaved draft (and the form holding it) stays on screen.
  const today = useGuamToday();
  const seenToday = useRef(today);
  useEffect(() => {
    if (seenToday.current === today || !access.canReadFirmDefaults) return;
    seenToday.current = today;
    const controller = new AbortController();
    firmConfigDefaultsApi.get(organizationId, controller.signal).then(
      (next) => { if (!controller.signal.aborted) setData(next); },
      () => undefined,
    );
    return () => controller.abort();
  }, [access.canReadFirmDefaults, organizationId, today]);

  const reload = useCallback(() => {
    setData(undefined);
    setLoadError(undefined);
    setSaved(undefined);
    setAttempt((value) => value + 1);
  }, []);

  const profileLink = liveCompany && (
    <Link className="inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0" to={companyOperatingProfilePath(liveCompany.id)}>
      See what {liveCompany.name} uses
    </Link>
  );

  if (!access.canReadFirmDefaults) {
    return (
      <Alert tone="info" className="flex gap-3">
        <Info aria-hidden="true" className="mt-1 h-4 w-4 flex-none" />
        <div className="min-w-0 space-y-1">
          <p>{roleExplanation(access.role)}</p>
          {profileLink && <p>{profileLink}.</p>}
        </div>
      </Alert>
    );
  }
  if (loadError) {
    return <div className="space-y-3">
      <Alert tone={loadError.retry ? 'error' : 'info'} role="alert">{loadError.message}</Alert>
      {loadError.retry && <Button variant="outline" onClick={reload}>Try again</Button>}
    </div>;
  }
  if (!data) return <WorkspaceLoader label="Loading firm defaults" />;

  const following = data.inheriting_company_count;
  const canChange = access.canManageFirmDefaults && !supportSession;
  return (
    <div className="space-y-5">
      <div className="space-y-2 text-sm leading-6 text-neutral-700">
        {following === 0
          ? <Alert tone="info">
            <p className="font-semibold">No clients follow these settings right now.</p>
            <p>Saving here changes nothing for a current client. To make one follow them, open that client’s “How this client runs” page and choose Adopt firm defaults.</p>
          </Alert>
          : <p><strong className="font-semibold text-neutral-950">{clientsFollow(following)} these settings.</strong> A client with its own setting keeps it, and so does one still on its earlier settings.</p>}
        <p className="flex flex-wrap gap-x-4 gap-y-1">
          {profileLink}
          <Link className="inline-flex min-h-11 items-center font-medium text-primary-800 underline underline-offset-4 sm:min-h-0" to={`?tab=${FIRM_CHECKLISTS_TAB}`}>Payday checklist</Link>
        </p>
      </div>

      <CurrentDefaults data={data} listValues={!canChange} />

      {saved && <Alert tone="success" role="status">{saved}</Alert>}
      {access.canManageFirmDefaults && supportSession ? <SupportSessionNote /> : access.canManageFirmDefaults
        ? <FirmDefaultsForm key={`${data.current_version ?? 0}`} data={data} userId={access.userId} organizationId={organizationId}
          onSaved={(next, message) => { setData(next); setSaved(message); }} onReload={reload} />
        : access.lock?.kind === 'contained' && (
          <Alert tone="info">Firm defaults can be reviewed here. To change them, switch to a live client first.</Alert>
        )}
    </div>
  );
}

/** Since when, and what is coming. The values are listed here only when the form below doesn't already show them. */
function CurrentDefaults({ data, listValues }: { data: FirmConfigDefaults; listValues: boolean }) {
  const since = data.effective
    ? `Used since ${guamDate(data.effective.effective_on)} (version ${data.effective.version}).`
    : 'Your firm hasn’t changed any of these yet, so the standard settings are used.';
  if (!listValues && data.scheduled.length === 0) return <p className="text-sm text-neutral-600">{since}</p>;
  return (
    <Card>
      <CardHeader><CardTitle>Used now</CardTitle></CardHeader>
      <CardContent className="space-y-3">
        <p className="text-sm text-neutral-600">{since}</p>
        {listValues && (
          <ul aria-label="Used now" className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
            {data.catalog.options.flatMap((option) => option.settings.map((setting) => {
              const value = firmValue(data, setting.key);
              return (
                <li key={setting.key} className="grid gap-x-6 gap-y-0.5 px-4 py-3 text-sm sm:grid-cols-2">
                  <span className="text-neutral-700">{setting.label}</span>
                  <span className="min-w-0 break-words font-semibold text-neutral-950">
                    {settingValueLabel(setting.key, value ?? setting.platform_default)}
                    <span className="block font-normal text-neutral-600">{value === undefined ? 'Standard setting' : 'Set by your firm'}{option.pay_calc ? ' · affects pay' : ''}</span>
                  </span>
                </li>
              );
            }))}
          </ul>
        )}
        {data.scheduled.length > 0 && (
          <div className="space-y-1">
            <h4 className="text-sm font-semibold text-neutral-900">Scheduled</h4>
            <ul className="space-y-1 text-sm text-neutral-700">
              {data.scheduled.map((version) => (
                <li key={version.id} className="flex gap-2 break-words">
                  <CalendarClock aria-hidden="true" className="mt-0.5 h-4 w-4 flex-none" />
                  <span>Version {version.version} starts {guamDate(version.effective_on)}{version.reason ? ` · ${version.reason}` : ''}</span>
                </li>
              ))}
            </ul>
          </div>
        )}
      </CardContent>
    </Card>
  );
}

function FirmDefaultsForm({ data, userId, organizationId, onSaved, onReload }: {
  data: FirmConfigDefaults; userId: number; organizationId: number;
  onSaved: (data: FirmConfigDefaults, message: string) => void; onReload: () => void;
}) {
  const today = useGuamToday();
  const key = storageKey(userId, organizationId);
  // A draft from before edits were tracked by setting can't be trusted, so it starts fresh.
  const [restored] = useState(() => {
    const stored = readSessionDraft<StoredDraft>(key);
    return stored && stored.edits && typeof stored.edits === 'object' ? stored : null;
  });
  const [draft, setDraft] = useState<Draft>(() => (restored
    ? { edits: restored.edits, effectiveOn: restored.effectiveOn < today ? today : restored.effectiveOn, reason: restored.reason }
    : { edits: {}, effectiveOn: today, reason: '' }));
  const [restoredNotice, setRestoredNotice] = useState<'same' | 'changed' | null>(restored ? (restored.base === data.current_version ? 'same' : 'changed') : null);
  // A restored draft dated before today moves to today once, and says so.
  const [movedDate, setMovedDate] = useState<string | undefined>(() => (restored && restored.effectiveOn < today ? today : undefined));
  const [saving, setSaving] = useState(false);
  const [failure, setFailure] = useState<Failure>();
  const savedDraft = useRef(false);
  const mounted = useRef(true);
  const previousToday = useRef(today);
  const reasonId = useId();
  const dateId = useId();
  const dateHelpId = useId();
  useEffect(() => { mounted.current = true; return () => { mounted.current = false; }; }, []);

  const options = data.catalog.options;
  const baseOptions = useMemo(() => optionsOn(data, draft.effectiveOn), [data, draft.effectiveOn]);
  const draftOptions = useMemo(() => applyEdits(baseOptions, draft.edits), [baseOptions, draft.edits]);
  const optionsChanged = sorted(draftOptions) !== sorted(baseOptions);
  const supersedes = data.scheduled.filter((version) => version.effective_on >= draft.effectiveOn);
  // A version starting on the chosen date is the baseline itself, so only later ones make an unchanged save meaningful (it cancels them).
  const cancels = data.scheduled.filter((version) => version.effective_on > draft.effectiveOn);
  const edited = Object.keys(draft.edits).length > 0 || draft.effectiveOn !== today;
  const changed = optionsChanged || cancels.length > 0;
  const pairBroken = incompatibleOvertimePair(draftOptions['overtime.mode'], draftOptions['workweek.alignment']);
  const fieldErrors = options.flatMap((option) => option.settings.map((setting) => settingError(setting, draftOptions[setting.key]))).filter(Boolean);
  const dateError = !/^\d{4}-\d{2}-\d{2}$/.test(draft.effectiveOn) ? 'Choose an effective date.'
    : draft.effectiveOn < today ? `Choose today (${formatDate(today)}) or a later date.` : null;
  const valid = !pairBroken && fieldErrors.length === 0 && !dateError;
  const payCalcChanged = options.some((option) => option.pay_calc && option.keys.some((settingKey) => draftOptions[settingKey] !== baseOptions[settingKey]));

  // Keep the draft across reload and Back until it is saved or discarded; it never follows another login or organization.
  useEffect(() => {
    if (savedDraft.current) return;
    writeSessionDraft<StoredDraft>(key, edited || draft.reason.trim() ? { ...draft, base: data.current_version } : null);
  }, [data.current_version, draft, edited, key]);

  // Only when Guam's date itself advances: a date that was valid yesterday moves to the new today, and the page says so.
  // Typing in the date box never triggers this.
  useEffect(() => {
    if (previousToday.current === today) return;
    const advanced = today > previousToday.current;
    previousToday.current = today;
    if (advanced && /^\d{4}-\d{2}-\d{2}$/.test(draft.effectiveOn) && draft.effectiveOn < today) {
      setMovedDate(today);
      setDraft((current) => ({ ...current, effectiveOn: today }));
    }
  }, [draft.effectiveOn, today]);

  function update(next: Partial<Draft>) {
    setDraft((current) => ({ ...current, ...next }));
    if (failure?.kind !== 'stale') setFailure(undefined);
  }

  function setOption(option: FirmDefaultOption, on: boolean) {
    const edits = { ...draft.edits };
    for (const setting of option.settings) edits[setting.key] = on ? baseOptions[setting.key] ?? setting.platform_default : null;
    update({ edits });
  }

  function setValue(settingKey: string, value: FirmDefaultValue) {
    // The overtime pair is one setting: editing half records the other half as it stands, so moving the date never splits the pair.
    const partner = OVERTIME_PAIR.find((key) => key !== settingKey && OVERTIME_PAIR.includes(settingKey as typeof OVERTIME_PAIR[number]));
    const partnerValue = partner ? draft.edits[partner] ?? draftOptions[partner] : undefined;
    update({ edits: { ...draft.edits, [settingKey]: value, ...(partner && partnerValue !== undefined && partnerValue !== null ? { [partner]: partnerValue } : {}) } });
  }

  function discard() {
    writeSessionDraft(key, null);
    setDraft({ edits: {}, effectiveOn: today, reason: '' });
    setRestoredNotice(null);
    setMovedDate(undefined);
    setFailure(undefined);
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    if (saving || !changed || !valid || !draft.reason.trim() || failure?.kind === 'stale') return;
    setSaving(true);
    setFailure(undefined);
    try {
      const next = await firmConfigDefaultsApi.update(organizationId, {
        effective_on: draft.effectiveOn, options: draftOptions, reason: draft.reason.trim(), expected_version: data.current_version,
      });
      if (!mounted.current) return;
      savedDraft.current = true;
      writeSessionDraft(key, null);
      const starts = next.saved?.effective_on ?? draft.effectiveOn;
      const count = next.inheriting_company_count;
      onSaved(next, `Firm defaults saved${starts > today ? `, scheduled to start ${guamDate(starts)}` : `, in effect today (${guamDate(starts)})`}. `
        + `${count === 0 ? 'No clients follow them yet' : `${clientsFollow(count)} them`}; clients with their own settings keep them.`);
    } catch (problem) {
      if (mounted.current) setFailure(saveFailure(problem));
    } finally {
      if (mounted.current) setSaving(false);
    }
  }

  const describe = (settingKey: string, value: FirmDefaultValue | undefined) => (value === undefined ? 'standard setting' : settingValueLabel(settingKey, value));
  const changes = options.flatMap((option) => option.settings).filter((setting) => draftOptions[setting.key] !== baseOptions[setting.key])
    .map((setting) => `${setting.label}: ${describe(setting.key, baseOptions[setting.key])} → ${describe(setting.key, draftOptions[setting.key])}`);

  return (
    <form className="space-y-5" aria-label="Change firm defaults" onSubmit={submit} noValidate>
      {restoredNotice && (
        <Alert tone={restoredNotice === 'changed' ? 'warning' : 'info'} className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{restoredNotice === 'changed'
            ? 'We kept your unsaved changes, but someone changed the firm defaults since. Check them before saving.'
            : 'We kept your unsaved changes from before.'}</span>
          {/* Not mid-save: discarding would drop the draft the save is sending. */}
          <Button type="button" variant="ghost" size="sm" disabled={saving} onClick={discard}>Discard them</Button>
        </Alert>
      )}
      <Card>
        <CardHeader><CardTitle>Change firm defaults</CardTitle></CardHeader>
        <CardContent>
          <fieldset disabled={saving} className="min-w-0 space-y-5">
            <legend className="sr-only">Firm defaults</legend>
            {options.map((option) => (
              <OptionEditor key={option.key} option={option} options={draftOptions} onToggle={(on) => setOption(option, on)} onChange={setValue} />
            ))}

            <div className="space-y-1.5">
              <label htmlFor={dateId} className="text-sm font-semibold text-neutral-950">Effective date · Guam (ChST)</label>
              <input id={dateId} type="date" min={today} value={draft.effectiveOn} required aria-describedby={dateHelpId}
                aria-invalid={dateError ? true : undefined}
                onChange={(event) => { setMovedDate(undefined); update({ effectiveOn: event.target.value }); }}
                className="block min-h-11 w-full max-w-xs rounded-lg border border-neutral-300 bg-white px-3 text-base focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:min-h-10" />
              <p id={dateHelpId} className="text-sm text-neutral-600">
                Today in Guam is {formatDate(today)}. {payCalcChanged
                  ? 'Tip and overtime defaults change pay, so they can’t start on or before the last day of a pay period that a client following them has already calculated, approved or finished.'
                  : 'These can start any day from today.'}
              </p>
              {movedDate && <p role="status" className="text-sm text-neutral-700">Guam’s date changed, so the effective date moved to today ({formatDate(movedDate)}).</p>}
              <p role={dateError ? 'alert' : undefined} className="min-h-5 text-sm font-medium text-danger-700">{dateError}</p>
              {supersedes.length > 0 && (
                <p className="text-sm text-neutral-700">Saving replaces the change scheduled for {supersedes.map((version) => formatDate(version.effective_on)).join(', ')}.</p>
              )}
            </div>

            <div className="space-y-1.5">
              <label htmlFor={reasonId} className="text-sm font-semibold text-neutral-950">Reason for this change</label>
              <Textarea id={reasonId} required maxLength={FIRM_DEFAULTS_REASON_MAX_LENGTH} className="text-base" value={draft.reason}
                onChange={(event) => update({ reason: event.target.value })} />
            </div>

            <div aria-live="polite" className="text-sm text-neutral-700">
              {changes.length ? <ul className="list-disc space-y-1 pl-5">{changes.map((line) => <li key={line} className="break-words">{line}</li>)}</ul>
                : cancels.length ? <p>No values change; saving cancels the scheduled change.</p>
                  : <p>Nothing to save yet.</p>}
            </div>

            {changed && <p className="text-sm font-medium text-neutral-900">{data.inheriting_company_count === 0
              ? 'Saving changes 0 clients. It applies once a client follows these settings.'
              : `Saving changes this for ${data.inheriting_company_count === 1 ? 'the 1 client that follows' : `up to ${data.inheriting_company_count} clients that follow`} these settings.`}</p>}
            <div className="flex flex-col gap-2 sm:flex-row">
              <Button type="submit" loading={saving} loadingLabel="Saving…" disabled={!changed || !valid || !draft.reason.trim() || failure?.kind === 'stale'}>
                Save firm defaults
              </Button>
              {/* Disabled while saving, so the draft being sent stays on screen. */}
              <Button type="button" variant="outline" disabled={saving || (!edited && !draft.reason)} onClick={discard}>Discard changes</Button>
              {failure?.kind === 'stale' && <Button type="button" variant="outline" onClick={onReload}>Reload firm defaults</Button>}
            </div>
            {/* Below the buttons, so a refusal never moves the button just pressed (UI-07). */}
            {failure?.kind === 'overlap' && (
              <OverlapGuidance detail={failure.detail} onUseDate={() => { update({ effectiveOn: failure.detail.earliest_safe_effective_on }); setFailure(undefined); }} />
            )}
            {failure && failure.kind !== 'overlap' && <Alert tone="error" role="alert">{failure.message}</Alert>}
          </fieldset>
        </CardContent>
      </Card>
    </form>
  );
}

function OptionEditor({ option, options, onToggle, onChange }: {
  option: FirmDefaultOption; options: FirmDefaultOptions; onToggle: (on: boolean) => void; onChange: (key: string, value: FirmDefaultValue) => void;
}) {
  const toggleId = useId();
  const headingId = useId();
  const set = option.keys.every((settingKey) => options[settingKey] !== undefined);
  const pair = option.key === OVERTIME_OPTION;
  const pairBroken = pair && set && incompatibleOvertimePair(options['overtime.mode'], options['workweek.alignment']);
  const standard = option.settings.map((setting) => settingValueLabel(setting.key, setting.platform_default)).join(', ');
  return (
    <section aria-labelledby={headingId} className="space-y-3 rounded-xl border border-neutral-200 p-3 sm:p-4">
      <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
        <div className="min-w-0 space-y-1">
          <div className="flex flex-wrap items-center gap-2">
            <h3 id={headingId} className="font-semibold text-neutral-950">{questionFor(option)}</h3>
            {option.pay_calc && <Badge variant="outline">Affects pay</Badge>}
          </div>
          <p className="text-sm text-neutral-700">{option.help_text}</p>
        </div>
        <label htmlFor={toggleId} className="flex min-h-11 flex-none cursor-pointer items-center gap-2 text-sm font-medium text-neutral-900 sm:min-h-9">
          <input id={toggleId} type="checkbox" checked={set} onChange={(event) => onToggle(event.target.checked)} className="h-5 w-5 accent-primary-700" />
          Choose for your firm
        </label>
      </div>
      {/* The choices open below the box, so ticking it never moves the box itself (UI-07), and nothing greyed out is shown before that. */}
      {set ? (
        <>
          <div className={cn('grid gap-3', pair && 'sm:grid-cols-2')}>
            {option.settings.map((setting) => (
              <SettingInput key={setting.key} setting={setting} value={options[setting.key]}
                pairedWith={pair ? options['overtime.mode'] : undefined} onChange={(value) => onChange(setting.key, value)} />
            ))}
          </div>
          <p className="text-sm text-neutral-600">Standard setting: {standard}.</p>
          {pair && <PairGuidance broken={pairBroken} onFix={(fix) => onChange(fix.key, fix.value)} />}
        </>
      ) : <p className="text-sm text-neutral-900">Used now: <strong className="font-semibold">{standard}</strong> <span className="text-neutral-600">(standard setting)</span></p>}
    </section>
  );
}

function SettingInput({ setting, value, pairedWith, onChange }: {
  setting: FirmDefaultSetting; value: FirmDefaultValue | undefined; pairedWith?: FirmDefaultValue;
  onChange: (value: FirmDefaultValue) => void;
}) {
  const id = useId();
  const errorId = useId();
  const error = settingError(setting, value);
  const control = 'block min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 text-base focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:min-h-10 sm:text-sm';
  return (
    <div className="min-w-0 space-y-1.5">
      <label htmlFor={id} className="text-sm font-medium text-neutral-900">{setting.label}</label>
      {setting.type === 'integer' ? (
        <input id={id} type="number" inputMode="numeric" step={1} className={cn(control, 'max-w-[10rem] tabular-nums')}
          min={(setting.allowed as { min: number }).min} max={(setting.allowed as { max: number }).max}
          value={value === undefined ? '' : String(value)} aria-invalid={error ? true : undefined} aria-describedby={errorId}
          onWheel={(event) => event.currentTarget.blur()}
          onChange={(event) => onChange(event.target.value === '' ? '' : Number.isNaN(event.target.valueAsNumber) ? event.target.value : event.target.valueAsNumber)} />
      ) : setting.type === 'boolean' ? (
        <select id={id} className={control} value={value ? 'true' : 'false'} onChange={(event) => onChange(event.target.value === 'true')}>
          <option value="false">{settingValueLabel(setting.key, false)}</option>
          <option value="true">{settingValueLabel(setting.key, true)}</option>
        </select>
      ) : (
        <select id={id} className={control} value={String(value ?? '')} onChange={(event) => onChange(event.target.value)}>
          {(setting.allowed as string[]).map((allowed) => (
            <option key={allowed} value={allowed}>
              {settingValueLabel(setting.key, allowed)}
              {setting.key === 'workweek.alignment' && allowed === 'warn_if_offset' && pairedWith !== 'source_reports' ? ' (needs Source reports)' : ''}
            </option>
          ))}
        </select>
      )}
      {setting.type === 'integer' && <p id={errorId} role={error ? 'alert' : undefined} className="min-h-5 text-sm font-medium text-danger-700">{error}</p>}
    </div>
  );
}

/** Federal rule (29 CFR §778.104): overtime is figured one workweek at a time. Said in plain words, with the fix when the pair breaks it. */
function PairGuidance({ broken, onFix }: { broken: boolean; onFix: (fix: { key: string; value: string }) => void }) {
  return (
    <div className="space-y-2">
      <p className="text-sm text-neutral-700">
        Overtime is counted one week at a time. If a pay period doesn’t line up with the week, payroll can’t count it, so <em>Warn if offset</em> only
        works when overtime comes ready from the <em>Source reports</em>. Every other choice needs <em>Aligned</em>: pay periods and weeks that match.
      </p>
      {broken && (
        <Alert tone="error" role="alert" className="space-y-3">
          <p>Warn if offset only works with Source reports overtime, so this pair can’t be saved. Choose one fix:</p>
          <div className="flex flex-col gap-2 sm:flex-row">
            <Button type="button" variant="outline" size="sm" onClick={() => onFix({ key: 'overtime.mode', value: 'source_reports' })}>Use Source reports overtime</Button>
            <Button type="button" variant="outline" size="sm" onClick={() => onFix({ key: 'workweek.alignment', value: 'aligned' })}>Use Aligned workweeks</Button>
          </div>
        </Alert>
      )}
    </div>
  );
}

/** A pay-calculation default would change pay a client already calculated: who, why, and the date that works. */
function OverlapGuidance({ detail, onUseDate }: { detail: PayPeriodImmutableError; onUseDate: () => void }) {
  return (
    <Alert tone="error" role="alert" className="space-y-3">
      <p className="font-semibold text-neutral-950">Nothing was saved: this would change pay {detail.blocking_company_name} already calculated.</p>
      <p className="break-words">{detail.error}</p>
      <p>
        Client in the way: <strong>{detail.blocking_company_name}</strong>. Earliest date that works:{' '}
        <strong>{guamDate(detail.earliest_safe_effective_on)}</strong>.
      </p>
      <Button type="button" variant="outline" onClick={onUseDate}>Use {formatDate(detail.earliest_safe_effective_on)} as the effective date</Button>
    </Alert>
  );
}
