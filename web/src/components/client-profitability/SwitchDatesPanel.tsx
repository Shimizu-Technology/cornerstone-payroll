import { useCallback, useEffect, useId, useState } from 'react';
import { Button } from '@/components/ui/button';
import { clientProfitabilityApi, type SwitchDate, type SwitchDatesData } from '@/services/clientProfitability';
import { formatDate, formatDateTime } from './format';
import { SelectField } from './SelectField';

const FIELD = 'block min-h-11 w-full rounded-xl border border-neutral-300 bg-white px-3.5 py-2.5 text-base text-neutral-900 shadow-sm focus-visible:border-primary-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-200';

function subjectValue(kind: SwitchDate['subject_kind'], id?: number | null): string {
  return kind === 'company' ? 'company' : `${kind}:${id}`;
}

/**
 * Native-time switch dates (p2.07): from which day Payroll's own time counts
 * instead of Tax's hours, for everyone or one person. Renders nothing until
 * the practice company uses Payroll's own time.
 */
export function SwitchDatesPanel({ onChanged }: { onChanged: () => void }) {
  const [data, setData] = useState<SwitchDatesData | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [subject, setSubject] = useState('company');
  const [effectiveOn, setEffectiveOn] = useState('');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);
  const [retiring, setRetiring] = useState<number | null>(null);
  const [retireReason, setRetireReason] = useState('');
  const dateId = useId();
  const reasonId = useId();
  const retireId = useId();

  const load = useCallback(() => {
    void clientProfitabilityApi.switchDates().then(setData)
      .catch((loadError: unknown) => setError(loadError instanceof Error ? loadError.message : 'Couldn’t load switch dates.'));
  }, []);
  useEffect(load, [load]);

  if (!data?.available) return null;

  const active = data.boundaries.filter((boundary) => boundary.status === 'active');
  const retired = data.boundaries.filter((boundary) => boundary.status === 'retired');

  async function save() {
    const [kind, id] = subject.split(':');
    setSaving(true);
    setError(null);
    try {
      const next = await clientProfitabilityApi.setSwitchDate({
        subject_kind: kind as SwitchDate['subject_kind'],
        effective_on: effectiveOn,
        reason,
        ...(kind === 'tax_user' ? { tax_user_id: Number(id) } : {}),
        ...(kind === 'time_only_user' ? { user_id: Number(id) } : {}),
      });
      setData(next);
      setReason('');
      onChanged();
    } catch (saveError) {
      setError(saveError instanceof Error ? saveError.message : 'Couldn’t save the switch date.');
    } finally {
      setSaving(false);
    }
  }

  async function retire(id: number) {
    setSaving(true);
    setError(null);
    try {
      setData(await clientProfitabilityApi.retireSwitchDate(id, retireReason));
      setRetiring(null);
      setRetireReason('');
      onChanged();
    } catch (retireError) {
      setError(retireError instanceof Error ? retireError.message : 'Couldn’t retire the switch date.');
    } finally {
      setSaving(false);
    }
  }

  return (
    <section aria-labelledby="switch-dates-heading" className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 shadow-sm sm:p-6">
      <div>
        <h2 id="switch-dates-heading" className="text-lg font-semibold text-neutral-950">Switch to Payroll time</h2>
        <p className="mt-1 text-sm leading-6 text-neutral-700">
          From each date, hours count from the Payroll clock and Log my day instead of Tax. Before it, Tax’s hours count. A person’s own date
          overrides the company-wide one. Tax refreshes never save hours on or after a person’s date.
        </p>
        {!data.phone_clock_on && <p className="mt-2 text-sm text-amber-900">The Phone clock is off for {data.practice_company?.name}, so dates can’t change.</p>}
      </div>

      {active.length === 0
        ? <p className="text-sm text-neutral-600">No switch dates yet: everyone’s hours still count from Tax.</p>
        : (
          <ul className="space-y-2">
            {active.map((boundary) => (
              <li key={boundary.id} className="rounded-xl border border-neutral-200 p-3 text-sm">
                <div className="flex flex-wrap items-baseline justify-between gap-2">
                  <span><strong className="text-neutral-900">{boundary.name ?? 'Everyone else'}</strong> · from {formatDate(boundary.effective_on)}</span>
                  <Button variant="outline" className="min-h-11" onClick={() => { setRetiring(boundary.id); setRetireReason(''); }} disabled={saving || !data.phone_clock_on}>
                    Retire
                  </Button>
                </div>
                <p className="mt-1 text-neutral-600">{boundary.reason} · set by {boundary.set_by ?? 'an admin'} {formatDateTime(boundary.set_at)}</p>
                {retiring === boundary.id && (
                  <div className="mt-2 space-y-2">
                    <label htmlFor={retireId} className="block text-sm font-medium text-neutral-700">Why retire this date?</label>
                    <input id={retireId} className={FIELD} value={retireReason} maxLength={500} onChange={(event) => setRetireReason(event.target.value)} />
                    <div className="flex flex-wrap gap-2">
                      <Button className="min-h-11" onClick={() => void retire(boundary.id)} loading={saving} disabled={retireReason.trim() === ''}>Retire date</Button>
                      <Button variant="outline" className="min-h-11" onClick={() => setRetiring(null)}>Cancel</Button>
                    </div>
                  </div>
                )}
              </li>
            ))}
          </ul>
        )}

      {data.phone_clock_on && (
        <div className="grid gap-3 lg:grid-cols-3">
          <SelectField label="Who" value={subject} onChange={(event) => setSubject(event.target.value)}>
            <option value="company">Everyone without their own date</option>
            {data.subjects?.tax_users.map((person) => (
              <option key={person.tax_user_id} value={subjectValue('tax_user', person.tax_user_id)}>{person.name}</option>
            ))}
            {data.subjects?.time_only_users.map((person) => (
              <option key={person.user_id} value={subjectValue('time_only_user', person.user_id)}>{person.name} (time only)</option>
            ))}
          </SelectField>
          <div>
            <label htmlFor={dateId} className="block text-sm font-medium text-neutral-700">First day on Payroll time</label>
            <input id={dateId} type="date" className={`${FIELD} mt-1.5`} value={effectiveOn} onChange={(event) => setEffectiveOn(event.target.value)} />
          </div>
          <div>
            <label htmlFor={reasonId} className="block text-sm font-medium text-neutral-700">Reason</label>
            <input id={reasonId} className={`${FIELD} mt-1.5`} value={reason} maxLength={500} onChange={(event) => setReason(event.target.value)} />
          </div>
          <div className="lg:col-span-3">
            <Button className="min-h-11" onClick={() => void save()} loading={saving} disabled={effectiveOn === '' || reason.trim() === ''}>Save switch date</Button>
          </div>
        </div>
      )}

      <p role="alert" className="min-h-5 text-sm text-red-800">{error}</p>

      {retired.length > 0 && (
        <details className="text-sm">
          <summary className="flex min-h-11 cursor-pointer items-center font-semibold text-neutral-900">Earlier dates ({retired.length})</summary>
          <ul className="mt-2 space-y-1 text-neutral-700">
            {retired.map((boundary) => (
              <li key={boundary.id}>
                {boundary.name ?? 'Everyone else'} · {formatDate(boundary.effective_on)} · retired by {boundary.retired_by ?? 'an admin'} {formatDateTime(boundary.retired_at)}: {boundary.retire_reason}
              </li>
            ))}
          </ul>
        </details>
      )}
    </section>
  );
}
