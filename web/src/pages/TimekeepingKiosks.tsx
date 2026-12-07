import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { KioskPinHelpPanel } from '@/components/timekeeping/KioskPinHelpPanel';
import { staffKioskPinHelpApi } from '@/services/timekeeping-kiosk-pins';
import {
  timekeepingKiosksApi,
  type AdminKioskDevice,
  type CreateKioskDeviceResponse,
  type TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';

function deviceStatusLabel(device: AdminKioskDevice): string {
  if (device.status === 'revoked') return 'Revoked';
  if (device.re_pair_required) return 'Re-pair required';
  if (device.status === 'paired') return device.expired ? 'Expired' : 'Paired';
  return device.pairing_expired ? 'Pairing expired' : 'Pending pairing';
}

export default function TimekeepingKiosks() {
  const [workspace, setWorkspace] = useState<TimekeepingKiosksWorkspace | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const [selectedSiteId, setSelectedSiteId] = useState('');
  const [deviceName, setDeviceName] = useState('');
  const [creating, setCreating] = useState(false);
  const [issuedPairing, setIssuedPairing] = useState<CreateKioskDeviceResponse | null>(null);

  const [revokingId, setRevokingId] = useState<string | null>(null);
  const [editingWorkerId, setEditingWorkerId] = useState<string | null>(null);
  const [workerCode, setWorkerCode] = useState('');
  const [workerPin, setWorkerPin] = useState('');
  const [savingWorker, setSavingWorker] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  // Bumped when worker PINs change here, so the PIN help panel below reloads.
  const [pinHelpRefresh, setPinHelpRefresh] = useState(0);

  // Only the latest load may update the page, so an older response cannot
  // replace data refreshed after a revoke or save.
  const loadSeqRef = useRef(0);
  const loadWorkspace = useCallback(async () => {
    const seq = ++loadSeqRef.current;
    setLoading(true);
    setError(null);
    try {
      const data = await timekeepingKiosksApi.getWorkspace();
      if (seq !== loadSeqRef.current) return;
      setWorkspace(data);
      const firstActiveSite = data.sites.find((s) => s.status === 'active');
      if (firstActiveSite) {
        setSelectedSiteId((current) => current || firstActiveSite.id);
      }
    } catch (err) {
      if (seq !== loadSeqRef.current) return;
      setError(err instanceof Error ? err.message : 'Unable to load site kiosks.');
    } finally {
      if (seq === loadSeqRef.current) setLoading(false);
    }
  }, []);

  useEffect(() => {
    void loadWorkspace();
  }, [loadWorkspace]);

  async function handleCreateDevice(event: FormEvent) {
    event.preventDefault();
    if (!selectedSiteId || !deviceName.trim()) return;
    setCreating(true);
    setError(null);
    setNotice(null);
    try {
      const res = await timekeepingKiosksApi.createDevice({
        site_id: selectedSiteId,
        name: deviceName.trim(),
      });
      setIssuedPairing(res);
      setDeviceName('');
      await loadWorkspace();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to create kiosk pairing code.');
    } finally {
      setCreating(false);
    }
  }

  async function handleRevokeDevice(device: AdminKioskDevice) {
    setRevokingId(device.id);
    setError(null);
    setNotice(null);
    try {
      await timekeepingKiosksApi.revokeDevice(
        device.id,
        device.re_pair_required ? 'Old pairing removed; re-pair required' : 'Revoked by site operator',
      );
      // A newer pairing issued while this revoke ran stays on screen.
      setIssuedPairing((current) => (current?.device.id === device.id ? null : current));
      setNotice(device.re_pair_required ? `Removed old pairing for "${device.name}".` : `Revoked kiosk "${device.name}".`);
      await loadWorkspace();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to revoke kiosk.');
    } finally {
      setRevokingId(null);
    }
  }

  async function handleSaveWorkerCredential(event: FormEvent) {
    event.preventDefault();
    if (!editingWorkerId) return;
    setSavingWorker(true);
    setError(null);
    setNotice(null);
    try {
      await timekeepingKiosksApi.configureWorkerCredential(editingWorkerId, {
        worker_code: workerCode.trim().toUpperCase(),
        pin: workerPin,
      });
      setNotice('Saved worker kiosk credential.');
      setPinHelpRefresh((count) => count + 1);
      setEditingWorkerId(null);
      setWorkerCode('');
      setWorkerPin('');
      await loadWorkspace();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to save worker kiosk credential.');
    } finally {
      setSavingWorker(false);
    }
  }

  async function handleDisableWorkerCredential(employeeId: string) {
    setError(null);
    setNotice(null);
    try {
      await timekeepingKiosksApi.disableWorkerCredential(employeeId);
      setNotice('Disabled worker kiosk credential.');
      setPinHelpRefresh((count) => count + 1);
      await loadWorkspace();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Unable to disable worker kiosk credential.');
    }
  }

  if (loading && !workspace) {
    return (
      <div className="p-6">
        <p role="status" className="text-sm text-slate-600">Loading site kiosks…</p>
      </div>
    );
  }

  const activeSites = workspace?.sites.filter((s) => s.status === 'active') ?? [];
  const moduleOpen = workspace?.module_open ?? false;

  return (
    <div className="mx-auto max-w-5xl space-y-6 p-6">
      <header>
        <h1 className="text-2xl font-bold text-slate-900">Site Kiosks</h1>
        <p className="mt-1 text-sm text-slate-600">
          Pair and revoke site-bound shared kiosks and configure worker kiosk PIN credentials for demo testing.
        </p>
      </header>

      {error && (
        <div role="alert" className="rounded-lg border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-800">
          {error}
        </div>
      )}

      {notice && (
        <div role="status" className="rounded-lg border border-emerald-200 bg-emerald-50 px-4 py-3 text-sm text-emerald-800">
          {notice}
        </div>
      )}

      {workspace && !moduleOpen && (
        <div role="status" className="rounded-lg border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-900">
          Phone clock is paused for this company. You can still revoke kiosks and disable worker PINs.
          Kiosks paired before the pause must be paired again after it reopens.
        </div>
      )}

      {issuedPairing && (
        <section
          aria-label="New kiosk pairing code"
          className="rounded-xl border border-amber-300 bg-amber-50 p-5"
        >
          <p className="text-sm font-semibold text-amber-900">
            One-time pairing code for {issuedPairing.device.name} ({issuedPairing.device.site_name})
          </p>
          <p className="mt-2 font-mono text-2xl font-bold tracking-widest text-slate-900">
            {issuedPairing.pairing_code}
          </p>
          <p className="mt-1 text-xs text-amber-800">
            Shown once. On the shared tablet, open /kiosk on this company’s Employee App site and enter the code before it expires.
          </p>
        </section>
      )}

      {workspace && <KioskPinHelpPanel helpApi={staffKioskPinHelpApi} audience="staff" refreshKey={pinHelpRefresh} />}

      <section className="rounded-xl border border-slate-200 bg-white p-5 shadow-sm">
        <h2 className="text-lg font-semibold text-slate-900">Pair a new kiosk</h2>
        {!moduleOpen ? (
          <p className="mt-2 text-sm text-slate-600">
            Turn phone clock back on to pair a new kiosk.
          </p>
        ) : activeSites.length === 0 ? (
          <p className="mt-2 text-sm text-slate-600">
            Create an active site in Schedules &amp; work choices before pairing a kiosk.
          </p>
        ) : (
          <form onSubmit={(e) => { void handleCreateDevice(e); }} className="mt-4 grid gap-4 sm:grid-cols-3">
            <div>
              <label htmlFor="kiosk-site-select" className="block text-sm font-medium text-slate-700">
                Site
              </label>
              <select
                id="kiosk-site-select"
                value={selectedSiteId}
                onChange={(e) => setSelectedSiteId(e.target.value)}
                className="mt-1 w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm"
              >
                {activeSites.map((site) => (
                  <option key={site.id} value={site.id}>
                    {site.name}
                  </option>
                ))}
              </select>
            </div>

            <div>
              <label htmlFor="kiosk-device-name" className="block text-sm font-medium text-slate-700">
                Kiosk name
              </label>
              <input
                id="kiosk-device-name"
                type="text"
                value={deviceName}
                onChange={(e) => setDeviceName(e.target.value)}
                placeholder="e.g. Front Desk Tablet"
                className="mt-1 w-full rounded-lg border border-slate-300 px-3 py-2 text-sm"
              />
            </div>

            <div className="flex items-end">
              <button
                type="submit"
                disabled={creating || !selectedSiteId || !deviceName.trim()}
                className="w-full rounded-lg bg-slate-900 px-4 py-2 text-sm font-semibold text-white disabled:opacity-50"
              >
                {creating ? 'Creating…' : 'Create pairing code'}
              </button>
            </div>
          </form>
        )}
      </section>

      <section className="rounded-xl border border-slate-200 bg-white p-5 shadow-sm">
        <h2 className="text-lg font-semibold text-slate-900">Paired and pending kiosks</h2>
        {!workspace || workspace.devices.length === 0 ? (
          <p className="mt-2 text-sm text-slate-600">No kiosks paired yet.</p>
        ) : (
          <div className="mt-4 divide-y divide-slate-100">
            {workspace.devices.map((device) => (
              <div key={device.id} className="flex flex-wrap items-center justify-between gap-3 py-3">
                <div>
                  <p className="font-medium text-slate-900">{device.name}</p>
                  <p className="text-xs text-slate-600">
                    Site: {device.site_name ?? 'Unknown'} · Status: {deviceStatusLabel(device)}
                  </p>
                  {device.re_pair_required && device.status !== 'revoked' && (
                    <p className="mt-1 text-xs text-amber-800">
                      This pairing was made before the phone clock was paused and no longer works. Remove it, then create a new pairing code for the tablet.
                    </p>
                  )}
                </div>
                {device.status !== 'revoked' && (
                  <button
                    type="button"
                    disabled={revokingId === device.id}
                    onClick={() => { void handleRevokeDevice(device); }}
                    className="rounded-lg border border-red-300 px-3 py-1.5 text-sm font-medium text-red-700 hover:bg-red-50 disabled:opacity-50"
                  >
                    {revokingId === device.id
                      ? 'Revoking…'
                      : device.re_pair_required ? 'Remove old pairing' : 'Revoke kiosk'}
                  </button>
                )}
              </div>
            ))}
          </div>
        )}
      </section>

      <section className="rounded-xl border border-slate-200 bg-white p-5 shadow-sm">
        <h2 className="text-lg font-semibold text-slate-900">Worker kiosk credentials</h2>
        <p className="mt-1 text-sm text-slate-600">
          Assign a worker code and PIN for demo kiosk clock-in. Workers must also be assigned to the kiosk&apos;s site.
        </p>

        {!workspace || workspace.workers.length === 0 ? (
          <p className="mt-3 text-sm text-slate-600">No workers found in this company.</p>
        ) : (
          <div className="mt-4 divide-y divide-slate-100">
            {workspace.workers.map((worker) => (
              <div key={worker.employee_id} className="py-3">
                <div className="flex flex-wrap items-center justify-between gap-3">
                  <div>
                    <p className="font-medium text-slate-900">{worker.full_name}</p>
                    <p className="text-xs text-slate-600">
                      Sites: {worker.assigned_sites.length > 0 ? worker.assigned_sites.map((s) => s.name).join(', ') : 'None assigned'}
                      {' · '}
                      Credential:{' '}
                      {worker.credential
                        ? `${worker.credential.worker_code} (${worker.credential.status})`
                        : 'Not configured'}
                    </p>
                  </div>
                  <div className="flex gap-2">
                    {moduleOpen && (
                      <button
                        type="button"
                        // Switching editors mid-save would let the save clear the other worker's input.
                        disabled={savingWorker}
                        onClick={() => {
                          setEditingWorkerId(worker.employee_id);
                          setWorkerCode(worker.credential?.worker_code ?? '');
                          setWorkerPin('');
                        }}
                        className="rounded-lg border border-slate-300 px-3 py-1.5 text-sm font-medium text-slate-700 disabled:opacity-50"
                      >
                        {worker.credential ? 'Update PIN' : 'Set PIN'}
                      </button>
                    )}
                    {worker.credential?.status === 'active' && (
                      <button
                        type="button"
                        onClick={() => { void handleDisableWorkerCredential(worker.employee_id); }}
                        className="rounded-lg border border-amber-300 px-3 py-1.5 text-sm font-medium text-amber-800"
                      >
                        Disable
                      </button>
                    )}
                  </div>
                </div>

                {moduleOpen && editingWorkerId === worker.employee_id && (
                  <form
                    onSubmit={(e) => { void handleSaveWorkerCredential(e); }}
                    className="mt-3 grid gap-3 rounded-lg bg-slate-50 p-3 sm:grid-cols-3"
                  >
                    <div>
                      <label htmlFor={`worker-code-${worker.employee_id}`} className="block text-xs font-medium text-slate-700">
                        Worker code
                      </label>
                      <input
                        id={`worker-code-${worker.employee_id}`}
                        type="text"
                        value={workerCode}
                        onChange={(e) => setWorkerCode(e.target.value)}
                        placeholder="W101"
                        className="mt-1 w-full rounded-md border border-slate-300 px-2.5 py-1.5 font-mono text-sm uppercase"
                      />
                    </div>
                    <div>
                      <label htmlFor={`worker-pin-${worker.employee_id}`} className="block text-xs font-medium text-slate-700">
                        PIN (4–8 digits)
                      </label>
                      <input
                        id={`worker-pin-${worker.employee_id}`}
                        type="password"
                        inputMode="numeric"
                        maxLength={8}
                        value={workerPin}
                        onChange={(e) => setWorkerPin(e.target.value.replace(/\D/g, '').slice(0, 8))}
                        placeholder="1234"
                        className="mt-1 w-full rounded-md border border-slate-300 px-2.5 py-1.5 font-mono text-sm"
                      />
                    </div>
                    <div className="flex items-end gap-2">
                      <button
                        type="submit"
                        disabled={savingWorker || !workerCode.trim() || workerPin.length < 4}
                        className="rounded-md bg-slate-900 px-3 py-1.5 text-sm font-semibold text-white disabled:opacity-50"
                      >
                        {savingWorker ? 'Saving…' : 'Save'}
                      </button>
                      <button
                        type="button"
                        disabled={savingWorker}
                        onClick={() => { setEditingWorkerId(null); setWorkerPin(''); }}
                        className="rounded-md border border-slate-300 px-3 py-1.5 text-sm text-slate-700 disabled:opacity-50"
                      >
                        Cancel
                      </button>
                    </div>
                  </form>
                )}
              </div>
            ))}
          </div>
        )}
      </section>
    </div>
  );
}
