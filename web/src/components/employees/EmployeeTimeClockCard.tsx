import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { timekeepingKiosksApi, type AdminKioskCredential, type KioskIdentificationMode, type KioskPinMode } from '@/services/timekeeping-kiosks';
import { ApiError as HttpApiError } from '@/services/api';
import { timekeepingAssignmentsApi, type TimekeepingSite, type TimekeepingWorkerAssignment } from '@/services/timekeeping-assignments';
import { moduleSwitchesApi } from '@/services/module-switches';
import type { Employee } from '@/types';

interface Props { employee: Employee; enabled: boolean; canEdit: boolean }

/** Employee-specific shared clock setup. It mounts no API calls unless the company grants clock access. */
export function EmployeeTimeClockCard({ employee, enabled, canEdit }: Props): ReactElement | null {
  const [mode, setMode] = useState<KioskIdentificationMode>('pin_only');
  const [credential, setCredential] = useState<AdminKioskCredential | null>(null);
  const [siteNames, setSiteNames] = useState<string[]>([]);
  const [sites, setSites] = useState<TimekeepingSite[]>([]);
  const [assignment, setAssignment] = useState<TimekeepingWorkerAssignment | null>(null);
  const [siteId, setSiteId] = useState('');
  const [pinChoice, setPinChoice] = useState<KioskPinMode>('worker_self_set');
  const [pin, setPin] = useState('');
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [issuedPin, setIssuedPin] = useState<string | null>(null);
  const [moduleOn, setModuleOn] = useState<boolean | null>(null);

  useEffect(() => {
    if (!enabled || employee.status !== 'active') return;
    let live = true;
    setLoading(true);
    setModuleOn(null);
    moduleSwitchesApi.get(employee.company_id).then(async (switches) => {
      if (!live) return;
      const active = switches.modules.some((item) => item.key === 'timekeeping.phone_clock' && item.on);
      setModuleOn(active);
      if (!active) return;
      const [kiosks, assignments] = await Promise.all([timekeepingKiosksApi.getWorkspace(), timekeepingAssignmentsApi.getWorkspace()]);
        if (!live) return;
        const worker = kiosks.workers.find((row) => Number(row.employee_id) === employee.id);
        const assignmentRow = assignments.workers.find((row) => row.employee_id === employee.id);
        const current = assignmentRow?.assignment ?? null;
        const activeSites = assignments.sites.filter((site) => site.status === 'active');
        setMode(kiosks.settings?.identification_mode ?? 'pin_only');
        setCredential(worker?.credential ?? null);
        setAssignment(current);
        setSites(activeSites);
        setSiteNames(current?.sites.map((site) => site.name) ?? []);
        setSiteId(String(current?.sites.find((site) => site.is_primary)?.id ?? current?.sites[0]?.id ?? (activeSites.length === 1 ? activeSites[0].id : '')));
      })
      .catch((failure: unknown) => { if (live) { setModuleOn(false); setError(failure instanceof Error ? failure.message : 'Time clock details could not be loaded.'); } })
      .finally(() => { if (live) setLoading(false); });
    return () => { live = false; };
  }, [enabled, employee.company_id, employee.id, employee.status]);

  if (!enabled || employee.status !== 'active' || moduleOn !== true) return null;
  const savePin = async (): Promise<void> => {
    setSaving(true); setError(null); setIssuedPin(null);
    try {
      const result = await timekeepingKiosksApi.assignWorkerPin(String(employee.id), { mode: pinChoice, ...(pinChoice === 'custom' ? { pin } : {}) });
      setCredential(result.credential);
      setIssuedPin(result.pin);
      setPin('');
    } catch (failure) {
      const code = failure instanceof HttpApiError && failure.data && typeof failure.data === 'object' ? (failure.data as Record<string, unknown>).code : null;
      setError(code === 'pin_unavailable' ? "That PIN can't be used — try another." : code === 'employee_portal_required' ? 'This worker needs an active employee portal account before they can set their own PIN. Generate or type a PIN instead.' : failure instanceof Error ? failure.message : 'Could not save the time clock PIN.');
    } finally { setSaving(false); }
  };
  const saveSite = async (): Promise<void> => {
    if (!siteId || saving) return;
    setSaving(true); setError(null);
    try {
      const saved = await timekeepingAssignmentsApi.assignWorker(employee.id, {
        schedule_id: assignment?.schedule?.id ?? null,
        review_group_id: assignment?.review_group?.id ?? null,
        site_ids: [...new Set([...(assignment?.sites.map((site) => site.id) ?? []), Number(siteId)])],
        primary_site_id: Number(siteId),
        work_category_ids: assignment?.work_categories.map((category) => category.id) ?? [],
      });
      setAssignment(saved.assignment);
      setSiteNames(saved.assignment.sites.map((site) => site.name));
    } catch (failure) { setError(failure instanceof Error ? failure.message : 'Could not update this worker’s site.'); }
    finally { setSaving(false); }
  };
  const disableCredential = async (): Promise<void> => {
    if (!credential || saving) return;
    setSaving(true); setError(null);
    try {
      await timekeepingKiosksApi.disableWorkerCredential(String(employee.id));
      setCredential({ ...credential, status: 'disabled' });
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : 'Could not disable this time clock credential.');
    } finally { setSaving(false); }
  };
  const unlockCredential = async (): Promise<void> => {
    if (!credential || saving) return;
    setSaving(true); setError(null);
    try {
      await timekeepingKiosksApi.unlockWorkerCredential(String(employee.id));
      setCredential({ ...credential, locked_until: null });
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : 'Could not unlock this time clock credential.');
    } finally { setSaving(false); }
  };
  const credentialStatus = !credential ? 'Needs a PIN' : credential.status === 'disabled' ? 'Disabled' : credential.pin_self_set_pending ? 'Waiting for worker to set PIN' : credential.pin_assigned === false ? 'Needs a PIN' : 'Set up';
  const customPinInvalid = mode === 'pin_only' ? pin.length !== 6 : (pin.length < 4 || pin.length > 8);

  return (
    <Card>
      <CardHeader><CardTitle>Time clock</CardTitle><CardDescription>How does this person clock in?</CardDescription></CardHeader>
      <CardContent className="space-y-4">
        {loading ? <p role="status" className="text-sm text-neutral-600">Loading time clock setup…</p> : error && !credential ? <p role="alert" className="text-sm text-red-700">{error}</p> : (
          <>
            <div className="flex flex-wrap items-center gap-2 text-sm">
              <span className="font-medium">Shared time clock:</span>
              {credentialStatus === 'Waiting for worker to set PIN'
                ? <span className="rounded-full bg-amber-100 px-2 py-1 text-xs font-medium text-amber-900">Waiting for worker to set PIN</span>
                : <span>{credentialStatus}</span>}
            </div>
            <div className="space-y-2">
              <p className="text-sm text-neutral-700">Site: {siteNames.length ? siteNames.join(', ') : 'Not assigned'}</p>
              {canEdit && sites.length > 0 && <div className="flex flex-wrap items-end gap-2"><div className="min-w-48 flex-1"><label htmlFor={`employee-clock-site-${employee.id}`} className="text-sm font-medium">Assign site</label><select id={`employee-clock-site-${employee.id}`} value={siteId} onChange={(event) => setSiteId(event.target.value)} className="mt-1 w-full rounded-md border px-3 py-2 text-sm"><option value="">Choose a site</option>{sites.map((site) => <option key={site.id} value={site.id}>{site.name}</option>)}</select></div><Button type="button" variant="outline" disabled={!siteId || saving} onClick={() => { void saveSite(); }}>{saving ? 'Saving…' : siteNames.length ? 'Change site' : 'Assign site'}</Button></div>}
              {sites.length === 1 && siteId && siteNames.length === 0 && <p className="text-xs text-neutral-600">The only active site is selected for this worker.</p>}
            </div>
            <div className="flex flex-wrap gap-3 text-sm"><Link className="text-primary-700 underline" to="/timekeeping-assignments">Timekeeping assignments</Link><Link className="text-primary-700 underline" to="/timekeeping-kiosks?tab=workers">Time clocks</Link></div>
            {canEdit && <>
              <fieldset className="space-y-2"><legend className="text-sm font-medium">PIN choice</legend>{([
                ['worker_self_set', 'Let them set it in the app'], ['custom', "I'll type one"], ['generate', 'Generate one'],
              ] as Array<[KioskPinMode, string]>).map(([value, label]) => <label key={value} className="flex min-h-11 items-center gap-2 rounded-lg border p-3 text-sm"><input type="radio" name={`pin-mode-${employee.id}`} checked={pinChoice === value} onChange={() => setPinChoice(value)} />{label}</label>)}</fieldset>
              {pinChoice === 'custom' && <div><label htmlFor={`employee-pin-${employee.id}`} className="text-sm font-medium">{mode === 'pin_only' ? '6-digit PIN' : 'PIN (4–8 digits)'}</label><input id={`employee-pin-${employee.id}`} inputMode="numeric" maxLength={mode === 'pin_only' ? 6 : 8} value={pin} onChange={(event) => setPin(event.target.value.replace(/\D/g, '').slice(0, mode === 'pin_only' ? 6 : 8))} className="mt-1 w-full rounded-md border px-3 py-2 font-mono" /></div>}
              {error && <p role="alert" className="text-sm text-red-700">{error}</p>}
              <Button type="button" disabled={saving || (pinChoice === 'custom' && customPinInvalid)} onClick={() => { void savePin(); }}>{saving ? 'Saving…' : pinChoice === 'worker_self_set' ? 'Ask worker to set PIN' : pinChoice === 'custom' ? 'Save PIN' : 'Generate PIN'}</Button>
              {issuedPin && <div className="rounded-lg border-2 border-emerald-700 bg-emerald-50 p-4"><p className="font-semibold">Shown once — hand this PIN to {employee.first_name} now.</p><p className="my-2 font-mono text-2xl font-bold tracking-widest">{issuedPin}</p><div className="flex flex-wrap gap-2"><Button type="button" variant="outline" onClick={() => { void navigator.clipboard?.writeText(issuedPin); }}>Copy PIN</Button><Button type="button" variant="ghost" onClick={() => setIssuedPin(null)}>Done — I saved it</Button></div></div>}
              {credential?.status === 'active' && <div className="flex flex-wrap gap-2"><Button type="button" variant="outline" disabled={saving} onClick={() => { void disableCredential(); }}>Disable</Button>{credential.locked_until && <Button type="button" variant="outline" disabled={saving} onClick={() => { void unlockCredential(); }}>Unlock</Button>}</div>}
            </>}
          </>
        )}
      </CardContent>
    </Card>
  );
}
