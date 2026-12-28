import { useKiosksApi } from '@/components/timekeeping/useKiosksApi';
import { useEffect, useRef, useState, type FormEvent } from 'react';
import { CalendarClock, Lock, LockOpen, ShieldAlert } from 'lucide-react';
import { ArchivedListSection } from '@/components/ui/ArchivedListSection';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { useSupportSession } from '@/lib/support-session';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import {
  KIOSK_LOCK_REASON_MAX,
  type AdminKioskDevice,
  type TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';
import {
  apiErrorCode,
  devicePause,
  deviceStatusLabel,
  errorText,
  formatDate,
  isCompanyPaused,
  isConflict,
  isManagerLock,
  formatDayTime,
  pairingDurationDays,
  pairingDurationLabel,
  pauseAlerted,
  pauseCountText,
  pauseDetail,
  renewBlockedReason,
  renewRefusalText,
  setupEndsInDays,
  setupEndsText,
  showRenew,
  type KioskNotify,
} from './kiosk-admin';

interface KioskDevicesPanelProps {
  workspace: TimekeepingKiosksWorkspace;
  notify: KioskNotify;
  reload: () => Promise<void>;
  revokingId: string | null;
  onRevoke: (device: AdminKioskDevice) => void;
  onNewCode?: (device: AdminKioskDevice) => void;
  onDeviceMoved?: (previousDevice: AdminKioskDevice, movedDevice: AdminKioskDevice) => void;
  onBusyChange?: (busy: boolean) => void;
}

const ALERT_NOTE = 'Kiosk admins were emailed about possible PIN guessing. Each unlock is recorded.';

function formatRevokedAt(iso: string, timeZone?: string): string {
  return new Date(iso).toLocaleString('en-US', {
    month: 'short',
    day: 'numeric',
    year: 'numeric',
    hour: 'numeric',
    minute: '2-digit',
    timeZone,
  });
}

export function KioskDevicesPanel({ workspace, notify, reload, revokingId, onRevoke, onNewCode, onDeviceMoved, onBusyChange }: KioskDevicesPanelProps) {
  const timekeepingKiosksApi = useKiosksApi();
  // Sign in as or View As: no setup code is made or renewed (the server refuses it).
  const supportSession = useSupportSession();
  const now = new Date();
  const timeZoneBySite = new Map(workspace.sites.map((site) => [site.id, site.timezone]));
  const activeSites = workspace.sites.filter((site) => site.status === 'active');
  const companyLock = workspace.company_lock;
  const companyPaused = isCompanyPaused(companyLock) ? companyLock : null;
  const managerLocked = isManagerLock(companyPaused);
  const liveDevices = workspace.devices.filter((device) => device.status !== 'revoked');
  const revokedDevices = workspace.devices.filter((device) => device.status === 'revoked');
  // Unlock all is offered only while something is locked or paused (a manager lock, a company
  // pause, or one paused tablet); with nothing locked it would do nothing.
  const anythingLocked = Boolean(companyPaused) || liveDevices.some((device) => devicePause(device, companyLock, now));
  // A company lock has no site of its own: show it in the zone the device rows use.
  const companyTimeZone = (liveDevices[0] && timeZoneBySite.get(liveDevices[0].site_id)) ?? activeSites[0]?.timezone;

  const [busy, setBusy] = useState<{ deviceId: string; action: 'unlock' | 'renew' } | null>(null);
  const busyRef = useRef(false);
  // One per row, so a tap on another row never shifts this one (UI-07).
  const [rowErrors, setRowErrors] = useState<Record<string, string>>({});
  const [unlockingAll, setUnlockingAll] = useState(false);
  // Unlock all asks first, as Lock all does: one slip would reopen every tablet.
  const [unlockConfirmOpen, setUnlockConfirmOpen] = useState(false);
  // After the dialog closes focus goes back to Unlock all if it is still there (Cancel), or to the
  // panel heading once a successful unlock has removed the button.
  const unlockAllButtonRef = useRef<HTMLButtonElement>(null);
  const devicesHeadingRef = useRef<HTMLHeadingElement>(null);
  const [unlockReturnFocusRef] = useState<{ readonly current: HTMLElement | null }>(() => ({
    get current() {
      const button = unlockAllButtonRef.current;
      return button && button.isConnected ? button : devicesHeadingRef.current;
    },
  }));
  // Lock all time clocks (AP-2): a confirmation with a required reason.
  const [lockOpen, setLockOpen] = useState(false);
  const [lockReason, setLockReason] = useState('');
  const [lockError, setLockError] = useState('');
  const [locking, setLocking] = useState(false);
  const [moveTarget, setMoveTarget] = useState<AdminKioskDevice | null>(null);
  const [moveSiteId, setMoveSiteId] = useState('');
  const [moveError, setMoveError] = useState('');
  const [moving, setMoving] = useState(false);

  const isPanelBusy = moveTarget !== null || busy !== null || unlockingAll || unlockConfirmOpen || moving || lockOpen || locking;
  const onBusyChangeRef = useRef(onBusyChange);
  onBusyChangeRef.current = onBusyChange;
  useEffect(() => {
    onBusyChangeRef.current?.(isPanelBusy);
  }, [isPanelBusy]);
  useEffect(() => () => {
    onBusyChangeRef.current?.(false);
  }, []);

  function setRowError(deviceId: string, text: string | null) {
    setRowErrors((current) => {
      const next = { ...current };
      if (text) next[deviceId] = text;
      else delete next[deviceId];
      return next;
    });
  }

  async function unlockDevice(device: AdminKioskDevice) {
    if (busyRef.current) return;
    busyRef.current = true;
    setBusy({ deviceId: device.id, action: 'unlock' });
    setRowError(device.id, null);
    try {
      await timekeepingKiosksApi.unlockDevice(device.id);
      notify('success', `Unlocked "${device.name}". It takes sign-ins again.`);
      await reload();
    } catch (err) {
      setRowError(device.id, errorText(err, 'Unable to unlock this time clock.'));
      if (isConflict(err)) void reload();
    } finally {
      busyRef.current = false;
      setBusy(null);
    }
  }

  async function renewDevice(device: AdminKioskDevice) {
    if (busyRef.current) return;
    busyRef.current = true;
    setBusy({ deviceId: device.id, action: 'renew' });
    setRowError(device.id, null);
    try {
      const res = await timekeepingKiosksApi.renewDevice(device.id);
      const expiresAt = res.device?.expires_at ?? device.expires_at;
      if (res.extended === false) {
        const durationLabel = pairingDurationLabel(pairingDurationDays(workspace));
        notify(
          'info',
          expiresAt
            ? `${device.name} already runs through ${formatDate(expiresAt, timeZoneBySite.get(device.site_id))}, which is longer than the current ${durationLabel} setting.`
            : `${device.name} already runs longer than the current ${durationLabel} setting.`,
        );
      } else {
        notify(
          'success',
          expiresAt
            ? `Renewed "${device.name}". Setup now ends ${formatDate(expiresAt, timeZoneBySite.get(device.site_id))}.`
            : `Renewed "${device.name}".`,
        );
      }
      await reload();
    } catch (err) {
      setRowError(
        device.id,
        apiErrorCode(err) === 'renew_not_allowed' ? renewRefusalText(err) : errorText(err, 'Unable to renew this time clock.'),
      );
      // The tablet may have been revoked, expired or re-paired meanwhile, so show it as it is now.
      if (isConflict(err)) void reload();
    } finally {
      busyRef.current = false;
      setBusy(null);
    }
  }

  async function unlockAll() {
    setUnlockingAll(true);
    try {
      const res = await timekeepingKiosksApi.unlockAllDevices();
      setUnlockConfirmOpen(false);
      notify('success', `Unlocked all time clocks (${res.devices_count}). They take sign-ins again.`);
      await reload();
    } catch (err) {
      notify('error', errorText(err, 'Unable to unlock the time clocks.'));
    } finally {
      setUnlockingAll(false);
    }
  }

  function openLockDialog() {
    setLockReason('');
    setLockError('');
    setLockOpen(true);
  }

  function closeLockDialog() {
    if (locking) return;
    setLockOpen(false);
    setLockError('');
  }

  async function handleLockAll(event: FormEvent) {
    event.preventDefault();
    const reason = lockReason.trim();
    if (!reason) {
      setLockError('Say why you are locking every time clock.');
      return;
    }
    if (locking) return;
    setLocking(true);
    setLockError('');
    try {
      const res = await timekeepingKiosksApi.lockAllDevices(reason);
      setLockOpen(false);
      notify(
        res.already_locked ? 'info' : 'success',
        res.already_locked
          ? 'Every time clock was already locked. Nothing changed.'
          : `Locked all time clocks (${res.devices_count}). No one can sign in until you unlock them.`,
      );
      await reload();
    } catch (err) {
      setLockError(errorText(err, 'Unable to lock the time clocks.'));
    } finally {
      setLocking(false);
    }
  }

  function openMoveDialog(device: AdminKioskDevice) {
    const defaultDestination = activeSites.find((site) => site.id !== device.site_id);
    setMoveTarget(device);
    setMoveSiteId(defaultDestination?.id ?? '');
    setMoveError('');
  }

  function closeMoveDialog() {
    if (moving) return;
    setMoveTarget(null);
    setMoveError('');
  }

  async function handleMoveSite(event: FormEvent) {
    event.preventDefault();
    if (!moveTarget || !moveSiteId || moveSiteId === moveTarget.site_id || moving) return;
    setMoving(true);
    setMoveError('');
    const targetDevice = moveTarget;
    const selectedSite = activeSites.find((site) => site.id === moveSiteId);
    try {
      const res = await timekeepingKiosksApi.changeDeviceSite(targetDevice.id, moveSiteId);
      const destinationName = res.device.site_name ?? selectedSite?.name ?? 'the new site';
      setMoveTarget(null);
      notify('success', `Moved "${targetDevice.name}" to ${destinationName}.`);
      onDeviceMoved?.(targetDevice, res.device);
      await reload();
    } catch (err) {
      setMoveError(errorText(err, 'Unable to move this time clock.'));
      if (isConflict(err)) void reload();
    } finally {
      setMoving(false);
    }
  }

  return (
    <section aria-labelledby="kiosk-devices-heading" className="rounded-xl border border-neutral-200 bg-white p-5 shadow-sm">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <h2 id="kiosk-devices-heading" ref={devicesHeadingRef} tabIndex={-1} className="text-lg font-semibold text-neutral-900 focus:outline-none">Paired and pending kiosks</h2>
          <p className="mt-1 text-sm text-neutral-600">
            A time clock pauses after too many wrong PINs. Unlock it here once you know why. Lock all time clocks stops every sign-in at once, for example when a tablet goes missing.
          </p>
        </div>
        {/* Sign in as: no kiosk is locked, unlocked, moved or revoked as someone else (the server refuses it). */}
        {!supportSession && ((liveDevices.length > 0 && !managerLocked) || anythingLocked) && (
          <div className="flex flex-col gap-2 sm:shrink-0 sm:flex-row" data-testid="kiosk-lock-actions">
            {liveDevices.length > 0 && !managerLocked && (
              <Button
                type="button"
                variant="outline"
                className="min-h-11 whitespace-nowrap sm:min-h-11"
                disabled={locking || unlockingAll}
                onClick={openLockDialog}
              >
                <Lock aria-hidden="true" className="mr-2 h-4 w-4" />Lock all time clocks
              </Button>
            )}
            {anythingLocked && (
              <Button
                ref={unlockAllButtonRef}
                type="button"
                variant={companyPaused ? 'danger' : 'outline'}
                className="min-h-11 whitespace-nowrap sm:min-h-11"
                disabled={locking || unlockingAll}
                onClick={() => setUnlockConfirmOpen(true)}
              >
                <LockOpen aria-hidden="true" className="mr-2 h-4 w-4" />Unlock all time clocks
              </Button>
            )}
          </div>
        )}
      </div>

      {companyPaused && managerLocked && (
        <div role="alert" data-testid="kiosk-manager-lock" className="mt-4 rounded-lg border border-red-300 bg-red-50 p-4 text-sm text-red-900">
          <p className="flex items-center gap-2 font-semibold">
            <Lock aria-hidden="true" className="h-4 w-4" />All time clocks are locked
          </p>
          <p className="mt-1 break-words">
            {companyLock?.manager_lock?.locked_by ? `${companyLock.manager_lock.locked_by} locked them` : 'A manager locked them'}
            {companyLock?.manager_lock?.locked_at ? ` on ${formatDayTime(companyLock.manager_lock.locked_at, companyTimeZone)}` : ''}.
            {companyLock?.manager_lock?.reason ? ` Reason: ${companyLock.manager_lock.reason}` : ''}
          </p>
          <p className="mt-1">No one can sign in on any tablet. Unlock all time clocks reopens them, and the unlock is recorded.</p>
        </div>
      )}

      {companyPaused && !managerLocked && (
        <div role="alert" className="mt-4 rounded-lg border border-red-300 bg-red-50 p-4 text-sm text-red-900">
          <p className="flex items-center gap-2 font-semibold">
            <ShieldAlert aria-hidden="true" className="h-4 w-4" />All time clocks are paused
          </p>
          <p className="mt-1">
            Too many wrong PINs across the company. {pauseDetail(companyPaused)}.
            {pauseCountText(companyLock?.pause_count_24h) ? ` ${pauseCountText(companyLock?.pause_count_24h)}.` : ''}
          </p>
          <p className="mt-1">{ALERT_NOTE}</p>
        </div>
      )}

      {liveDevices.length === 0 ? (
        <div
          data-testid="devices-empty-state"
          className="mt-4 rounded-lg border border-dashed border-neutral-200 bg-neutral-50/60 p-4 text-sm text-neutral-600"
        >
          <p className="font-medium text-neutral-800">No kiosks paired yet.</p>
          {workspace.module_open && (
            <p className="mt-1 text-neutral-600">
              Create a pairing code in Pair a new kiosk above to connect a time clock.
            </p>
          )}
        </div>
      ) : (
        <div className="mt-4 max-h-[70dvh] overflow-auto rounded-lg border border-neutral-200" data-testid="devices-table-scroll">
          <table className="w-full min-w-[820px] border-separate border-spacing-0 text-sm">
            <caption className="sr-only">Time clocks</caption>
            <thead>
              <tr>
                {/* Sticky header and first column (UI-03). */}
                <th scope="col" className="sticky left-0 top-0 z-20 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Time clock</th>
                <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Site</th>
                <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Status</th>
                <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Setup ends</th>
                <th scope="col" className="sticky top-0 z-10 border-b border-neutral-200 bg-neutral-50 px-3 py-2 text-left font-medium text-neutral-700">Actions</th>
              </tr>
            </thead>
            <tbody>
              {liveDevices.map((device) => {
                const timeZone = timeZoneBySite.get(device.site_id);
                const pause = devicePause(device, companyLock, now);
                const ownPause = pause?.scope === 'device';
                const delay = device.lock?.state === 'delay';
                const endsIn = setupEndsInDays(device, now);
                const renewReason = renewBlockedReason(device, now, timeZone);
                const rowBusy = busy?.deviceId === device.id ? busy.action : null;
                const countText = pauseCountText(device.pause_count_24h);
                return (
                  <tr key={device.id} data-testid={`device-row-${device.id}`} className="align-top">
                    <th scope="row" className="sticky left-0 z-10 border-b border-neutral-100 bg-white px-3 py-3 text-left font-medium text-neutral-900">
                      {device.name}
                    </th>
                    <td className="border-b border-neutral-100 px-3 py-3 text-neutral-700">{device.site_name ?? 'Unknown'}</td>
                    <td className="border-b border-neutral-100 px-3 py-3 text-neutral-700">
                      <p data-testid={`device-status-${device.id}`}>{deviceStatusLabel(device)}</p>
                      <div className="mt-1 flex flex-col items-start gap-1">
                        {pause && (
                          <>
                            <Badge variant="danger" className="bg-red-600 text-white">
                              {isManagerLock(pause)
                                ? <><Lock aria-hidden="true" className="mr-1 h-3.5 w-3.5" />Locked</>
                                : <><ShieldAlert aria-hidden="true" className="mr-1 h-3.5 w-3.5" />Paused</>}
                            </Badge>
                            <p className="text-xs text-red-800">
                              {pause.scope === 'company' && !isManagerLock(pause) ? 'All time clocks paused. ' : ''}{pauseDetail(pause, timeZone)}
                            </p>
                            {countText && <p className="text-xs text-red-800">{countText}</p>}
                            {ownPause && pauseAlerted(pause) && <p className="max-w-xs text-xs text-red-800">{ALERT_NOTE}</p>}
                          </>
                        )}
                        {!pause && countText && <p className="text-xs text-neutral-600">{countText}</p>}
                        {endsIn !== null && (
                          <Badge variant="warning">
                            <CalendarClock aria-hidden="true" className="mr-1 h-3.5 w-3.5" />{setupEndsText(endsIn)}
                          </Badge>
                        )}
                      </div>
                      {device.re_pair_required && (
                        <p className="mt-1 max-w-xs text-xs text-amber-800">
                          This pairing was made before the phone clock was paused and no longer works. Remove it, then create a new pairing code for the tablet.
                        </p>
                      )}
                    </td>
                    <td className="border-b border-neutral-100 px-3 py-3 text-neutral-700">
                      {device.status === 'paired' && device.expires_at ? formatDate(device.expires_at, timeZone) : '—'}
                    </td>
                    <td className="border-b border-neutral-100 px-3 py-3">
                      {/* sm:min-h-11 replaces the small Button's sm:min-h-0, so these stay 44px on desktop too. */}
                      <div data-scroll-row className="flex flex-nowrap items-start gap-2 overflow-x-auto">
                        {!supportSession && (ownPause || delay) && (
                          <Button
                            type="button"
                            size="sm"
                            variant="danger"
                            className="min-h-11 shrink-0 whitespace-nowrap sm:min-h-11"
                            disabled={busy !== null}
                            loading={rowBusy === 'unlock'}
                            loadingLabel="Unlocking…"
                            onClick={() => { void unlockDevice(device); }}
                          >
                            <LockOpen aria-hidden="true" className="mr-1.5 h-3.5 w-3.5" />Unlock
                          </Button>
                        )}
                        {workspace.module_open && !supportSession && showRenew(device) && (
                          <Button
                            type="button"
                            size="sm"
                            variant={endsIn !== null && renewReason === null ? 'primary' : 'outline'}
                            className="min-h-11 shrink-0 whitespace-nowrap sm:min-h-11"
                            disabled={busy !== null || renewReason !== null}
                            loading={rowBusy === 'renew'}
                            loadingLabel="Renewing…"
                            onClick={() => { void renewDevice(device); }}
                          >
                            Renew
                          </Button>
                        )}
                        {workspace.module_open
                          && !supportSession
                          && !device.re_pair_required
                          && !device.expired
                          && !device.pairing_expired
                          && activeSites.some((site) => site.id !== device.site_id) && (
                          <Button
                            type="button"
                            size="sm"
                            variant="outline"
                            className="min-h-11 shrink-0 whitespace-nowrap sm:min-h-11"
                            disabled={busy !== null || revokingId !== null || moving}
                            onClick={() => openMoveDialog(device)}
                          >
                            Change site
                          </Button>
                        )}
                        {!supportSession && (
                          <Button
                            type="button"
                            size="sm"
                            variant="outline"
                            className="min-h-11 shrink-0 whitespace-nowrap sm:min-h-11 border-red-300 text-red-700"
                            disabled={revokingId !== null}
                            loading={revokingId === device.id}
                            loadingLabel="Revoking…"
                            onClick={() => onRevoke(device)}
                          >
                            {device.re_pair_required ? 'Remove old pairing' : 'Revoke kiosk'}
                          </Button>
                        )}
                        {workspace.module_open && !supportSession && device.status === 'pending_pairing' && (
                          <Button type="button" size="sm" variant="outline" className="min-h-11 shrink-0 whitespace-nowrap sm:min-h-11" disabled={revokingId !== null} onClick={() => onNewCode?.(device)}>New code</Button>
                        )}
                      </div>
                      {/* Reserved under the buttons so a refusal never moves them (UI-07). */}
                      <p role="status" aria-live="polite" data-testid={`device-feedback-${device.id}`} className="mt-1 min-h-5 max-w-sm text-xs text-red-700">
                        {rowErrors[device.id] ?? ''}
                      </p>
                      {workspace.module_open && device.status === 'pending_pairing' && (
                        <p className="mt-1 max-w-sm text-xs text-amber-800">
                          Pairing is waiting for the tablet{device.pairing_expired ? ' and its code has expired' : ''}. Generate a fresh code here if needed.
                        </p>
                      )}
                      {pause?.scope === 'company' && (
                        <p className="max-w-sm text-xs text-neutral-600">Use Unlock all time clocks to reopen it.</p>
                      )}
                      {showRenew(device) && renewReason && (
                        <p className="max-w-sm text-xs text-neutral-600">{renewReason}</p>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}

      <ArchivedListSection
        label="Revoked"
        count={revokedDevices.length}
        description="Kept for audit history"
        data-testid="revoked-kiosks-section"
        className="mt-4"
      >
        <ul className="divide-y divide-neutral-200/80 rounded-lg border border-neutral-200 bg-white">
          {revokedDevices.map((device) => {
            const timeZone = timeZoneBySite.get(device.site_id);
            return (
              <li
                key={device.id}
                data-testid={`device-row-${device.id}`}
                className="flex flex-col gap-2 p-4 sm:flex-row sm:items-start sm:justify-between sm:gap-4"
              >
                <div className="min-w-0 flex-1 space-y-1">
                  <div className="flex flex-wrap items-center gap-2">
                    <span className="break-words text-sm font-medium text-neutral-900">
                      {device.name}
                    </span>
                    <Badge variant="default" className="text-neutral-600">
                      <span data-testid={`device-status-${device.id}`}>
                        {deviceStatusLabel(device)}
                      </span>
                    </Badge>
                  </div>
                  <div className="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-xs text-neutral-600">
                    <span>{device.site_name ?? 'Unknown'}</span>
                    {device.revocation_reason && (
                      <>
                        <span aria-hidden="true" className="text-neutral-300">·</span>
                        <span className="break-words text-neutral-600">{device.revocation_reason}</span>
                      </>
                    )}
                  </div>
                </div>
                {device.revoked_at && (
                  <p className="shrink-0 text-xs tabular-nums text-neutral-500 sm:text-right">
                    Revoked {formatRevokedAt(device.revoked_at, timeZone)}
                  </p>
                )}
              </li>
            );
          })}
        </ul>
      </ArchivedListSection>

      <Dialog open={lockOpen} onOpenChange={(next) => { if (!next) closeLockDialog(); }}>
        <DialogContent className="w-full max-w-md overflow-x-hidden">
          <DialogHeader>
            <DialogTitle>Lock all time clocks?</DialogTitle>
            <DialogDescription>
              Every tablet stops taking sign-ins right away, and anyone signed in is signed out. Only Unlock all time clocks reopens them.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={(e) => { void handleLockAll(e); }} className="mt-4 space-y-4" noValidate>
            <div className="space-y-1.5">
              <label htmlFor="kiosk-lock-all-reason" className="block text-sm font-medium text-neutral-800">
                Reason (required)
              </label>
              <textarea
                id="kiosk-lock-all-reason"
                value={lockReason}
                maxLength={KIOSK_LOCK_REASON_MAX}
                rows={3}
                disabled={locking}
                required
                aria-invalid={lockError ? true : undefined}
                aria-describedby="kiosk-lock-all-reason-help"
                placeholder="For example: the front desk tablet is missing"
                onChange={(e) => {
                  setLockReason(e.target.value);
                  if (lockError) setLockError('');
                }}
                className="w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-base sm:text-sm"
              />
              <p id="kiosk-lock-all-reason-help" className="text-xs text-neutral-600">
                Saved with your name in the audit history and shown on this page while the lock lasts.
              </p>
            </div>
            {lockError && (
              <p role="alert" className="text-sm text-red-700">
                {lockError}
              </p>
            )}
            <DialogFooter className="gap-2">
              <Button type="button" variant="outline" className="min-h-11" disabled={locking} onClick={closeLockDialog}>
                Cancel
              </Button>
              <Button
                type="submit"
                variant="danger"
                className="min-h-11"
                disabled={locking || lockReason.trim() === ''}
                loading={locking}
                loadingLabel="Locking…"
              >
                <Lock aria-hidden="true" className="mr-2 h-4 w-4" />Lock all time clocks
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <Dialog open={unlockConfirmOpen} returnFocusRef={unlockReturnFocusRef} onOpenChange={(next) => { if (!next && !unlockingAll) setUnlockConfirmOpen(false); }}>
        <DialogContent className="w-full max-w-md overflow-x-hidden">
          <DialogHeader>
            <DialogTitle>Unlock all time clocks?</DialogTitle>
            <DialogDescription>
              {managerLocked
                ? 'Every tablet takes sign-ins again right away. Make sure the reason for the lock is sorted out first, for example that the missing tablet is found.'
                : 'Every paused tablet takes sign-ins again right away.'}{' '}
              The unlock is recorded with your name.
            </DialogDescription>
          </DialogHeader>
          {managerLocked && companyLock?.manager_lock?.reason && (
            <p className="mt-2 break-words rounded-lg border border-neutral-200 bg-neutral-50 px-3 py-2 text-sm text-neutral-800">
              Locked because: {companyLock.manager_lock.reason}
            </p>
          )}
          <DialogFooter className="mt-4 gap-2">
            <Button type="button" variant="outline" className="min-h-11" disabled={unlockingAll} onClick={() => setUnlockConfirmOpen(false)}>
              Cancel
            </Button>
            <Button
              type="button"
              variant="danger"
              className="min-h-11"
              onClick={() => { void unlockAll(); }}
              loading={unlockingAll}
              loadingLabel="Unlocking…"
            >
              <LockOpen aria-hidden="true" className="mr-2 h-4 w-4" />Unlock all time clocks
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={moveTarget !== null} onOpenChange={(next) => { if (!next) closeMoveDialog(); }}>
        <DialogContent className="w-full max-w-md overflow-x-hidden">
          <DialogHeader>
            <DialogTitle>Change site for {moveTarget?.name}</DialogTitle>
            <DialogDescription>
              Current site: {moveTarget?.site_name ?? 'Unknown'}.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={(e) => { void handleMoveSite(e); }} className="mt-4 space-y-4">
            <p className="rounded-lg border border-amber-200 bg-amber-50 px-3 py-2.5 text-sm text-amber-900">
              Moving a time clock signs out anyone currently on its screen. Past shifts stay on the original site.
            </p>
            <div className="space-y-1.5">
              <label htmlFor="kiosk-move-site-select" className="block text-sm font-medium text-neutral-800">
                New site
              </label>
              <select
                id="kiosk-move-site-select"
                value={moveSiteId}
                disabled={moving}
                onChange={(e) => {
                  setMoveSiteId(e.target.value);
                  if (moveError) setMoveError('');
                }}
                className="min-h-11 w-full rounded-lg border border-neutral-300 bg-white px-3 py-2 text-sm"
              >
                {activeSites.map((site) => (
                  <option key={site.id} value={site.id} disabled={site.id === moveTarget?.site_id}>
                    {site.name}{site.id === moveTarget?.site_id ? ' (current)' : ''}
                  </option>
                ))}
              </select>
            </div>
            {moveError && (
              <p role="alert" className="text-sm text-red-700">
                {moveError}
              </p>
            )}
            <DialogFooter className="gap-2">
              <Button type="button" variant="outline" className="min-h-11" disabled={moving} onClick={closeMoveDialog}>
                Cancel
              </Button>
              <Button
                type="submit"
                className="min-h-11"
                disabled={moving || !moveSiteId || moveSiteId === moveTarget?.site_id}
                loading={moving}
                loadingLabel="Moving…"
              >
                Move time clock
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </section>
  );
}
