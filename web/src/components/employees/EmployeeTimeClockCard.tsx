import { useCallback, useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { useFeedback } from '@/components/ui/action-feedback';
import { timekeepingKiosksApi, type AdminKioskCredential, type KioskIdentificationMode, type KioskPinMode } from '@/services/timekeeping-kiosks';
import { timekeepingAssignmentsApi, type TimekeepingSite, type TimekeepingWorkerAssignment } from '@/services/timekeeping-assignments';
import { moduleSwitchesApi } from '@/services/module-switches';
import { apiErrorCode, staffPinProblemText, suggestWorkerCode } from '@/pages/timekeeping-kiosks/kiosk-admin';
import { useStaffPinCheck } from '@/pages/timekeeping-kiosks/useStaffPinCheck';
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
  const [workerCode, setWorkerCode] = useState('');
  const [pin, setPin] = useState('');
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [saveError, setSaveError] = useState<string | null>(null);
  const [issuedPin, setIssuedPin] = useState<{ pin: string; workerCode: string | null } | null>(null);
  const [moduleOn, setModuleOn] = useState<boolean | null>(null);
  const [reloadSeq, setReloadSeq] = useState(0);
  const { notify } = useFeedback();
  const pinCheck = useStaffPinCheck(mode === 'pin_only' && pinChoice === 'custom' ? String(employee.id) : null, pin, 6);

  const load = useCallback(async (isLive: () => boolean): Promise<void> => {
    setLoading(true);
    setLoadError(null);
    try {
      const switches = await moduleSwitchesApi.get(employee.company_id);
      if (!isLive()) return;
      const active = switches.modules.some((item) => item.key === 'timekeeping.phone_clock' && item.on);
      setModuleOn(active);
      if (!active) return;
      const [kiosks, assignments] = await Promise.all([
        timekeepingKiosksApi.getWorkspace(),
        timekeepingAssignmentsApi.getWorkspace(),
      ]);
      if (!isLive()) return;
      const worker = kiosks.workers.find((row) => Number(row.employee_id) === employee.id);
      const assignmentRow = assignments.workers.find((row) => row.employee_id === employee.id);
      const current = assignmentRow?.assignment ?? null;
      const activeSites = assignments.sites.filter((site) => site.status === 'active');
      const nextMode = kiosks.settings?.identification_mode ?? 'pin_only';
      const nextCredential = worker?.credential ?? null;
      setMode(nextMode);
      setCredential(nextCredential);
      setAssignment(current);
      setSites(activeSites);
      setSiteNames(current?.sites.map((site) => site.name) ?? []);
      setSiteId(String(current?.sites.find((site) => site.is_primary)?.id ?? current?.sites[0]?.id ?? (activeSites.length === 1 ? activeSites[0].id : '')));
      setWorkerCode(nextCredential?.worker_code ?? suggestWorkerCode(kiosks.workers));
      if (nextMode !== 'pin_only') {
        setPinChoice((currentChoice) => (currentChoice === 'generate' ? 'worker_self_set' : currentChoice));
      }
    } catch (failure: unknown) {
      if (isLive()) {
        setLoadError(failure instanceof Error ? failure.message : 'Time clock details could not be loaded.');
      }
    } finally {
      if (isLive()) setLoading(false);
    }
  }, [employee.company_id, employee.id]);

  useEffect(() => {
    if (!enabled || employee.status !== 'active') return;
    let live = true;
    void load(() => live);
    return () => { live = false; };
  }, [enabled, employee.status, load, reloadSeq]);

  if (!enabled || employee.status !== 'active' || moduleOn === false) return null;
  if (moduleOn === null && !loadError) return null;

  const pinOnly = mode === 'pin_only';

  const workerName = [employee.first_name, employee.last_name].filter(Boolean).join(' ');

  const savePin = async (): Promise<void> => {
    if (saving) return;
    setSaving(true);
    setSaveError(null);
    setIssuedPin(null);
    try {
      if (!pinOnly && pinChoice === 'custom') {
        const cleanCode = workerCode.trim().toUpperCase();
        const result = await timekeepingKiosksApi.configureWorkerCredential(String(employee.id), {
          worker_code: cleanCode,
          pin,
        });
        setCredential(result.credential);
        setWorkerCode(result.credential.worker_code);
        setIssuedPin({ pin, workerCode: result.credential.worker_code });
        notify({ tone: 'success', message: `PIN saved for ${workerName}.` });
      } else {
        const result = await timekeepingKiosksApi.assignWorkerPin(String(employee.id), {
          mode: pinChoice,
          ...(pinChoice === 'custom' ? { pin } : {}),
        });
        setCredential(result.credential);
        setWorkerCode(result.credential.worker_code);
        if (result.pin) {
          setIssuedPin({ pin: result.pin, workerCode: pinOnly ? null : result.credential.worker_code });
        }
        notify({
          tone: 'success',
          message: pinChoice === 'worker_self_set' ? `${workerName} can now set their PIN in the employee app.` : `PIN saved for ${workerName}.`,
        });
      }
      setPin('');
    } catch (failure) {
      const code = apiErrorCode(failure);
      // A typed PIN the server refused shows its reason under the PIN, and Save stays off until it changes.
      const pinProblem = pinOnly && pinChoice === 'custom' ? staffPinProblemText(code) : null;
      if (pinProblem) pinCheck.refuse(String(employee.id), pin, pinProblem);
      else setSaveError(
        code === 'employee_portal_required'
          ? 'This worker needs an active employee portal account before they can set their own PIN. Generate or type a PIN instead.'
          : failure instanceof Error ? failure.message : 'Could not save the time clock PIN.',
      );
    } finally {
      setSaving(false);
    }
  };

  const saveSite = async (): Promise<void> => {
    if (!siteId || saving) return;
    setSaving(true);
    setSaveError(null);
    try {
      // Reload fresh assignment data right before saving so site updates never clobber concurrent schedule/group edits or send archived IDs.
      const fresh = await timekeepingAssignmentsApi.getWorkspace();
      const freshRow = fresh.workers.find((row) => row.employee_id === employee.id);
      const latest = freshRow?.assignment ?? assignment;
      const activeSiteIds = new Set(fresh.sites.filter((site) => site.status === 'active').map((site) => site.id));
      const activeCategoryIds = new Set(fresh.work_categories.filter((cat) => cat.status === 'active').map((cat) => cat.id));
      const retainedSiteIds = (latest?.sites ?? []).map((site) => site.id).filter((id) => activeSiteIds.has(id));
      const retainedCategoryIds = (latest?.work_categories ?? []).map((category) => category.id).filter((id) => activeCategoryIds.has(id));
      const selectedSiteId = Number(siteId);
      const saved = await timekeepingAssignmentsApi.assignWorker(employee.id, {
        schedule_id: latest?.schedule?.id ?? null,
        review_group_id: latest?.review_group?.id ?? null,
        site_ids: [...new Set([...retainedSiteIds, selectedSiteId])],
        primary_site_id: selectedSiteId,
        work_category_ids: retainedCategoryIds,
      });
      setAssignment(saved.assignment);
      setSites(fresh.sites.filter((site) => site.status === 'active'));
      setSiteNames(saved.assignment.sites.map((site) => site.name));
    } catch (failure) {
      setSaveError(failure instanceof Error ? failure.message : 'Could not update this worker’s site.');
    } finally {
      setSaving(false);
    }
  };

  const disableCredential = async (): Promise<void> => {
    if (!credential || saving) return;
    setSaving(true);
    setSaveError(null);
    try {
      await timekeepingKiosksApi.disableWorkerCredential(String(employee.id));
      setCredential({ ...credential, status: 'disabled' });
    } catch (failure) {
      setSaveError(failure instanceof Error ? failure.message : 'Could not disable this time clock credential.');
    } finally {
      setSaving(false);
    }
  };

  const unlockCredential = async (): Promise<void> => {
    if (!credential || saving) return;
    setSaving(true);
    setSaveError(null);
    try {
      await timekeepingKiosksApi.unlockWorkerCredential(String(employee.id));
      setCredential({ ...credential, locked_until: null });
    } catch (failure) {
      setSaveError(failure instanceof Error ? failure.message : 'Could not unlock this time clock credential.');
    } finally {
      setSaving(false);
    }
  };

  const credentialStatus = !credential
    ? 'Needs a PIN'
    : credential.status === 'disabled'
      ? 'Disabled'
      : credential.pin_self_set_pending
        ? 'Waiting for worker to set PIN'
        : credential.pin_assigned === false
          ? 'Needs a PIN'
          : 'Set up';

  const pinChoices: Array<[KioskPinMode, string]> = pinOnly
    ? [
        ['worker_self_set', 'Let them set it in the app'],
        ['custom', "I'll type one"],
        ['generate', 'Generate one'],
      ]
    : [
        ['worker_self_set', 'Let them set it in the app'],
        ['custom', "I'll type one"],
      ];

  const customPinInvalid = pinOnly
    ? pin.length !== 6 || pinCheck.check.state === 'checking' || pinCheck.check.state === 'problem'
    : (pin.length < 4 || pin.length > 8 || workerCode.trim() === '');

  return (
    <Card>
      <CardHeader>
        <CardTitle>Time clock</CardTitle>
        <CardDescription>How does this person clock in?</CardDescription>
      </CardHeader>
      <CardContent className="space-y-4">
        {loading ? (
          <p role="status" className="text-sm text-neutral-600">Loading time clock setup…</p>
        ) : loadError ? (
          <div className="space-y-2">
            <p role="alert" className="text-sm text-red-700">{loadError}</p>
            <Button type="button" variant="outline" onClick={() => setReloadSeq((seq) => seq + 1)}>
              Try again
            </Button>
          </div>
        ) : (
          <>
            <div className="flex flex-wrap items-center gap-2 text-sm">
              <span className="font-medium">Shared time clock:</span>
              {credentialStatus === 'Waiting for worker to set PIN'
                ? <span className="rounded-full bg-amber-100 px-2 py-2 text-xs font-medium text-amber-900">Waiting for worker to set PIN</span>
                : <span>{credentialStatus}</span>}
              {!pinOnly && credential?.worker_code && (
                <span className="text-neutral-700">· Worker number <span className="font-mono font-semibold">{credential.worker_code}</span></span>
              )}
            </div>
            <div className="space-y-2">
              <p className="text-sm text-neutral-700">Site: {siteNames.length ? siteNames.join(', ') : 'Not assigned'}</p>
              {canEdit && sites.length > 0 && (
                <div className="flex flex-wrap items-end gap-2">
                  <div className="min-w-48 flex-1">
                    <label htmlFor={`employee-clock-site-${employee.id}`} className="text-sm font-medium">Assign site</label>
                    <select
                      id={`employee-clock-site-${employee.id}`}
                      value={siteId}
                      onChange={(event) => setSiteId(event.target.value)}
                      className="mt-1 w-full rounded-md border px-4 py-2 text-sm"
                    >
                      <option value="">Choose a site</option>
                      {sites.map((site) => <option key={site.id} value={site.id}>{site.name}</option>)}
                    </select>
                  </div>
                  <Button type="button" variant="outline" disabled={!siteId || saving} onClick={() => { void saveSite(); }}>
                    {saving ? 'Saving…' : siteNames.length ? 'Change site' : 'Assign site'}
                  </Button>
                </div>
              )}
              {sites.length === 1 && siteId && siteNames.length === 0 && (
                <p className="text-xs text-neutral-600">The only active site is selected for this worker.</p>
              )}
            </div>
            <div className="flex flex-wrap gap-4 text-sm">
              <Link className="text-primary-700 underline" to="/timekeeping-assignments">Timekeeping assignments</Link>
              <Link className="text-primary-700 underline" to="/timekeeping-kiosks?tab=workers">Time clocks</Link>
            </div>
            {canEdit && (
              <>
                <fieldset className="space-y-2" disabled={saving}>
                  <legend className="text-sm font-medium">PIN choice</legend>
                  {pinChoices.map(([value, label]) => (
                    <label key={value} className="flex min-h-11 items-center gap-2 rounded-lg border p-4 text-sm">
                      <input
                        type="radio"
                        name={`pin-mode-${employee.id}`}
                        checked={pinChoice === value}
                        onChange={() => { setPinChoice(value); setSaveError(null); }}
                      />
                      {label}
                    </label>
                  ))}
                </fieldset>
                {pinChoice === 'custom' && !pinOnly && (
                  <div>
                    <label htmlFor={`employee-worker-code-${employee.id}`} className="text-sm font-medium">Worker number</label>
                    <input
                      id={`employee-worker-code-${employee.id}`}
                      type="text"
                      value={workerCode}
                      onChange={(event) => { setWorkerCode(event.target.value); setSaveError(null); }}
                      className="mt-1 w-full rounded-md border px-4 py-2 font-mono text-sm uppercase"
                    />
                  </div>
                )}
                {pinChoice === 'custom' && (
                  <div>
                    <label htmlFor={`employee-pin-${employee.id}`} className="text-sm font-medium">
                      {pinOnly ? '6-digit PIN' : 'PIN (4–8 digits)'}
                    </label>
                    <input
                      id={`employee-pin-${employee.id}`}
                      inputMode="numeric"
                      maxLength={pinOnly ? 6 : 8}
                      value={pin}
                      onChange={(event) => { setPin(event.target.value.replace(/\D/g, '').slice(0, pinOnly ? 6 : 8)); setSaveError(null); }}
                      readOnly={saving}
                      autoComplete="off"
                      aria-describedby={pinOnly ? `employee-pin-status-${employee.id}` : undefined}
                      aria-invalid={pinCheck.check.state === 'problem' || undefined}
                      className="mt-1 w-full rounded-md border px-4 py-2 font-mono"
                    />
                    {pinOnly && (
                      <p
                        id={`employee-pin-status-${employee.id}`}
                        role="status"
                        aria-live="polite"
                        className={`mt-1 min-h-10 text-xs ${pinCheck.check.state === 'problem' ? 'text-red-700' : 'text-neutral-600'}`}
                      >
                        {pinCheck.check.state === 'problem' ? pinCheck.check.message : pinCheck.check.state === 'checking' ? 'Checking that PIN…' : ''}
                      </p>
                    )}
                  </div>
                )}
                {saveError && <p role="alert" className="text-sm text-red-700">{saveError}</p>}
                <Button type="button" disabled={saving || (pinChoice === 'custom' && customPinInvalid)} onClick={() => { void savePin(); }}>
                  {saving ? 'Saving…' : pinChoice === 'worker_self_set' ? 'Ask worker to set PIN' : pinChoice === 'custom' ? 'Save PIN' : 'Generate PIN'}
                </Button>
                {issuedPin && (
                  <div className="rounded-lg border-2 border-emerald-700 bg-emerald-50 p-4">
                    <p className="font-semibold">Shown once — hand this PIN to {employee.first_name} now.</p>
                    {issuedPin.workerCode && (
                      <p className="mt-2 text-sm text-neutral-800">
                        Worker number <span className="font-mono font-semibold">{issuedPin.workerCode}</span>
                      </p>
                    )}
                    <p className="my-2 font-mono text-2xl font-bold tracking-widest">{issuedPin.pin}</p>
                    <div className="flex flex-wrap gap-2">
                      <Button type="button" variant="outline" onClick={() => { void navigator.clipboard?.writeText(issuedPin.pin); }}>Copy PIN</Button>
                      <Button type="button" variant="ghost" onClick={() => setIssuedPin(null)}>Done — I saved it</Button>
                    </div>
                  </div>
                )}
                {credential?.status === 'active' && (
                  <div className="flex flex-wrap gap-2">
                    <Button type="button" variant="outline" disabled={saving} onClick={() => { void disableCredential(); }}>Disable</Button>
                    {credential.locked_until && (
                      <Button type="button" variant="outline" disabled={saving} onClick={() => { void unlockCredential(); }}>Unlock</Button>
                    )}
                  </div>
                )}
              </>
            )}
          </>
        )}
      </CardContent>
    </Card>
  );
}
