import { useRef, useState, type FormEvent, type ReactElement } from 'react';
import { enterNeverSends } from '@/lib/enterKey';
import { useFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { useFirmName } from '@/hooks/useFirmName';
import { hoursMode, incompleteEntry, rateText, rowFields } from '@/lib/payrollEntryRow';
import { clientPayrollSubmissionsApi, type ChangeRow, type ExtraHoursConfig, type PeriodDetail, type StillNeeded as NeededEntry } from '@/services/payrollSubmissions';
import { EntryFields } from './EntryFields';

const NO_CONFIG: ExtraHoursConfig = { mode: 'split', overtime_mode: 'source_reports', workweeks: [] };

/**
 * What the client said they'd send later, each with a button to add it here.
 * Only that answer goes; the files and everything else stay as sent.
 * updating: the full form is open below, and has these entries in it too.
 */
export function StillNeeded({ period, canAdd, updating, onSent, onBusyChange }: {
  period: PeriodDetail; canAdd: boolean; updating: boolean; onSent: (detail: PeriodDetail, message: string) => void; onBusyChange: (busy: boolean) => void;
}): ReactElement | null {
  const [open, setOpen] = useState<number | null>(null);
  const [busy, setBusy] = useState(false);
  const needed = period.still_needed || [];
  if (!needed.length) return null;
  return <div role="group" aria-label="Still needed" className="rounded-lg border border-warning-300 bg-warning-50 px-3 py-2">
    <ul className="divide-y divide-warning-200">
      {needed.map(entry => {
        const row = period.standing_changes?.find(item => item.standing_change_id === entry.standing_change_id);
        const shown = canAdd && !updating && row && open === entry.standing_change_id;
        return <li key={entry.standing_change_id} className="space-y-3 py-2">
          <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
            <p className="min-w-0 break-words text-sm font-semibold text-warning-950">Still needed: {entry.text}</p>
            {canAdd && row && <Button type="button" size="sm" className="min-h-11 shrink-0" variant={shown ? 'outline' : 'primary'} disabled={updating || busy} aria-expanded={Boolean(shown)}
              aria-label={`${shown ? 'Close' : 'Add'} ${entry.text}`} onClick={() => setOpen(shown ? null : entry.standing_change_id)}>{shown ? 'Close' : entry.kind === 'owner_pay' ? 'Add pay' : 'Add hours'}</Button>}
          </div>
          {shown && <AddEntry entry={entry} standing={row} period={period} onBusyChange={value => { setBusy(value); onBusyChange(value); }}
            onSent={(detail, message) => { setOpen(null); onSent(detail, message); }} />}
        </li>;
      })}
    </ul>
    {canAdd && updating && <p className="pb-2 text-sm text-warning-950">You can fill this in on the update below.</p>}
  </div>;
}

function AddEntry({ entry, standing, period, onSent, onBusyChange }: {
  entry: NeededEntry; standing: ChangeRow; period: PeriodDetail; onSent: (detail: PeriodDetail, message: string) => void; onBusyChange: (busy: boolean) => void;
}): ReactElement {
  const firm = useFirmName();
  const { notify } = useFeedback();
  const config = period.extra_hours_config || NO_CONFIG;
  const mode = hoursMode(standing.contractor, config);
  const oneWeek = config.workweeks.length === 1;
  const [row, setRow] = useState<ChangeRow>(standing);
  const [rate, setRate] = useState(standing.wage_rate);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const retry = useRef<{ answer: string; key: string } | null>(null);
  const change = (patch: Partial<ChangeRow>): void => { setError(null); setRow(value => ({ ...value, ...patch })); };
  const label = standing.label || entry.employee_name;
  const pay = entry.kind === 'owner_pay';

  const send = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (busy || !period.current_revision) return;
    if (incompleteEntry(row, mode, oneWeek)) {
      setError(pay ? 'Enter an amount greater than zero.' : mode === 'workweek' && !oneWeek && !row.workweek ? 'Enter the hours and choose the week they were worked in.' : 'Enter hours greater than zero.');
      return;
    }
    const answer = { ...rowFields(row, pay ? undefined : mode, oneWeek), ...(!pay && !row.skipped && rate ? { shown_rate: rate } : {}) };
    // The same answer pressed again after a lost connection is sent only once.
    const said = JSON.stringify([answer, period.current_revision]);
    if (retry.current?.answer !== said) retry.current = { answer: said, key: crypto.randomUUID() };
    setBusy(true); onBusyChange(true); setError(null);
    try {
      const response = await clientPayrollSubmissionsApi.answerLater(period.ref, { answer, based_on_revision: period.current_revision, idempotency_key: retry.current.key });
      const message = `Sent the ${entry.text} to ${firm}. Your files stay as you sent them.`;
      notify({ tone: 'success', message });
      onSent(response.data, message);
    } catch (err) {
      const details = (err as { data?: { details?: Record<string, string[]> } }).data?.details;
      // Refused, maybe because their raise was approved while this was open:
      // show the pay it uses now, so checking it and sending again works.
      if (details && !pay) {
        const now = await clientPayrollSubmissionsApi.get(period.ref).catch(() => null);
        const current = now?.data.standing_changes?.find(item => item.standing_change_id === entry.standing_change_id)?.wage_rate;
        if (current) setRate(current);
      }
      setError(Object.values(details || {}).flat()[0] || (err instanceof Error ? err.message : 'That did not send. Try again.'));
      setBusy(false);
    } finally { onBusyChange(false); }
  };

  return <form onSubmit={event => void send(event)} onKeyDown={enterNeverSends} noValidate aria-label={`Add ${entry.text}`} className="rounded-lg border border-neutral-200 bg-white p-3">
    <fieldset disabled={busy} className="min-w-0 space-y-3">
      {standing.help_text && <p className="break-words text-sm text-neutral-600">{standing.help_text}</p>}
      {!pay && rate && <p className="text-sm text-neutral-700">{standing.wage_rate_label ? `${standing.wage_rate_label} · ` : ''}{rateText(rate)}/hr</p>}
      <EntryFields row={row} label={label} mode={mode} config={config} disabled={row.skipped} onChange={change} />
      {standing.allow_none !== false && <label className="flex min-h-11 items-center gap-2 text-sm"><input type="checkbox" checked={!!row.skipped} onChange={event => change({ skipped: event.target.checked || undefined })} /><span>None this period<span className="sr-only">: {label}</span></span></label>}
      {/* Room kept for a problem, so Send never moves under the finger. */}
      <p role="alert" className="min-h-5 break-words text-sm text-danger-700">{error}</p>
      <Button type="submit" className="w-full sm:w-auto" loading={busy} loadingLabel="Sending…">Send to {firm}</Button>
    </fieldset>
  </form>;
}
