import { useCallback, useEffect, useId, useMemo, useState } from 'react';
import { BreakSettingsCard } from './BreakSettingsCard';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { useFeedback } from '@/components/ui/action-feedback';
import { ApiError } from '@/services/api';
import {
  timekeepingPolicySettingsApi,
  type MealPayReportingMode,
  type PolicyBound,
  type PolicyNumberField,
  type TimekeepingPolicySettingsResponse,
  type TimekeepingPolicyValues,
} from '@/services/timekeeping-policy-settings';

// Company timekeeping policy (p1.08 B5): every default and allowed range from
// the server, the long-break pay policy (unpaid stays off until the
// long-break correction update), the report label for paid meals, and the
// client's wording approval that a real company needs before switch-on.
// Feedback after Save, Record or Withdraw goes to a toast and to readouts
// that sit below the buttons they follow, so no tapped control moves.

const guamTime = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', dateStyle: 'medium', timeStyle: 'short' });
const displayTime = (at: string) => guamTime.format(new Date(at));

const NUMBER_FIELDS: { field: PolicyNumberField; label: string; hint?: string }[] = [
  { field: 'long_meal_threshold_minutes', label: 'A meal break counts as long after' },
  { field: 'long_rest_threshold_minutes', label: 'A rest break counts as long after' },
  { field: 'stale_shift_hours', label: 'Ask “Are you still working?” when a shift has been open' },
  { field: 'stale_shift_post_schedule_hours', label: '…or this long past the scheduled end' },
  {
    field: 'unscheduled_long_shift_hours',
    label: 'Flag an unscheduled shift for the manager after',
    hint: 'Must be less than the “still working” hours.',
  },
  { field: 'late_delivery_review_seconds', label: 'Flag a kiosk punch that reached the server late by more than' },
];

const MEAL_MODE_LABELS: Record<MealPayReportingMode, { title: string; detail: string }> = {
  separate: {
    title: 'Separate lines',
    detail: 'On-duty meal (planned) and Paid meal (short or worked through) are shown apart.',
  },
  combined: {
    title: 'One combined line',
    detail: 'Both kinds of paid meal are shown as one Paid meals line.',
  },
};

type Draft = Record<PolicyNumberField, string> & Pick<TimekeepingPolicyValues, 'long_break_pay_policy' | 'meal_pay_reporting_mode'>;
type Status = { tone: 'success' | 'error'; message: string; conflict?: boolean } | null;
// The server's per-field 422 messages, by setting name.
type ServerErrors = Partial<Record<keyof Draft, string>>;

const DRAFT_FIELDS: (keyof Draft)[] = [...NUMBER_FIELDS.map(({ field }) => field), 'long_break_pay_policy', 'meal_pay_reporting_mode'];

function serverFieldErrors(error: unknown): ServerErrors {
  if (!(error instanceof ApiError) || error.status !== 422) return {};
  const raw = (error.data as { errors?: unknown } | undefined)?.errors;
  if (!raw || typeof raw !== 'object') return {};
  const result: ServerErrors = {};
  for (const field of DRAFT_FIELDS) {
    const messages = (raw as Record<string, unknown>)[field];
    if (Array.isArray(messages) && messages.length > 0) result[field] = messages.map(String).join(' ');
  }
  return result;
}

function unitWord(unit: PolicyBound['unit'], value: number): string {
  const singular = { minutes: 'minute', hours: 'hour', seconds: 'second' }[unit];
  return value === 1 ? singular : `${singular}s`;
}

function draftFrom(values: TimekeepingPolicyValues): Draft {
  return {
    long_break_pay_policy: values.long_break_pay_policy,
    meal_pay_reporting_mode: values.meal_pay_reporting_mode,
    ...(Object.fromEntries(NUMBER_FIELDS.map(({ field }) => [field, String(values[field])])) as Record<PolicyNumberField, string>),
  };
}

function errorMessage(error: unknown, fallback: string): string {
  return error instanceof Error && error.message ? error.message : fallback;
}

