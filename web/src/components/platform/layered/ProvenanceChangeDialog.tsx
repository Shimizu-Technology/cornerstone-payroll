import { useEffect, useId, useRef, useState } from 'react';
import { CalendarClock } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Textarea } from '@/components/ui/textarea';
import { formatDate } from '@/lib/display-date';
import { useGuamToday } from '@/lib/useGuamToday';
import { ApiError } from '@/services/api';
import { operatingProfileApi, type LayeredSetting, type LayeredSettings, type OperatingProfileResponse } from '@/services/operating-profile';
import { changesPay, settingsFor, type ProvenanceChange } from './provenanceChange';
import { PROVENANCE_LABELS, provenanceLabel, settingValueLabel } from './settingLabels';

const NEXT_DRAFT = /Choose the start of the next draft pay period \((\d{4}-\d{2}-\d{2})\)/;
const same = (left: unknown, right: unknown) => JSON.stringify(left) === JSON.stringify(right);

/**
 * Reset to inherited (one setting) or Adopt firm defaults (all of them), with
 * what each value becomes and when. A change that only moves provenance, or a
 * portal preference, can start today; one that changes pay starts at a draft
 * pay period, and the server's refusal offers that date in one click.
 */
export function ProvenanceChangeDialog({ change, profile, companyId, layered = profile.layered_settings!, onClose, onDone }: {
  change: ProvenanceChange; profile: OperatingProfileResponse; companyId: number;
  /** The settings as they stand before the change: today's, or a scheduled version's while it is being edited. */
  layered?: LayeredSettings;
  onClose: () => void; onDone: (profile: OperatingProfileResponse, message: string) => void;
}) {
  const today = useGuamToday();
  const rows = settingsFor(change, layered.settings);
  const pay = changesPay(rows);
  const latest = profile.history[0];
  const scheduledVersion = latest && latest.effective_on > today ? latest.effective_on : null;
  const drafts = profile.available_effective_dates;
  const todayAllowed = !scheduledVersion;
  // A pay change, or one after a scheduled version, has to start at a draft pay period; with none open there is no date to offer.
  const needsDraft = !todayAllowed || pay;
  const noDate = needsDraft && drafts.length === 0;
  // Draft dates are open draft pay periods' start dates, which can be before today and are still valid; only Today depends on the clock.
  const pick = (on: string) => (needsDraft ? drafts[0] ?? '' : on);
  const [effectiveOn, setEffectiveOn] = useState(() => pick(today));
  const previousToday = useRef(today);
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<{ message: string; nextDraft?: string }>();
  // Dates payroll suggested stay offered after their error is dismissed.
  const [suggested, setSuggested] = useState<string[]>([]);
  // What each setting inherits on a later effective date (Today uses the profile already loaded).
  const [preview, setPreview] = useState<{ date: string; settings: LayeredSetting[] } | null>(null);
  const reasonId = useId();
  const dateId = useId();
  const dateHelpId = useId();
  const dates = [...new Set([...(todayAllowed ? [today] : []), ...drafts, ...suggested])].sort();
  const previewReady = effectiveOn === today || preview?.date === effectiveOn;
  const afterFor = (row: LayeredSetting) => (effectiveOn !== today && preview?.date === effectiveOn
    ? preview.settings.find((setting) => setting.key === row.key) ?? row : row);

  useEffect(() => {
    if (!effectiveOn || effectiveOn === today) return;
    const controller = new AbortController();
    // A failed or unexpected answer keeps today's preview; the save itself doesn't depend on it.
    Promise.resolve().then(() => operatingProfileApi.get(companyId, controller.signal, effectiveOn)).then(
      (next) => {
        const settings = next?.layered_settings?.settings;
        if (!controller.signal.aborted && Array.isArray(settings)) setPreview({ date: effectiveOn, settings });
      },
      () => undefined,
    );
    return () => controller.abort();
  }, [companyId, effectiveOn, today]);

  // Left open past Guam midnight, a date that was Today moves to the new today (or the first open draft). A chosen draft date stays.
  useEffect(() => {
    if (previousToday.current === today) return;
    const previous = previousToday.current;
    previousToday.current = today;
    if (today > previous && effectiveOn === previous && !drafts.includes(previous)) setEffectiveOn(needsDraft ? drafts[0] ?? '' : today);
  }, [drafts, effectiveOn, needsDraft, today]);
  const title = change.kind === 'adopt' ? `Adopt firm defaults for ${profile.client_name}?` : `Reset ${rows.length > 1 ? 'overtime and workweek alignment' : rows[0]?.label ?? 'this setting'} to inherited?`;

  async function confirm() {
    if (saving || noDate || !reason.trim() || !effectiveOn) return;
    setSaving(true);
    setError(undefined);
    try {
      const response = await operatingProfileApi.update(companyId, {
        effective_on: effectiveOn, reason: reason.trim(), lock_version: profile.lock_version,
        ...(change.kind === 'adopt' ? { adopt_firm_defaults: true } : { reset_override_keys: [change.key] }),
      });
      const after = response.layered_settings?.settings ?? [];
      const subject = change.kind === 'adopt' ? 'Firm defaults adopted' : `${rows.length > 1 ? 'Overtime and workweek alignment' : rows[0].label} reset to inherited`;
      let message: string;
      if (effectiveOn > today) {
        message = `${subject}, starting ${formatDate(effectiveOn)} (the start of a draft pay period, Guam ChST). Pay already calculated keeps its values, and the current values stay until then.`;
      } else {
        const now = rows.map((row) => after.find((setting) => setting.key === row.key)).filter((setting): setting is LayeredSetting => Boolean(setting));
        message = `${subject}, in effect today. ${now.map((setting) => `${setting.label}: ${settingValueLabel(setting.key, setting.value)} (${provenanceLabel(setting)})`).join('; ')}.`;
      }
      onDone(response, message);
    } catch (problem) {
      if (!(problem instanceof ApiError)) {
        // The request may or may not have reached payroll, so don't claim either way.
        setError({ message: 'Payroll couldn’t confirm whether this change saved. Close this and reload the page to see where it stands before trying again.' });
      } else {
        const nextDraft = problem.status === 422 ? NEXT_DRAFT.exec(problem.message)?.[1] : undefined;
        if (nextDraft) setSuggested((current) => (current.includes(nextDraft) ? current : [...current, nextDraft]));
        setError({
          message: problem.status === 409
            ? 'This client’s settings changed since the page loaded, so nothing was saved. Close this, reload the page, and try again.'
            : `${problem.message || 'The change could not be saved.'} Nothing was saved.`,
          nextDraft,
        });
      }
      setSaving(false);
    }
  }

  return (
    <Dialog open dismissOnEscape={!saving} onOpenChange={(open) => { if (!open && !saving) onClose(); }}>
      {/* Only the body scrolls, so Cancel and the action stay on screen at any viewport height. */}
      <DialogContent className="flex max-h-[calc(100dvh-2rem)]! sm:max-h-[calc(100dvh-5rem)]! mx-auto! w-[calc(100%-2rem)] max-w-xl flex-col overflow-hidden! p-0!">
        <DialogHeader className="shrink-0 px-4 pt-4 sm:px-6 sm:pt-6">
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>
            {change.kind === 'adopt'
              ? 'Every firm-defaultable setting follows the firm’s defaults from the effective date. Anything you change here afterwards becomes this client’s own value again.'
              : rows.length > 1
                ? 'Overtime mode and workweek alignment reset together, so the pair always comes from one place (29 CFR §778.104).'
                : 'This client stops using its own value and inherits again; it then follows the firm or platform default when that changes.'}
          </DialogDescription>
        </DialogHeader>
        <div className="min-h-0 flex-1 space-y-4 overflow-y-auto px-4 py-4 sm:px-6">
          {change.kind === 'reset' && layered.legacy_pinned && (
            <p className="text-sm text-neutral-700">
              This client is kept at its earlier values (Pinned to client). Resetting this setting unpins it: every other firm-defaultable setting keeps
              exactly the value it has now, saved as this client’s own value.
            </p>
          )}
          <div className="overflow-x-auto rounded-xl border border-neutral-200">
            <table className="w-full text-sm">
              <thead className="bg-neutral-50 text-left text-xs font-medium text-neutral-600">
                <tr><th scope="col" className="px-3 py-2">Setting</th><th scope="col" className="px-3 py-2">Now</th><th scope="col" className="px-3 py-2">After</th></tr>
              </thead>
              <tbody>
                {rows.map((row) => (
                  <tr key={row.key} className="border-t border-neutral-200">
                    <th scope="row" className="px-3 py-2 text-left font-medium text-neutral-900">{row.label}</th>
                    <td className="px-3 py-2">{settingValueLabel(row.key, row.value)}<span className="block text-xs text-neutral-600">{provenanceLabel(row)}</span></td>
                    <td className="px-3 py-2">{settingValueLabel(row.key, afterFor(row).inherited_value)}
                      <span className="block text-xs text-neutral-600">{afterFor(row).firm_default_value !== null && same(afterFor(row).firm_default_value, afterFor(row).inherited_value) ? PROVENANCE_LABELS.firm : 'Inherited'}</span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          {effectiveOn && effectiveOn !== today && (
            <p aria-live="polite" className="text-sm text-neutral-600">
              {previewReady ? `“After” shows what it inherits on ${formatDate(effectiveOn)}.` : `Checking what it inherits on ${formatDate(effectiveOn)}…`}
            </p>
          )}
          {noDate ? (
            <Alert tone="warning" role="status">
              <p className="font-semibold text-neutral-950">Create the next draft pay period first.</p>
              <p>{scheduledVersion
                ? `A change is already scheduled for ${formatDate(scheduledVersion)}, so this has to start at a draft pay period on or after it, and none is open yet.`
                : 'This changes how pay is calculated, so it has to start at a draft pay period, and none is open yet.'} Create the next draft pay period from Pay Periods, then come back. Nothing has changed.</p>
            </Alert>
          ) : (
          <div className="space-y-1.5">
            <label htmlFor={dateId} className="text-sm font-semibold text-neutral-950">Effective date · Guam (ChST)</label>
            <select id={dateId} value={effectiveOn} disabled={saving} aria-describedby={dateHelpId} onChange={(event) => setEffectiveOn(event.target.value)}
              className="block min-h-11 w-full max-w-sm rounded-lg border border-neutral-300 bg-white px-3 text-base focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200 sm:min-h-10 sm:text-sm">
              {dates.map((date) => <option key={date} value={date}>{date === today ? `Today, ${formatDate(date)}` : `Draft pay period starting ${formatDate(date)}`}</option>)}
            </select>
            <p id={dateHelpId} className="flex gap-2 text-sm text-neutral-600">
              <CalendarClock aria-hidden="true" className="mt-0.5 h-4 w-4 flex-none" />
              <span>{scheduledVersion
                ? `A change is already scheduled for ${formatDate(scheduledVersion)}, so this starts at a draft pay period on or after it.`
                : pay
                  ? 'This changes how pay is calculated, so it can’t touch pay periods payroll already calculated: it starts at the next draft pay period.'
                  : 'No pay amounts change, so this can start today.'}</span>
            </p>
          </div>
          )}
          <div className="space-y-1.5">
            <label htmlFor={reasonId} className="text-sm font-semibold text-neutral-950">Reason for this change</label>
            <Textarea id={reasonId} value={reason} disabled={saving} maxLength={2000} className="text-base" onChange={(event) => setReason(event.target.value)} />
          </div>
          {error && (
            <Alert tone="error" role="alert" className="space-y-2">
              <p>{error.message}</p>
              {error.nextDraft && (
                <Button type="button" variant="outline" size="sm" onClick={() => { setEffectiveOn(error.nextDraft!); setError(undefined); }}>
                  Schedule for {formatDate(error.nextDraft)}
                </Button>
              )}
            </Alert>
          )}
        </div>
        <DialogFooter className="shrink-0 gap-2 border-t border-neutral-200 bg-white px-4 py-3 sm:gap-0 sm:px-6 sm:py-4">
          <Button type="button" variant="outline" className="min-h-11!" disabled={saving} onClick={onClose}>Cancel</Button>
          <Button type="button" className="min-h-11!" loading={saving} loadingLabel="Saving…" disabled={noDate || !reason.trim() || !effectiveOn} onClick={() => void confirm()}>
            {change.kind === 'adopt' ? 'Adopt firm defaults' : 'Reset to inherited'}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
