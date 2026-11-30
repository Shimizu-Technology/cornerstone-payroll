import { useEffect, useState, type FormEvent } from 'react';
import { formatISO, parseISO, subDays } from 'date-fns';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import { moduleSwitchesApi, type CompanyModule, type ModuleSwitchStatus } from '@/services/module-switches';

const guamTime = new Intl.DateTimeFormat('en-US', {
  timeZone: 'Pacific/Guam', dateStyle: 'medium', timeStyle: 'short',
});
const displayTime = (at: string) => guamTime.format(new Date(at));

export function CompanyModules({ companyId, canManage }: { companyId: number; canManage: boolean }) {
  const [status, setStatus] = useState<ModuleSwitchStatus>();
  const [loadError, setLoadError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState<string>();
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<{ message: string; conflict: boolean }>();
  const [saved, setSaved] = useState('');
  const [catchUpFrom, setCatchUpFrom] = useState('');
  const [catchUp, setCatchUp] = useState<{ date: string; employees?: number; sources?: number }>();

  useEffect(() => {
    if (!catchUpFrom || editing !== 'hr.checklists') return;
    const controller = new AbortController();
    void moduleSwitchesApi.previewCatchUp(companyId, catchUpFrom, controller.signal)
      .then(data => { if (!controller.signal.aborted) setCatchUp({ date: catchUpFrom, ...data }); })
      .catch(() => { if (!controller.signal.aborted) setCatchUp({ date: catchUpFrom }); });
    return () => controller.abort();
  }, [companyId, catchUpFrom, editing]);

  useEffect(() => {
    const controller = new AbortController();
    void moduleSwitchesApi.get(companyId, controller.signal)
      .then(data => { if (!controller.signal.aborted) setStatus(data); })
      .catch((problem: unknown) => {
        if (!controller.signal.aborted) setLoadError(problem instanceof Error ? problem.message : 'Modules could not be loaded.');
      });
    return () => controller.abort();
  }, [companyId, attempt]);

  function reload() {
    setStatus(undefined);
    setCatchUpFrom('');
    setCatchUp(undefined);
    setEditing(undefined);
    setError(undefined);
    setLoadError('');
    setAttempt(value => value + 1);
  }

  async function save(event: FormEvent<HTMLFormElement>, item: CompanyModule) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const options = { key: item.key, expected_id: item.latest_id };
    setSaving(true);
    setError(undefined);
    setSaved('');
    try {
      const updated = await moduleSwitchesApi.update(companyId, item.on
        ? { ...options, on: false, reason: String(form.get('reason') ?? '').trim() }
        : {
          ...options, on: true,
          checks: Object.fromEntries(Object.keys(item.required_checks).map(key => [key, String(form.get(key) ?? '').trim()])),
          catch_up_from: String(form.get('catch_up_from') ?? '') || null,
        });
      setStatus(updated);
      setEditing(undefined);
      setSaved(`${item.label} turned ${item.on ? 'off' : 'on'}.`);
    } catch (problem) {
      setError({
        message: problem instanceof Error ? problem.message : 'The module could not be updated.',
        conflict: problem instanceof ApiError && problem.status === 409,
      });
    } finally {
      setSaving(false);
    }
  }

  return (
    <Card>
      <CardHeader><CardTitle>Modules</CardTitle></CardHeader>
      <CardContent className="space-y-3">
        {loadError && <div className="space-y-2">
          <Alert tone="error" role="alert">{loadError}</Alert>
          <Button type="button" variant="outline" onClick={reload}>Retry loading modules</Button>
        </div>}
        {!status && !loadError && <p role="status" className="text-sm text-neutral-600">Loading modules…</p>}
        {status && <>
          {status.practice_copy
            ? <p className="text-sm text-neutral-600">Modules are off in practice copies.</p>
            : <p className="text-sm text-neutral-600">{canManage && 'Changes take effect immediately. '}Times shown are Guam time.</p>}
          {saved && <Alert tone="success" role="status">{saved}</Alert>}
          <ul className="divide-y divide-neutral-200">
            {status.modules.map(item => {
              const latest = item.history[0];
              const open = canManage && editing === item.key;
              const needsCatchUpPreview = !item.on && item.key === 'hr.checklists' && Boolean(catchUpFrom);
              const blocker = item.activation_blocker || (!item.parent_on && `Turn on ${item.parent_label} first.`);
              const children = status.modules.filter(child => child.on && child.parent_label === item.label);
              return <li key={item.key} className="min-w-0 space-y-2 py-3">
                <div className="flex flex-wrap items-start justify-between gap-3">
                  <div className="min-w-0 space-y-1">
                    <div className="flex flex-wrap items-center gap-2">
                      <h3 className="font-medium">{item.label}</h3>
                      <Badge variant={item.on ? 'success' : 'outline'}>{item.on ? 'On' : 'Off'}</Badge>
                    </div>
                    {latest && <p className="break-words text-sm text-neutral-600">
                      Turned {latest.on ? 'on' : 'off'} {displayTime(latest.at)}{latest.by && ` by ${latest.by}`}
                    </p>}
                    {item.parent_label && <p className="text-sm text-neutral-600">Requires {item.parent_label}</p>}
                    {item.missed_notifications > 0 && <p className="text-sm text-neutral-600">
                      Missed while on · {item.missed_notifications} skipped {item.missed_notifications === 1 ? 'notification' : 'notifications'}
                    </p>}
                    {!!item.missed_task_sources && <p className="text-sm text-neutral-600">
                      Missed while on · {item.missed_task_sources} unseeded checklist sources
                    </p>}
                    {!status.practice_copy && !item.on && blocker && <p className="text-sm text-neutral-600">{blocker}</p>}
                    {!status.practice_copy && item.key === 'hr.policies' && (
                      <p className="text-sm">
                        <a href={`/companies/${companyId}/policies`} className="font-medium text-primary-700 underline">
                          {item.on || item.history.length > 0 ? 'Open policies & compliance report' : 'Set up policies (not active yet)'}
                        </a>
                      </p>
                    )}
                    {!status.practice_copy && item.key === 'hr.credentials' && (
                      <p className="text-sm">
                        <a href={`/companies/${companyId}/credentials`} className="font-medium text-primary-700 underline">
                          {item.on || item.history.length > 0 ? 'Open credential types & overview' : 'Set up credential types (not active yet)'}
                        </a>
                      </p>
                    )}
                  </div>
                  {canManage && !status.practice_copy && (item.on || !blocker) && <Button type="button" variant="outline"
                    aria-label={`Turn ${item.on ? 'off' : 'on'} ${item.label}`} aria-expanded={open} disabled={saving}
                    onClick={() => { setEditing(open ? undefined : item.key); setError(undefined); setSaved(''); setCatchUpFrom(''); setCatchUp(undefined); }}>
                    Turn {item.on ? 'off' : 'on'}
                  </Button>}
                </div>
                {open && <form className="max-w-xl space-y-3 rounded-lg border border-neutral-200 p-3"
                  aria-label={`Turn ${item.on ? 'off' : 'on'} ${item.label}`} onSubmit={event => void save(event, item)}>
                  <fieldset disabled={saving} className="space-y-3">
                    {item.on ? <>
                      <p className="text-sm text-neutral-700">
                        Turning this off stops new messages at once. A message that was already being sent (at most one per person) may still arrive.
                      </p>
                      {children.length > 0 && <p className="text-sm text-neutral-700">
                        Also turns off {children.map(child => child.label).join(', ')}.
                      </p>}
                      <Input name="reason" label="Reason for turning off" required maxLength={500} />
                    </> : <>
                      {Object.entries(item.required_checks).map(([key, label]) =>
                        <Input key={key} name={key} label={label} required maxLength={500} />)}
                      {item.key === 'hr.credentials' && (
                        <p className="text-sm text-neutral-700">
                          Turning Credentials on activates employee credential tracking and expiry reminders using the configured active credential types.
                        </p>
                      )}
                      {item.key === 'hr.checklists' && <Input type="date" name="catch_up_from" label="Catch-up from (optional)"
                        min={formatISO(subDays(parseISO(status.guam_today), 60), { representation: 'date' })}
                        max={status.guam_today} value={catchUpFrom} onChange={event => { setCatchUp(undefined); setCatchUpFrom(event.target.value); }} helperText="Choose a date within the last 60 Guam days." />}
                    </>}
                    {needsCatchUpPreview && <p role="status" className="text-sm text-neutral-700">
                      {!catchUp || catchUp.date !== catchUpFrom ? 'Checking how many checklists to add…'
                        : catchUp.sources === undefined ? 'The preview could not be loaded. Re-enter the date to retry.'
                          : `Adds checklists for ${catchUp.employees} employees across ${catchUp.sources} hires or status changes, including eligible events while the switch was off.`}
                    </p>}
                    {error && <Alert tone="error" role="alert">{error.message}</Alert>}
                    {error?.conflict
                      ? <Button type="button" variant="outline" onClick={reload}>Reload modules</Button>
                      : <Button type="submit" disabled={needsCatchUpPreview && (catchUp?.date !== catchUpFrom || catchUp.sources === undefined)}>{saving ? 'Saving…' : `Confirm turn ${item.on ? 'off' : 'on'}`}</Button>}
                  </fieldset>
                </form>}
                {item.history.length > 0 && <details className="text-sm text-neutral-700">
                  <summary className="min-h-9 cursor-pointer py-2 font-medium">Change history</summary>
                  <ol className="space-y-2 pl-4">
                    {item.history.map(change => <li key={`${change.id}-${change.on}`} className="break-words">
                      <strong>{change.on ? 'On' : 'Off'}</strong> · {displayTime(change.at)}{change.by && ` · ${change.by}`}
                      {change.reason && <p>{change.reason}</p>}
                      {change.catch_up_from && <p>Catch-up from {formatDate(change.catch_up_from)}</p>}
                      {change.checks?.map(check => <p key={check.key}>{check.label} · {check.result}</p>)}
                    </li>)}
                  </ol>
                </details>}
              </li>;
            })}
          </ul>
        </>}
      </CardContent>
    </Card>
  );
}