export interface TimekeepingPolicySettingsCardProps {
  // Omit to use the active company.
  companyId?: number;
  // False shows the approval as read-only. The server's can_manage decides
  // too, so this only narrows it.
  canApprove?: boolean;
  // Called after a client approval is recorded or withdrawn, so the page can
  // refresh what depends on it (the module switches' readiness).
  onWordingApprovalChange?: () => void;
}

export function TimekeepingPolicySettingsCard({ companyId, canApprove = true, onWordingApprovalChange }: TimekeepingPolicySettingsCardProps) {
  const headingId = useId();
  const { notify } = useFeedback();
  const [data, setData] = useState<TimekeepingPolicySettingsResponse | null>(null);
  const [draft, setDraft] = useState<Draft | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);
  const [busy, setBusy] = useState<'save' | 'saveBreaks' | 'approve' | 'withdraw' | null>(null);
  const [status, setStatus] = useState<Status>(null);
  const [serverErrors, setServerErrors] = useState<ServerErrors>({});
  const [note, setNote] = useState('');

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(null);
    setData(null);
    timekeepingPolicySettingsApi.get(companyId, controller.signal)
      .then((response) => {
        if (controller.signal.aborted) return;
        setData(response);
        setDraft(draftFrom(response.settings));
        setServerErrors({});
      })
      .catch((error: unknown) => {
        if (!controller.signal.aborted) setLoadError(errorMessage(error, 'The timekeeping policy could not be loaded.'));
      });
    return () => controller.abort();
  }, [companyId, attempt]);

  const fieldErrors = useMemo(() => {
    const errors: Partial<Record<PolicyNumberField, string>> = {};
    if (!data || !draft) return errors;
    for (const { field } of NUMBER_FIELDS) {
      const bound = data.bounds[field];
      const raw = draft[field].trim();
      const value = Number(raw);
      if (!/^\d+$/.test(raw) || value < bound.min || value > bound.max) {
        errors[field] = `Enter a whole number from ${bound.min} to ${bound.max}.`;
      }
    }
    if (!errors.long_rest_threshold_minutes && Number(draft.long_rest_threshold_minutes) < (data.settings.rest_break_minutes ?? 15)) {
      errors.long_rest_threshold_minutes = 'The limit must be at least the paid rest length in Break settings.';
    }
    if (!errors.long_meal_threshold_minutes && Number(draft.long_meal_threshold_minutes) < (data.settings.minimum_unpaid_meal_minutes ?? 30)) {
      errors.long_meal_threshold_minutes = 'The limit must be at least the minimum unpaid lunch in Break settings.';
    }
    if (!errors.unscheduled_long_shift_hours && !errors.stale_shift_hours &&
        Number(draft.unscheduled_long_shift_hours) >= Number(draft.stale_shift_hours)) {
      errors.unscheduled_long_shift_hours = 'Must be less than the “still working” hours.';
    }
    return errors;
  }, [data, draft]);

  const changes = useMemo(() => {
    const result: Partial<TimekeepingPolicyValues> = {};
    if (!data || !draft) return result;
    if (draft.long_break_pay_policy !== data.settings.long_break_pay_policy) result.long_break_pay_policy = draft.long_break_pay_policy;
    if (draft.meal_pay_reporting_mode !== data.settings.meal_pay_reporting_mode) result.meal_pay_reporting_mode = draft.meal_pay_reporting_mode;
    for (const { field } of NUMBER_FIELDS) {
      const value = Number(draft[field]);
      if (draft[field].trim() !== '' && value !== data.settings[field]) result[field] = value;
    }
    return result;
  }, [data, draft]);

  const hasErrors = Object.keys(fieldErrors).length > 0;
  const hasChanges = Object.keys(changes).length > 0;
  const atDefaults = data && draft ? JSON.stringify(draft) === JSON.stringify(draftFrom(data.defaults)) : true;

  const report = useCallback((next: NonNullable<Status>) => {
    setStatus(next);
    notify({ tone: next.tone, message: next.message });
  }, [notify]);

  const fail = useCallback((error: unknown, fallback: string) => {
    setServerErrors(serverFieldErrors(error));
    report({
      tone: 'error',
      message: errorMessage(error, fallback),
      conflict: error instanceof ApiError && error.status === 409,
    });
  }, [report]);

  function edit(next: Draft, field: keyof Draft) {
    setDraft(next);
    setServerErrors((current) => {
      const next = { ...current };
      delete next[field];
      return next;
    });
  }

  async function save() {
    if (!data || !hasChanges || hasErrors) return;
    setBusy('save');
    try {
      const response = await timekeepingPolicySettingsApi.update(changes, data.version, companyId);
      setData(response);
      setDraft(draftFrom(response.settings));
      setServerErrors({});
      report({ tone: 'success', message: 'Timekeeping policy saved. It applies from the next break end or clock-out.' });
    } catch (error) {
      fail(error, 'The timekeeping policy could not be saved.');
    } finally {
      setBusy(null);
    }
  }

  async function recordApproval(approved: boolean) {
    if (!data) return;
    setBusy(approved ? 'approve' : 'withdraw');
    try {
      const response = await timekeepingPolicySettingsApi.recordWordingApproval(
        {
          approved,
          note: approved ? note.trim() || undefined : undefined,
          expectedVersion: data.version,
          expectedWordingRevision: approved ? data.kiosk_wording.revision : undefined,
        },
        companyId,
      );
      setData(response);
      if (approved) setNote('');
      report({ tone: 'success', message: approved ? 'Client approval recorded.' : 'Client approval withdrawn.' });
      onWordingApprovalChange?.();
    } catch (error) {
      fail(error, approved ? 'The approval could not be recorded.' : 'The approval could not be withdrawn.');
    } finally {
      setBusy(null);
    }
  }

  const disabled = busy !== null;
  const wording = data?.kiosk_wording;
  const mayApprove = canApprove && !!wording?.can_manage;
  // An approval is on record, though maybe for an earlier wording.
  const approvalOnRecord = !!wording?.approved_at;
  const superseded = !!wording && !wording.approved && approvalOnRecord;

  return (
    <Card aria-labelledby={headingId}>
      <CardHeader>
        <CardTitle id={headingId}>Timekeeping policy</CardTitle>
        <p className="text-sm text-neutral-600">
          Applies to the kiosk and phone clock. Finished shifts keep their recorded pay.
        </p>
      </CardHeader>
      <CardContent className="space-y-6">
        {loadError && (
          <div className="space-y-2">
            <p role="alert" className="rounded-xl border border-danger-200 bg-danger-50 p-3 text-sm text-danger-950">{loadError}</p>
            <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
          </div>
        )}
        {!data && !loadError && <p role="status" className="text-sm text-neutral-600">Loading timekeeping policy…</p>}

        {data && draft && wording && (
          <>
            {data.break_types && data.settings.rest_break_minutes && data.settings.minimum_unpaid_meal_minutes && (
              <BreakSettingsCard
                key={`${companyId}-${attempt}`}
                audience="staff"
                disabled={disabled || !!loadError}
                value={{
                  ...data.settings,
                  rest_break_minutes: data.settings.rest_break_minutes,
                  minimum_unpaid_meal_minutes: data.settings.minimum_unpaid_meal_minutes,
                  break_types: data.break_types,
                  break_options: data.break_options,
                  custom_break_types: data.custom_break_types,
                  version: data.version,
                }}
                save={async (updates, version) => {
                  setBusy('saveBreaks');
                  try {
                    setData(await timekeepingPolicySettingsApi.update(updates, version, companyId));
                  } finally {
                    setBusy(null);
                  }
                }}
                saveBreakTypes={async (breakTypes, version) => {
                  setBusy('saveBreaks');
                  try {
                    setData(await timekeepingPolicySettingsApi.updateBreakTypes(breakTypes, version, companyId));
                  } finally {
                    setBusy(null);
                  }
                }}
                reload={() => setAttempt((value) => value + 1)}
              />
            )}
            <section aria-labelledby={`${headingId}-wording`} className="space-y-3 rounded-xl border border-neutral-200 p-4">
              <div className="flex items-start justify-between gap-3">
                <h3 id={`${headingId}-wording`} className="text-sm font-semibold text-neutral-900">Client approval of these rules and the worker wording</h3>
                <Badge variant={wording.approved ? 'success' : wording.required_for_switch_on ? 'warning' : 'outline'}>
                  {wording.approved ? 'Approved' : wording.required_for_switch_on ? 'Needed' : 'Not required'}
                </Badge>
              </div>
              <p className="text-sm text-neutral-600">
                Withdrawing an approval stops the phone clock from being turned on. It doesn’t turn off a phone clock that is already on.
              </p>
              {mayApprove ? (
                <>
                  <Textarea
                    aria-label="Approval note (optional)"
                    placeholder="Optional note, for example who confirmed and how"
                    maxLength={500}
                    value={note}
                    onChange={(event) => setNote(event.target.value)}
                    disabled={disabled}
                    className="min-h-[64px]"
                  />
                  <div className="flex flex-col gap-2 sm:flex-row">
                    <Button
                      type="button"
                      variant="secondary"
                      onClick={() => void recordApproval(true)}
                      disabled={disabled}
                      loading={busy === 'approve'}
                      loadingLabel="Recording…"
                    >
                      Record client approval
                    </Button>
                    <Button
                      type="button"
                      variant="ghost"
                      onClick={() => void recordApproval(false)}
                      disabled={disabled || !approvalOnRecord}
                      loading={busy === 'withdraw'}
                      loadingLabel="Withdrawing…"
                    >
                      Withdraw approval
                    </Button>
                  </div>
                </>
              ) : (
                <p className="text-sm text-neutral-600" data-testid="wording-approval-read-only">
                  Only an organization admin can record or withdraw this approval.
                </p>
              )}
              {/* After the buttons, so a status that grows never moves them. */}
              <p className="text-sm text-neutral-700" data-testid="wording-approval-status" aria-live="polite">
                {wording.approved
                  ? `Approved${wording.approved_by ? ` by ${wording.approved_by.name}` : ''}${wording.approved_at ? ` on ${displayTime(wording.approved_at)}` : ''} (wording ${wording.approved_revision ?? wording.revision}).${wording.note ? ` Note: ${wording.note}` : ''}`
                  : superseded
                    ? `The approval on record${wording.approved_by ? ` from ${wording.approved_by.name}` : ''}${wording.approved_at ? ` on ${displayTime(wording.approved_at)}` : ''} was for wording ${wording.approved_revision ?? 'an earlier revision'}. The wording is now ${wording.revision}, so it no longer counts. Record it again once the client has confirmed the new wording.`
                    : wording.required_for_switch_on
                      ? 'Needed before this company’s kiosk or phone clock can be turned on. Record it once the client has confirmed the defaults and the worker wording.'
                      : 'Not needed for this company: the time clock can be turned on without it.'}
              </p>
            </section>

            <fieldset className="space-y-2">
              <legend className="text-sm font-semibold text-neutral-900">When a break runs past its limit</legend>
              {data.long_break_pay_policy_options.map((option) => (
                <label key={option.value} className={`flex gap-3 rounded-xl border p-3 text-sm ${option.available ? 'border-neutral-200' : 'border-neutral-200 bg-neutral-50 text-neutral-500'}`}>
                  <input
                    type="radio"
                    name={`${headingId}-long-break-pay-policy`}
                    value={option.value}
                    checked={draft.long_break_pay_policy === option.value}
                    disabled={!option.available || disabled}
                    onChange={() => edit({ ...draft, long_break_pay_policy: option.value }, 'long_break_pay_policy')}
                    className="mt-1"
                  />
                  <span>
                    <span className="font-medium">
                      {option.value === 'paid_until_reviewed' ? 'Keep it paid until a manager reviews it' : 'Unpaid until reviewed'}
                      {option.value === data.defaults.long_break_pay_policy && ' (default)'}
                    </span>
                    {option.unavailable_reason && <span className="mt-1 block">Not available yet. {option.unavailable_reason}</span>}
                  </span>
                </label>
              ))}
              {serverErrors.long_break_pay_policy && (
                <p role="alert" className="text-sm text-danger-600">{serverErrors.long_break_pay_policy}</p>
              )}
            </fieldset>

            <div className="grid gap-x-4 gap-y-1 sm:grid-cols-2">
              {NUMBER_FIELDS.map(({ field, label, hint }) => {
                const bound = data.bounds[field];
                const fallback = data.defaults[field];
                const helper = `Default ${fallback} ${unitWord(bound.unit, fallback)} · allowed ${bound.min}–${bound.max} ${bound.unit}.${hint ? ` ${hint}` : ''}`;
                return (
                  <div key={field} className="min-h-[7.5rem]">
                    <Input
                      label={`${label} (${bound.unit})`}
                      type="number"
                      inputMode="numeric"
                      min={bound.min}
                      max={bound.max}
                      step={1}
                      value={draft[field]}
                      disabled={disabled}
                      error={fieldErrors[field] ?? serverErrors[field]}
                      helperText={helper}
                      onChange={(event) => edit({ ...draft, [field]: event.target.value }, field)}
                    />
                  </div>
                );
              })}
            </div>

            <fieldset className="space-y-2">
              <legend className="text-sm font-semibold text-neutral-900">Paid meals in the hours worksheet</legend>
              {data.meal_pay_reporting_modes.map((mode) => (
                <label key={mode} className="flex gap-3 rounded-xl border border-neutral-200 p-3 text-sm">
                  <input
                    type="radio"
                    name={`${headingId}-meal-pay-reporting-mode`}
                    value={mode}
                    checked={draft.meal_pay_reporting_mode === mode}
                    disabled={disabled}
                    onChange={() => edit({ ...draft, meal_pay_reporting_mode: mode }, 'meal_pay_reporting_mode')}
                    className="mt-1"
                  />
                  <span>
                    <span className="font-medium">{MEAL_MODE_LABELS[mode].title}{mode === data.defaults.meal_pay_reporting_mode && ' (default)'}</span>
                    <span className="mt-1 block text-neutral-600">{MEAL_MODE_LABELS[mode].detail}</span>
                  </span>
                </label>
              ))}
              <p className="text-xs text-neutral-600">Only the labels change. Pay and saved breaks are the same either way.</p>
              {serverErrors.meal_pay_reporting_mode && (
                <p role="alert" className="text-sm text-danger-600">{serverErrors.meal_pay_reporting_mode}</p>
              )}
            </fieldset>

            <div className="flex flex-col gap-2 sm:flex-row">
              <Button
                type="button"
                onClick={() => void save()}
                disabled={disabled || !hasChanges || hasErrors}
                loading={busy === 'save'}
                loadingLabel="Saving…"
              >
                Save policy
              </Button>
              <Button
                type="button"
                variant="outline"
                onClick={() => { setDraft(draftFrom(data.defaults)); setServerErrors({}); }}
                disabled={disabled || atDefaults}
              >
                Use the defaults
              </Button>
            </div>

            <div className="min-h-12" aria-live="polite" data-testid="policy-settings-status">
              {status && (
                <div className="flex flex-wrap items-center gap-2">
                  <p className={`text-sm ${status.tone === 'error' ? 'text-danger-700' : 'text-success-800'}`}>{status.message}</p>
                  {status.conflict && (
                    <Button type="button" size="sm" variant="outline" onClick={() => { setStatus(null); setAttempt((value) => value + 1); }}>
                      Reload policy
                    </Button>
                  )}
                </div>
              )}
              {!status && data.updated_at && (
                <p className="text-xs text-neutral-500">
                  Last changed {displayTime(data.updated_at)}{data.updated_by ? ` by ${data.updated_by.name}` : ''}.
                </p>
              )}
            </div>
          </>
        )}
      </CardContent>
    </Card>
  );
}

export default TimekeepingPolicySettingsCard;
