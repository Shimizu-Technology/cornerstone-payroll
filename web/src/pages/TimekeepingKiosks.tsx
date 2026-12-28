import { BreakSettingsCard, type BreakPolicy } from '@/components/timekeeping/BreakSettingsCard';
import { clientBreakSettingsApi, timekeepingPolicySettingsApi, type TimekeepingPolicySettingsResponse } from '@/services/timekeeping-policy-settings';
import { ManagementAudience, type ManagementProps } from '@/components/timekeeping/ManagementAudience';
import { useKiosksApi } from '@/components/timekeeping/useKiosksApi';
import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { PageSkeleton } from '@/components/ui/skeleton';
import { Link, useSearchParams } from 'react-router';
import { KioskPinHelpPanel } from '@/components/timekeeping/KioskPinHelpPanel';
import { Button } from '@/components/ui/button';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import { useFeedback } from '@/components/ui/action-feedback';
import { useLiveRefresh } from '@/hooks/useLiveRefresh';
import { staffKioskPinHelpApi, clientKioskPinHelpApi } from '@/services/timekeeping-kiosk-pins';
import {
  type AdminKioskDevice,
  type CreateKioskDeviceResponse,
  type KioskPinSlip,
  type KioskUnsavedState,
  type UpdateKioskSettingsResponse,
  type TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';
import { KioskDevicesPanel } from './timekeeping-kiosks/KioskDevicesPanel';
import { KioskSettingsCard } from './timekeeping-kiosks/KioskSettingsCard';
import { KioskWorkersPanel } from './timekeeping-kiosks/KioskWorkersPanel';
import { PinSlipsDialog } from './timekeeping-kiosks/PinSlipsDialog';
import { UnsavedActionsPanel } from './timekeeping-kiosks/UnsavedActionsPanel';
import { devicePause, errorText, isConflict, isManagerLock, pinsMayHaveChanged, type KioskToastTone } from './timekeeping-kiosks/kiosk-admin';

type KioskTab = 'devices' | 'workers' | 'settings' | 'unsaved';
const TABS: KioskTab[] = ['devices', 'workers', 'settings', 'unsaved'];

const PAIRING_POLL_MS = 15_000;
const KIOSK_LIVE_POLL_MS = 30_000;

function readTab(value: string | null): KioskTab {
  return TABS.includes(value as KioskTab) ? value as KioskTab : 'devices';
}

export default function TimekeepingKiosks({ audience = 'staff' }: ManagementProps) {
  return (
    <ManagementAudience value={audience}>
      <KiosksPage audience={audience} />
    </ManagementAudience>
  );
}

function KiosksPage({ audience = 'staff' }: ManagementProps) {
  const kiosksApi = useKiosksApi();
  const [workspace, setWorkspace] = useState<TimekeepingKiosksWorkspace | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<string | null>(null);

  // Tab and filter live in the URL so they survive back and reload (UX-05).
  const [searchParams, setSearchParams] = useSearchParams();
  const tab = readTab(searchParams.get('tab'));
  // Panels stay mounted once opened, so a PIN request started in one keeps its
  // in-flight guard and result when the admin switches tabs.
  const [visited, setVisited] = useState<KioskTab[]>([tab]);
  if (!visited.includes(tab)) setVisited([...visited, tab]);
  const unsavedFilter: KioskUnsavedState = searchParams.get('unsaved') === 'handled' ? 'handled' : 'open';
  const setParam = useCallback((key: string, value: string | null) => {
    setSearchParams((current) => {
      const next = new URLSearchParams(current);
      if (value === null) next.delete(key);
      else next.set(key, value);
      return next;
    }, { replace: true });
  }, [setSearchParams]);

  const [selectedSiteId, setSelectedSiteId] = useState('');
  const [deviceName, setDeviceName] = useState('');
  const [creating, setCreating] = useState(false);
  const creatingRef = useRef(false);
  const [issuedPairing, setIssuedPairing] = useState<CreateKioskDeviceResponse | null>(null);
  const [revokingId, setRevokingId] = useState<string | null>(null);
  // Raw PINs stay in memory only until the slip dialog closes (spec 6.2).
  const [slips, setSlips] = useState<KioskPinSlip[] | null>(null);
  // Bumped when worker PINs, settings, or kiosk pauses change here, so the PIN help panel reloads.
  const [pinHelpRefresh, setPinHelpRefresh] = useState(0);
  const [devicesBusy, setDevicesBusy] = useState(false);
  const [workersBusy, setWorkersBusy] = useState(false);
  const [breaksBusy, setBreaksBusy] = useState(false);
  const [settingsBusy, setSettingsBusy] = useState(false);
  const [unsavedBusy, setUnsavedBusy] = useState(false);
  const unsavedSilentRefreshRef = useRef<((signal: AbortSignal) => Promise<void>) | null>(null);
  const registerUnsavedSilentRefresh = useCallback((fn: ((signal: AbortSignal) => Promise<void>) | null) => {
    unsavedSilentRefreshRef.current = fn;
  }, []);

  // A new batch never replaces PINs still on screen: they can't be shown again.
  const showSlips = useCallback((next: KioskPinSlip[]) => {
    const visible = workspace?.settings?.identification_mode === 'pin_only'
      ? next.map((slip) => ({ ...slip, worker_code: null }))
      : next;
    setSlips((current) => {
      if (!current || current.length === 0) return visible;
      const incoming = new Set(visible.map((slip) => slip.employee_id));
      return [...current.filter((slip) => !incoming.has(slip.employee_id)), ...visible];
    });
  }, [workspace?.settings?.identification_mode]);

  // The app's shared toasts sit above dialogs (the PIN slips open in one) and
  // pause while hovered or focused.
  const feedback = useFeedback();
  // Sign in as or View As: no kiosk setup code or worker PIN is made or changed
  // (the server refuses them). Said once here, above the tabs.
  const supportSession = useSupportSession();
  const notify = useCallback((tone: KioskToastTone, message: string) => {
    feedback.notify({ tone, message });
  }, [feedback]);

  // Only the latest load may update the page, so an older response cannot
  // replace data refreshed after a revoke or save.
  const loadSeqRef = useRef(0);
  const loadedRef = useRef(false);
  const loadWorkspace = useCallback(async (opts?: { silent?: boolean; signal?: AbortSignal }) => {
    const silent = Boolean(opts?.silent);
    const seq = ++loadSeqRef.current;
    if (!silent) setLoading(true);
    try {
      const data = await kiosksApi.getWorkspace();
      if (opts?.signal?.aborted || seq !== loadSeqRef.current) return;
      loadedRef.current = true;
      setWorkspace(data);
      setLoadError(null);
      const activeSiteList = data.sites.filter((s) => s.status === 'active');
      setSelectedSiteId((current) => {
        if (current && activeSiteList.some((s) => s.id === current)) return current;
        return activeSiteList[0]?.id ?? '';
      });
    } catch (err) {
      if (opts?.signal?.aborted || seq !== loadSeqRef.current) return;
      if (silent) {
        throw err;
      }
      const message = errorText(err, 'Unable to load site kiosks.');
      // After the first load a failed refresh keeps the page and says so.
      if (loadedRef.current) notify('error', message);
      else setLoadError(message);
    } finally {
      if (!silent && seq === loadSeqRef.current) setLoading(false);
    }
  }, [notify, kiosksApi]);

  const reloadWorkspace = useCallback(async () => {
    setPinHelpRefresh((count) => count + 1);
    await loadWorkspace();
  }, [loadWorkspace]);

  useEffect(() => {
    void loadWorkspace();
  }, [loadWorkspace]);

  const liveRefreshPaused =
    loading
    || creating
    || revokingId !== null
    || issuedPairing !== null
    || slips !== null
    || devicesBusy
    || workersBusy
    || settingsBusy
    || breaksBusy
    || unsavedBusy;

  useLiveRefresh({
    intervalMs: KIOSK_LIVE_POLL_MS,
    enabled: workspace !== null,
    paused: liveRefreshPaused,
    resetKey: `${workspace?.company_id ?? 'none'}:${tab}:${unsavedFilter}`,
    onRefresh: async (signal) => {
      const tasks: Promise<void>[] = [loadWorkspace({ silent: true, signal })];
      if (tab === 'unsaved' && unsavedSilentRefreshRef.current) {
        tasks.push(unsavedSilentRefreshRef.current(signal));
      }
      await Promise.all(tasks);
    },
  });

  // While a pairing code is on screen, check quietly for the tablet to pair so
  // the code and its New code action give way to "paired" without a reload.
  const waitingDeviceId = issuedPairing
    && workspace?.devices.find((device) => device.id === issuedPairing.device.id)?.status === 'pending_pairing'
    ? issuedPairing.device.id
    : null;
  const waitingUntil = issuedPairing?.pairing_expires_at;
  useEffect(() => {
    if (!waitingDeviceId) return;
    let stopped = false;
    const timer = window.setInterval(() => {
      if (document.visibilityState !== 'visible' || (waitingUntil && Date.parse(waitingUntil) < Date.now())) return;
      kiosksApi.getWorkspace().then((latest) => {
        if (stopped) return;
        if (latest.devices.find((device) => device.id === waitingDeviceId)?.status !== 'pending_pairing') void loadWorkspace();
      }).catch(() => { /* The next check or a manual refresh catches up. */ });
    }, PAIRING_POLL_MS);
    return () => {
      stopped = true;
      window.clearInterval(timer);
    };
  }, [waitingDeviceId, waitingUntil, loadWorkspace, kiosksApi]);

  async function handleCreateDevice(event: FormEvent) {
    event.preventDefault();
    // A second Enter must not issue a second pairing code while the first is in flight.
    if (!selectedSiteId || !deviceName.trim() || creatingRef.current) return;
    creatingRef.current = true;
    setCreating(true);
    try {
      const res = await kiosksApi.createDevice({
        site_id: selectedSiteId,
        name: deviceName.trim(),
      });
      setIssuedPairing(res);
      setDeviceName('');
      await reloadWorkspace();
    } catch (err) {
      notify('error', errorText(err, 'Unable to create kiosk pairing code.'));
    } finally {
      creatingRef.current = false;
      setCreating(false);
    }
  }

  async function createFreshPairing(siteId: string, name: string, revokeId?: string): Promise<void> {
    if (creatingRef.current) return;
    creatingRef.current = true;
    setCreating(true);
    let revoked = false;
    try {
      if (revokeId) {
        await kiosksApi.revokeDevice(revokeId, 'Pairing code replaced', { pendingOnly: true });
        revoked = true;
      }
      const result = await kiosksApi.createDevice({ site_id: siteId, name });
      setIssuedPairing(result);
      notify('success', `New pairing code ready for "${name}".`);
      await reloadWorkspace();
    } catch (err) {
      if (revoked) {
        setIssuedPairing((current) => (current?.device.id === revokeId ? null : current));
        await reloadWorkspace();
        notify('error', `${errorText(err, 'Unable to create a fresh pairing code.')} The previous pending code was revoked; create a new code above.`);
      } else {
        notify('error', errorText(err, 'Unable to create a fresh pairing code.'));
        // The server refuses to revoke a device that paired since this page loaded; show it as paired.
        if (isConflict(err)) void reloadWorkspace();
      }
    } finally {
      creatingRef.current = false;
      setCreating(false);
    }
  }

  async function copyKioskLink(url: string): Promise<void> {
    try {
      if (!navigator.clipboard?.writeText) throw new Error('Clipboard unavailable');
      await navigator.clipboard.writeText(url);
      notify('success', 'Time clock link copied.');
    } catch {
      notify('error', 'Could not copy automatically. Copy the link shown in Step 1.');
    }
  }

  async function handleRevokeDevice(device: AdminKioskDevice) {
    setRevokingId(device.id);
    try {
      await kiosksApi.revokeDevice(
        device.id,
        device.re_pair_required ? 'Old pairing removed; re-pair required' : 'Revoked by site operator',
      );
      // A newer pairing issued while this revoke ran stays on screen.
      setIssuedPairing((current) => (current?.device.id === device.id ? null : current));
      notify('success', device.re_pair_required ? `Removed old pairing for "${device.name}".` : `Revoked kiosk "${device.name}".`);
      await reloadWorkspace();
    } catch (err) {
      notify('error', errorText(err, 'Unable to revoke kiosk.'));
    } finally {
      setRevokingId(null);
    }
  }

  // Give PINs to workers who need one: only missing or duplicate PINs change.
  const givePins = useCallback(async (): Promise<boolean> => {
    try {
      const res = await kiosksApi.assignAllWorkerPins();
      if (res.pins.length > 0) {
        showSlips(res.pins);
        notify('success', `Gave new PINs to ${res.pins.length} ${res.pins.length === 1 ? 'worker' : 'workers'}. Hand out the slips.`);
      } else notify('info', 'Every worker with a time clock sign-in already has a PIN.');
      await reloadWorkspace();
      return true;
    } catch (err) {
      if (pinsMayHaveChanged(err)) {
        notify('error', 'Couldn’t confirm the result. Some PINs may already have changed. Check the Workers list before trying again.');
        void reloadWorkspace();
      } else {
        notify('error', errorText(err, 'Unable to give PINs.'));
      }
      return false;
    }
  }, [reloadWorkspace, notify, showSlips, kiosksApi]);

  const switchToWorkerCode = useCallback(async (): Promise<boolean> => {
    try {
      await kiosksApi.updateSettings({ identification_mode: 'worker_code_and_pin' });
      notify('success', 'Switched to worker number + PIN. Existing PINs keep working; workers also type their number.');
      await reloadWorkspace();
      return true;
    } catch (err) {
      notify('error', errorText(err, 'Unable to switch the sign-in setting.'));
      return false;
    }
  }, [reloadWorkspace, notify, kiosksApi]);

  const handleSettingsSaved = useCallback(async (response: UpdateKioskSettingsResponse) => {
    // The accepted response is the truth even if the refresh below fails.
    setWorkspace((current) => (current ? { ...current, settings: response.settings } : current));
    await reloadWorkspace();
  }, [reloadWorkspace]);

  const handleUnsavedHandled = useCallback((alreadyHandled: boolean) => {
    // Any load started before this change would bring back the old count.
    loadSeqRef.current += 1;
    setLoading(false);
    if (alreadyHandled) {
      void loadWorkspace();
      return;
    }
    setWorkspace((current) => (current && current.unsaved_open_count !== undefined
      ? { ...current, unsaved_open_count: Math.max(0, current.unsaved_open_count - 1) }
      : current));
  }, [loadWorkspace]);

  const handleOpenCountChange = useCallback((count: number) => {
    setWorkspace((current) => (current && current.unsaved_open_count !== undefined && current.unsaved_open_count !== count
      ? { ...current, unsaved_open_count: count }
      : current));
  }, []);

  if (loading && !workspace) {
    return <PageSkeleton label="Loading site kiosks…" />;
  }

  if (!workspace) {
    return (
      <div className="p-6">
        <div role="alert" className="rounded-lg border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-800">
          {loadError ?? 'Unable to load site kiosks.'}
        </div>
      </div>
    );
  }

  const activeSites = workspace.sites.filter((s) => s.status === 'active');
  const moduleOpen = workspace.module_open;
  const now = new Date();
  const devicePauses = workspace.devices
    .map((device) => devicePause(device, workspace.company_lock, now))
    .filter((pause): pause is NonNullable<typeof pause> => pause !== null);
  // A manager's Lock all is "locked"; "paused" is kept for wrong-PIN pauses only.
  const lockedCount = devicePauses.filter((pause) => isManagerLock(pause)).length;
  const pausedCount = devicePauses.length - lockedCount;
  const devicesBadgeLabel = [
    lockedCount > 0 ? `${lockedCount} locked` : '',
    pausedCount > 0 ? `${pausedCount} paused` : '',
  ].filter(Boolean).join(', ');
  const openCount = workspace.unsaved_open_count;
  const tabLabels: Record<KioskTab, { label: string; count?: number; countLabel?: string; tone?: 'danger' | 'neutral' }> = {
    devices: { label: 'Time clocks', count: devicePauses.length || undefined, countLabel: devicesBadgeLabel, tone: 'danger' },
    workers: { label: 'Workers' },
    settings: { label: 'Settings' },
    unsaved: { label: 'Didn’t save', count: openCount || undefined, tone: 'danger' },
  };

  return (
    <div className="mx-auto max-w-6xl space-y-6 p-4 sm:p-6">
      <header>
        <h1 className="text-2xl font-bold text-neutral-900">Time-clock kiosks</h1>
        <p className="mt-1 text-sm text-neutral-600">
          Pair shared time clocks, choose how workers sign in, give PINs, unlock paused time clocks and follow up on clock actions that didn’t save.
        </p>
      </header>

      {!moduleOpen && (
        <div role="status" className="rounded-lg border border-amber-200 bg-amber-50 px-4 py-3 text-sm text-amber-900">
          Phone clock is paused for this company. You can still revoke kiosks, unlock them and disable worker PINs.
          Kiosks paired before the pause must be paired again after it reopens.
        </div>
      )}

      {supportSession && <SupportSessionNote />}

      {/* One horizontal row that scrolls instead of wrapping (UI-01). */}
      <div role="tablist" aria-label="Site kiosks sections" data-scroll-row className="-mx-4 flex flex-nowrap gap-1 overflow-x-auto border-b border-neutral-200 px-4 sm:mx-0 sm:px-0">
        {TABS.map((key) => {
          const { label, count, countLabel } = tabLabels[key];
          const selected = tab === key;
          return (
            <button
              key={key}
              type="button"
              role="tab"
              id={`kiosk-tab-${key}`}
              aria-selected={selected}
              aria-controls={`kiosk-panel-${key}`}
              onClick={() => setParam('tab', key === 'devices' ? null : key)}
              className={`-mb-px inline-flex min-h-11 shrink-0 items-center gap-2 whitespace-nowrap border-b-2 px-3 text-sm font-medium ${selected ? 'border-primary-600 text-primary-800' : 'border-transparent text-neutral-600 hover:text-neutral-900'}`}
            >
              {label}
              {count !== undefined && (
                <span
                  data-testid={`kiosk-tab-count-${key}`}
                  aria-label={key === 'unsaved' ? `${count} open` : countLabel || `${count} paused`}
                  title={key === 'unsaved' ? `${count} open` : countLabel || `${count} paused`}
                  className="inline-flex min-w-5 items-center justify-center rounded-full bg-red-600 px-1.5 text-xs font-semibold text-white"
                >
                  {/* A manager lock reads "1 locked" on the tab itself, never a bare count that looks like a PIN pause. */}
                  {key === 'devices' && lockedCount > 0 ? countLabel : count}
                </span>
              )}
            </button>
          );
        })}
      </div>

      {visited.includes('devices') && (
        <div role="tabpanel" id="kiosk-panel-devices" aria-labelledby="kiosk-tab-devices" hidden={tab !== 'devices'} className="space-y-6">
            {!supportSession && <section className="rounded-xl border border-neutral-200 bg-white p-5 shadow-sm">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <h2 className="text-lg font-semibold text-neutral-900">Pair a new kiosk</h2>
                <Link
                  to={`/companies/${workspace.company_id}/timekeeping-assignments`}
                  className="inline-flex min-h-11 shrink-0 items-center text-sm font-medium text-primary-700 underline underline-offset-4 hover:text-primary-800"
                >
                  Manage sites
                </Link>
              </div>
              {!moduleOpen ? (
                <p className="mt-2 text-sm text-neutral-600">
                  Turn phone clock back on to pair a new kiosk.
                </p>
              ) : activeSites.length === 0 ? (
                <p className="mt-2 text-sm text-neutral-600">
                  Create an active site in{' '}
                  <Link
                    to={`/companies/${workspace.company_id}/timekeeping-assignments`}
                    className="font-medium text-primary-700 underline underline-offset-4"
                  >
                    Schedules &amp; work choices
                  </Link>{' '}
                  before pairing a kiosk.
                </p>
              ) : (
                <form onSubmit={(e) => { void handleCreateDevice(e); }} className="mt-4 grid gap-4 sm:grid-cols-3">
                  <div>
                    <label htmlFor="kiosk-site-select" className="block text-sm font-medium text-neutral-700">
                      Site
                    </label>
                    <select
                      id="kiosk-site-select"
                      value={selectedSiteId}
                      onChange={(e) => setSelectedSiteId(e.target.value)}
                      className="mt-1 w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-sm"
                    >
                      {activeSites.map((site) => (
                        <option key={site.id} value={site.id}>
                          {site.name}
                        </option>
                      ))}
                    </select>
                  </div>

                  <div>
                    <label htmlFor="kiosk-device-name" className="block text-sm font-medium text-neutral-700">
                      Kiosk name
                    </label>
                    <input
                      id="kiosk-device-name"
                      type="text"
                      value={deviceName}
                      onChange={(e) => setDeviceName(e.target.value)}
                      readOnly={creating}
                      placeholder="e.g. Front Desk Tablet"
                      className="mt-1 w-full rounded-lg border border-neutral-300 px-3 py-2 text-sm"
                    />
                  </div>

                  <div className="flex items-end">
                    <button
                      type="submit"
                      disabled={creating || !selectedSiteId || !deviceName.trim()}
                      className="grid min-h-11 w-full content-center rounded-lg bg-neutral-900 px-4 py-2 text-sm font-semibold text-white disabled:opacity-50"
                    >
                      {/* Both labels share one cell so the button never resizes (UI-07). */}
                      <span className={`col-start-1 row-start-1 ${creating ? 'invisible' : ''}`} aria-hidden={creating || undefined}>Create pairing code</span>
                      <span className={`col-start-1 row-start-1 ${creating ? '' : 'invisible'}`} aria-hidden={!creating || undefined}>Creating…</span>
                    </button>
                  </div>
                </form>
              )}

              {/* Below the form, so the new code never pushes the button down (UI-07). */}
              {issuedPairing && (() => {
                const liveDevice = workspace.devices.find((device) => device.id === issuedPairing.device.id);
                const stillPending = !liveDevice || liveDevice.status === 'pending_pairing';
                const kioskUrl = workspace.kiosk_url ?? null;
                if (liveDevice?.status === 'paired') {
                  return (
                    <div role="status" className="mt-4 rounded-xl border border-emerald-300 bg-emerald-50 p-4 text-sm text-emerald-950">
                      <p className="font-semibold">{issuedPairing.device.name} is paired and ready.</p>
                      <Button type="button" variant="outline" size="sm" className="mt-2" onClick={() => setIssuedPairing(null)}>Done</Button>
                    </div>
                  );
                }
                return (
                <div
                  role="region"
                  aria-label="New kiosk pairing code"
                  className="mt-4 rounded-xl border border-amber-300 bg-amber-50 p-5"
                >
                  <p className="text-sm font-semibold text-amber-900">
                    Step 2 of 3 · Type this pairing code for {issuedPairing.device.name} ({issuedPairing.device.site_name})
                  </p>
                  <p className="mt-2 font-mono text-2xl font-bold tracking-widest text-neutral-900">
                    {issuedPairing.pairing_code}
                  </p>
                  <p className="mt-1 text-xs text-amber-800">
                    Expires {new Date(issuedPairing.pairing_expires_at).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}. Shown once.
                  </p>
                  <div className="mt-4 flex flex-wrap gap-2">
                    {kioskUrl && (
                      <Button type="button" variant="outline" onClick={() => { void copyKioskLink(kioskUrl); }}>
                        Copy link
                      </Button>
                    )}
                    {workspace.module_open && stillPending && (
                      <Button type="button" variant="outline" disabled={creating} onClick={() => { void createFreshPairing(issuedPairing.device.site_id, issuedPairing.device.name, issuedPairing.device.id); }}>{creating ? 'Creating…' : 'New code'}</Button>
                    )}
                  </div>
                  <p className="mt-4 text-sm text-neutral-800">
                    <strong>Step 1:</strong>{' '}
                    {kioskUrl
                      ? <>Open <span className="break-all font-mono">{kioskUrl}</span> on the tablet or phone.</>
                      : <>Open this company&apos;s employee time clock link (<span className="font-mono">/kiosk</span>) on the tablet or phone.</>}
                  </p>
                  <p className="mt-1 text-sm text-neutral-800"><strong>Step 3:</strong> When pairing completes, the device name appears quietly on its keypad.</p>
                </div>
                );
              })()}
            </section>}

            <KioskDevicesPanel
              workspace={workspace}
              notify={notify}
              reload={reloadWorkspace}
              revokingId={revokingId}
              onRevoke={(device) => { void handleRevokeDevice(device); }}
              onNewCode={(device) => { void createFreshPairing(device.site_id, device.name, device.id); }}
              onBusyChange={setDevicesBusy}
              onDeviceMoved={(previousDevice, movedDevice) => {
                setWorkspace((current) => {
                  if (!current) return current;
                  const destinationName = movedDevice.site_name ?? 'another site';
                  const revokedPredecessor: AdminKioskDevice = {
                    ...previousDevice,
                    status: 'revoked',
                    revoked_at: new Date().toISOString(),
                    revocation_reason: `Moved to ${destinationName}`,
                    active_session_present: false,
                    lock: null,
                  };
                  const movedAlreadyPresent = current.devices.some((device) => device.id === movedDevice.id);
                  const nextDevices = current.devices.map((device) => (
                    device.id === previousDevice.id
                      ? (movedDevice.id === previousDevice.id ? movedDevice : revokedPredecessor)
                      : device
                  ));
                  if (movedDevice.id !== previousDevice.id && !movedAlreadyPresent) {
                    nextDevices.unshift(movedDevice);
                  }
                  return { ...current, devices: nextDevices };
                });
                setIssuedPairing((current) => (
                  current?.device.id === previousDevice.id
                    ? { ...current, device: movedDevice }
                    : current
                ));
              }}
            />
        </div>
      )}

      {visited.includes('workers') && (
        <div role="tabpanel" id="kiosk-panel-workers" aria-labelledby="kiosk-tab-workers" hidden={tab !== 'workers'} className="space-y-6">
          <KioskWorkersPanel
            workspace={workspace}
            notify={notify}
            reload={reloadWorkspace}
            showSlips={showSlips}
            switchToWorkerCode={switchToWorkerCode}
            onBusyChange={setWorkersBusy}
            supportSessionNote={false}
          />
        </div>
      )}

      {visited.includes('settings') && (
        <div role="tabpanel" id="kiosk-panel-settings" aria-labelledby="kiosk-tab-settings" hidden={tab !== 'settings'} className="space-y-6">
          <KioskSettingsCard
            workspace={workspace}
            onSaved={handleSettingsSaved}
            onGivePins={givePins}
            onBusyChange={setSettingsBusy}
            audience={audience}
          />
          {workspace.module_open && (
            <KioskBreakSettings onBusyChange={setBreaksBusy} audience={audience} key={workspace.company_id} companyId={workspace.company_id} />
          )}
        </div>
      )}

      {visited.includes('unsaved') && (
        <div role="tabpanel" id="kiosk-panel-unsaved" aria-labelledby="kiosk-tab-unsaved" hidden={tab !== 'unsaved'} className="space-y-6">
          <UnsavedActionsPanel
            sites={workspace.sites}
            openCount={openCount}
            filter={unsavedFilter}
            onFilterChange={(value) => setParam('unsaved', value === 'open' ? null : value)}
            notify={notify}
            onHandled={handleUnsavedHandled}
            onOpenCountChange={handleOpenCountChange}
            onBusyChange={setUnsavedBusy}
            registerSilentRefresh={registerUnsavedSilentRefresh}
          />
        </div>
      )}

      <KioskPinHelpPanel helpApi={audience === 'client' ? clientKioskPinHelpApi : staffKioskPinHelpApi} audience={audience} refreshKey={pinHelpRefresh} supportSessionNote={false} />

      <PinSlipsDialog slips={slips} onClose={() => setSlips(null)} />
    </div>
  );
}

function staffBreakPolicy({ settings, version, break_types, break_options, custom_break_types }: TimekeepingPolicySettingsResponse): BreakPolicy {
  const { rest_break_minutes } = settings;
  if (!break_types || !rest_break_minutes) throw new Error('Missing break settings');
  return { ...settings, rest_break_minutes, break_types, break_options, custom_break_types, version };
}

function KioskBreakSettings({ companyId, audience, onBusyChange }: {
  companyId: number;
  audience: 'staff' | 'client';
  onBusyChange: (busy: boolean) => void;
}) {
  const [policy, setPolicy] = useState<BreakPolicy>();
  const [failed, setFailed] = useState(false);
  const [revision, setRevision] = useState(0);

  useEffect(() => {
    let current = true;
    const request = audience === 'client'
      ? clientBreakSettingsApi.get(companyId)
      : timekeepingPolicySettingsApi.get(companyId).then(staffBreakPolicy);
    request.then(
      (value) => { if (current) setPolicy(value); },
      () => { if (current) setFailed(true); },
    );
    return () => { current = false; };
  }, [audience, companyId, revision]);

  function reload() {
    setFailed(false);
    setPolicy(undefined);
    setRevision((value) => value + 1);
  }

  if (failed) return <div role="alert">Could not load break settings. <Button onClick={reload}>Try again</Button></div>;
  if (!policy) return <p role="status">Loading break settings…</p>;
  return (
    <BreakSettingsCard
      audience={audience}
      value={policy}
      onBusyChange={onBusyChange}
      save={async (changes, version) => setPolicy(audience === 'client'
        ? await clientBreakSettingsApi.update(companyId, changes, version)
        : staffBreakPolicy(await timekeepingPolicySettingsApi.update(changes, version, companyId)))}
      saveBreakTypes={async (breakTypes, version) => setPolicy(audience === 'client'
        ? await clientBreakSettingsApi.updateBreakTypes(companyId, breakTypes, version)
        : staffBreakPolicy(await timekeepingPolicySettingsApi.updateBreakTypes(breakTypes, version, companyId)))}
      reload={reload}
    />
  );
}
