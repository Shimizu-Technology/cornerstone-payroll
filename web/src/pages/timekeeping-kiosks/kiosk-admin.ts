import { ApiError } from '@/services/api';
import type {
  AdminKioskCredential,
  AdminKioskDevice,
  AdminKioskWorkerRow,
  KioskCompanyLock,
  KioskPairingDurationDays,
  KioskPausedLock,
  KioskPinSlip,
  KioskUnsavedAction,
  KioskUnsavedActionHandled,
  TimekeepingKiosksWorkspace,
} from '@/services/timekeeping-kiosks';

// Fallbacks for servers that predate PR B2 (kiosk spec 6.2).
export const PIN_ONLY_LIMIT = 100;
export const PIN_ONLY_WARNING_AT = 90;
export const RENEW_REMINDER_DAYS = 7;
export const MAX_PAIRING_DAYS = 365;
export const DEFAULT_PAIRING_DURATION_DAYS: KioskPairingDurationDays = 90;
export const PAIRING_DURATION_OPTIONS: ReadonlyArray<{
  value: KioskPairingDurationDays;
  label: string;
  help: string;
}> = [
  { value: 30, label: '30 days', help: 'Shorter window; renew each month.' },
  { value: 90, label: '90 days (recommended)', help: 'Balanced default; renew once a quarter.' },
  { value: 180, label: '6 months', help: '180 days; renew twice a year.' },
  { value: 365, label: '1 year', help: '365 days; re-pair once a year with a new code.' },
];
export const DEFAULT_PIN_LENGTH = 6;
export const HANDLED_NOTE_MAX = 500;
const DAY_MS = 24 * 60 * 60 * 1000;

export function pinOnlyWarning(limit: number = PIN_ONLY_LIMIT): string {
  return `You're close to the PIN-only limit of ${limit} workers. Plan to switch to worker number + PIN.`;
}
export const PIN_ONLY_WARNING = pinOnlyWarning();
export const LETTER_CODE_WARNING =
  "This code has letters, so it can't be typed on the kiosk keypad. Assign a number code.";

// Staff see why a PIN they typed can't be used. A worker only ever sees the
// generic text: naming the reason could reveal a coworker's PIN.
export const PIN_UNAVAILABLE_TEXT = "That PIN can't be used. Pick a different one.";
const STAFF_PIN_PROBLEMS: Record<string, string> = {
  pin_in_use: 'That PIN is already in use at this company. Pick a different one.',
  pin_matches_worker_number: "That PIN matches this worker's time clock number. Pick a different one.",
  pin_unavailable: PIN_UNAVAILABLE_TEXT,
  pin_too_simple: 'That PIN is too easy to guess. Pick one that isn’t one digit repeated, a straight run, or a short pattern repeated.',
};

/** The reason for a refused staff-typed PIN, or null when the code isn't one. */
export function staffPinProblemText(code: string | null): string | null {
  return code ? STAFF_PIN_PROBLEMS[code] ?? null : null;
}

function record(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : {};
}

export function apiErrorCode(err: unknown): string | null {
  if (!(err instanceof ApiError)) return null;
  const code = record(err.data).code;
  return typeof code === 'string' ? code : null;
}

// Kiosk errors put their details at the top level of the body (B2's render_kiosk_error).
export function apiErrorNumber(err: unknown, key: string): number | null {
  if (!(err instanceof ApiError)) return null;
  const data = record(err.data);
  const value = data[key] ?? record(data.details)[key];
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

export function apiErrorString(err: unknown, key: string): string | null {
  if (!(err instanceof ApiError)) return null;
  const data = record(err.data);
  const value = data[key] ?? record(data.details)[key];
  return typeof value === 'string' ? value : null;
}

// The row the admin tapped changed on the server (gone, revoked, ineligible), so the page should reload.
export function isConflict(err: unknown): boolean {
  return err instanceof ApiError && (err.status === 404 || err.status === 409 || err.status === 422);
}

// A network failure or server error may have come after the PINs changed, so the page must not invite a blind retry.
export function pinsMayHaveChanged(err: unknown): boolean {
  return !(err instanceof ApiError) || err.status >= 500;
}

export function errorText(err: unknown, fallback: string): string {
  return err instanceof Error && err.message ? err.message : fallback;
}

export function pinOnlyLimit(workspace: TimekeepingKiosksWorkspace): number {
  return workspace.pin_only_limit ?? PIN_ONLY_LIMIT;
}

export function pinOnlyWarningAt(workspace: TimekeepingKiosksWorkspace): number {
  return workspace.pin_only_warning_at ?? PIN_ONLY_WARNING_AT;
}

export function activeCredentialCount(workspace: TimekeepingKiosksWorkspace): number {
  return workspace.active_credential_count
    ?? workspace.workers.filter((worker) => worker.credential?.status === 'active').length;
}

/** The shortest PIN-only PIN the company allows. */
export function pinLength(workspace: Pick<TimekeepingKiosksWorkspace, 'settings'>): number {
  return workspace.settings?.pin_length ?? DEFAULT_PIN_LENGTH;
}

export const PIN_MAX = 8;
export const PIN_MINIMUM_OPTIONS = [4, 5, 6] as const;

export function pinMax(workspace: Pick<TimekeepingKiosksWorkspace, 'settings'>): number {
  return workspace.settings?.pin_max ?? PIN_MAX;
}

/** "6 to 8 digits": the PIN-only range for copy and inputs. */
export function pinRangeText(workspace: Pick<TimekeepingKiosksWorkspace, 'settings'>): string {
  return `${pinLength(workspace)} to ${pinMax(workspace)} digits`;
}

/** What the server refuses as too easy to guess (KioskPinPolicy.weak?), in plain words. */
export const WEAK_PIN_RULE = 'Not allowed: one digit repeated (1111), a straight run (1234 or 4321), or a short pattern repeated (1212 or 123123).';

export function pairingDurationDays(workspace: Pick<TimekeepingKiosksWorkspace, 'settings'>): KioskPairingDurationDays {
  const value = workspace.settings?.pairing_duration_days;
  return value === 30 || value === 90 || value === 180 || value === 365 ? value : DEFAULT_PAIRING_DURATION_DAYS;
}

const PAIRING_DURATION_LABELS: Record<KioskPairingDurationDays, string> = {
  30: '30-day',
  90: '90-day',
  180: '6-month',
  365: '1-year',
};

export function pairingDurationLabel(days: KioskPairingDurationDays): string {
  return PAIRING_DURATION_LABELS[days];
}

export function isCodeTypable(credential: AdminKioskCredential): boolean {
  return credential.code_typable ?? /^\d+$/.test(credential.worker_code);
}

// Kiosk keypads take digits only, so new codes are suggested as 4-digit numbers (spec 6.3).
export function suggestWorkerCode(workers: AdminKioskWorkerRow[]): string {
  const taken = new Set(workers.flatMap((worker) => (worker.credential ? [worker.credential.worker_code.trim()] : [])));
  const fourDigit = [...taken].filter((code) => /^\d{4}$/.test(code)).map(Number);
  let candidate = Math.max(1000, ...fourDigit) + 1;
  if (candidate > 9999) candidate = 1001;
  while (taken.has(String(candidate)) && candidate <= 9999) candidate += 1;
  return String(candidate);
}

export function formatPin(pin: string): string {
  return /^\d{6}$/.test(pin) ? `${pin.slice(0, 3)} ${pin.slice(3)}` : pin;
}

export function pinSlipText(pin: string): string {
  return `Your time clock PIN: ${formatPin(pin)}. Keep it private. If you forget it, ask your manager.`;
}

export function formatTime(iso: string, timeZone?: string): string {
  return new Date(iso).toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit', timeZone });
}

export function formatDayTime(iso: string, timeZone?: string): string {
  return new Date(iso).toLocaleString('en-US', {
    weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZone,
  });
}

export function formatDate(iso: string, timeZone?: string): string {
  return new Date(iso).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone });
}

export function isFuture(iso: string | null | undefined, now: Date): boolean {
  return Boolean(iso) && new Date(iso as string).getTime() > now.getTime();
}

// A timed pause whose end has passed is over; a manager-only pause lasts until unlocked.
function pauseInForce(lock: KioskCompanyLock | KioskPausedLock | null | undefined, now: Date): boolean {
  if (lock?.state !== 'paused') return false;
  return lock.requires_manager || !lock.paused_until || isFuture(lock.paused_until, now);
}

export function isCompanyPaused(lock: KioskCompanyLock | null | undefined): lock is KioskPausedLock & { pause_count_24h?: number } {
  return lock?.state === 'paused';
}

// The pause in force on this device. A manager-only pause on the device wins
// over a timed company pause, as in the server's active_pause (PR B1); otherwise
// the company's, then the device's own. Older servers only send pin_locked_until.
export function devicePause(
  device: AdminKioskDevice,
  companyLock: KioskCompanyLock | null | undefined,
  now: Date,
): KioskPausedLock | null {
  if (device.status === 'revoked') return null;
  if (device.lock?.state === 'paused' && device.lock.requires_manager) return device.lock;
  if (isCompanyPaused(companyLock) && pauseInForce(companyLock, now)) return companyLock;
  if (device.lock?.state === 'paused' && pauseInForce(device.lock, now)) return device.lock;
  if (device.lock === undefined && isFuture(device.pin_locked_until, now)) {
    return { state: 'paused', scope: 'device', paused_until: device.pin_locked_until, retry_after_seconds: 0, requires_manager: false };
  }
  return null;
}

/** A manager's Lock all, never a wrong-PIN pause (AP-2). */
export function isManagerLock(lock: KioskPausedLock | KioskCompanyLock | null | undefined): boolean {
  return lock?.state === 'paused' && lock.trigger === 'manager_lock';
}

export function pauseDetail(lock: KioskPausedLock, timeZone?: string): string {
  if (isManagerLock(lock)) return 'Locked by a manager. Unlock all time clocks reopens it';
  if (lock.requires_manager || !lock.paused_until) return 'Manager unlock required';
  return `Reopens at ${formatTime(lock.paused_until, timeZone)}`;
}

export function pauseCountText(count: number | null | undefined): string | null {
  if (!count) return null;
  return `Paused ${count} ${count === 1 ? 'time' : 'times'} in the last 24 hours`;
}

// Manager-only pauses and company trips email the kiosk admins (spec 7.2).
export function pauseAlerted(lock: KioskPausedLock): boolean {
  return lock.requires_manager || lock.scope === 'company';
}

export function deviceStatusLabel(device: AdminKioskDevice): string {
  if (device.status === 'revoked') return 'Revoked';
  if (device.re_pair_required) return 'Re-pair required';
  if (device.status === 'paired') return device.expired ? 'Expired' : 'Paired';
  return device.pairing_expired ? 'Pairing expired' : 'Pending pairing';
}

function renewable(device: AdminKioskDevice): boolean {
  return device.status === 'paired' && !device.re_pair_required;
}

// "Setup ends in N days" from 7 days out (spec 8.8).
export function setupEndsInDays(device: AdminKioskDevice, now: Date): number | null {
  if (!renewable(device) || device.expired || !device.expires_at) return null;
  const remaining = new Date(device.expires_at).getTime() - now.getTime();
  if (remaining <= 0 || remaining > RENEW_REMINDER_DAYS * DAY_MS) return null;
  return Math.max(1, Math.ceil(remaining / DAY_MS));
}

export function setupEndsText(days: number): string {
  return `Setup ends in ${days} ${days === 1 ? 'day' : 'days'}`;
}

export function showRenew(device: AdminKioskDevice): boolean {
  return renewable(device);
}

// Annual device-token rotation ceiling: server sends renew_limit_at
// (paired_at + 1 year); older servers fall back to paired_at + 365 days.
function renewLimitMs(device: AdminKioskDevice): number | null {
  if (device.renew_limit_at) return new Date(device.renew_limit_at).getTime();
  return device.paired_at ? new Date(device.paired_at).getTime() + MAX_PAIRING_DAYS * DAY_MS : null;
}

// Renew extends expiry by min(now + company duration, paired_at + 1 year);
// expired tablets or tablets at the 1-year ceiling must be paired again.
export function renewBlockedReason(device: AdminKioskDevice, now: Date, timeZone?: string): string | null {
  if (!renewable(device)) return null;
  if (device.expired) return 'Setup already ended. Pair this time clock again with a new code.';
  const cap = renewLimitMs(device);
  if (cap === null) return null;
  if (cap <= now.getTime()) {
    return 'This time clock has reached its 1-year limit. Set it up again with a new code.';
  }
  if (device.renewable === false || (device.expires_at && new Date(device.expires_at).getTime() >= cap - 60_000)) {
    return `Set up again by ${formatDate(new Date(cap).toISOString(), timeZone)} with a new code (1-year limit).`;
  }
  return null;
}

// The reason codes of B4a's renew_not_allowed.
const RENEW_REFUSALS: Record<string, string> = {
  revoked: 'This time clock was revoked, so it can’t be renewed.',
  pending: 'This time clock hasn’t been paired yet.',
  re_pair_required: 'This pairing no longer works. Remove it and pair the tablet again.',
  expired: 'Setup already ended. Pair this time clock again with a new code.',
  site_archived: 'This time clock’s site is archived. Pair a tablet at an active site instead.',
  pairing_age_limit: 'This time clock has reached its 1-year limit, so it must be set up again with a new code.',
};

export function renewRefusalText(err: unknown): string {
  const reason = apiErrorString(err, 'reason');
  return (reason && RENEW_REFUSALS[reason]) || errorText(err, 'This time clock can’t be renewed. Pair it again with a new code.');
}

export const ACTION_KIND_LABELS: Record<string, string> = {
  clock_in: 'Clock in',
  clock_out: 'Clock out',
  break_start: 'Start break',
  break_end: 'End break',
  break_end_clock_out: 'End break and go home',
};

const REFUSAL_REASONS: Record<string, string> = {
  already_clocked_in: 'the worker was already clocked in',
  not_clocked_in: 'the worker wasn’t clocked in',
  shift_on_break: 'the worker was on a break',
  already_on_break: 'the worker was already on a break',
  not_on_break: 'the worker wasn’t on a break',
  assignment_changed: 'the worker’s site or job changed',
  work_category_archived: 'the job was archived',
  worker_ineligible: 'the worker can’t use the time clock now',
  meal_relief_required: 'the meal question wasn’t answered',
  commit_grant_used: 'another action already saved for that sign-in',
  device_site_changed: 'the time clock was moved to another site',
};

export function unsavedOutcomeText(entry: Pick<KioskUnsavedAction, 'outcome' | 'outcome_reason'>): string {
  const reason = entry.outcome_reason ?? '';
  if (entry.outcome === 'dropped') {
    return reason === 'slept'
      ? 'The tablet went to sleep during the countdown'
      : 'The time clock closed during the countdown';
  }
  if (entry.outcome === 'refused') {
    const why = REFUSAL_REASONS[reason] ?? (reason ? reason.replaceAll('_', ' ') : 'the time clock refused it');
    return `Not saved after the worker left: ${why}`;
  }
  if (reason === 'tablet_gave_up') return 'The tablet stopped trying to send it';
  return 'It never reached Payroll';
}

export function workerToldText(entry: KioskUnsavedAction, timeZone?: string): string {
  return entry.worker_told_at ? `Told at sign-in, ${formatDayTime(entry.worker_told_at, timeZone)}` : 'Not told yet';
}

export function leavingReportText(entry: KioskUnsavedAction, timeZone?: string): string | null {
  return entry.leaving_reported_at ? `Worker reported leaving at ${formatTime(entry.leaving_reported_at, timeZone)}` : null;
}

export function handledByName(handled: KioskUnsavedActionHandled): string {
  const by = handled.by;
  if (typeof by === 'string') return by;
  return by?.display_name || by?.name || 'a manager';
}

function escapeHtml(value: string): string {
  return value.replace(/[&<>"']/g, (char) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char] as string);
}

let removeActivePrintFrame: (() => void) | null = null;

// Prints from a throwaway iframe so the PIN never lands in the page, a new
// tab or browser storage. Returns a cleanup that wipes and removes the frame;
// the caller runs it when the slips close, and it also runs after the print
// dialog closes or 60 seconds pass. Only one frame exists at a time.
export function printPinSlips(slips: KioskPinSlip[]): () => void {
  removeActivePrintFrame?.();
  const frame = document.createElement('iframe');
  frame.setAttribute('aria-hidden', 'true');
  frame.style.position = 'fixed';
  frame.style.width = '0';
  frame.style.height = '0';
  frame.style.border = '0';
  document.body.appendChild(frame);
  const doc = frame.contentDocument;
  const win = frame.contentWindow;
  if (!doc || !win) {
    frame.remove();
    return () => {};
  }
  let timer = 0;
  const cleanup = () => {
    window.clearTimeout(timer);
    try { doc.body.innerHTML = ''; } catch { /* the frame is going away anyway */ }
    frame.remove();
    if (removeActivePrintFrame === cleanup) removeActivePrintFrame = null;
  };
  removeActivePrintFrame = cleanup;
  const cards = slips.map((slip) => `
    <section class="slip">
      <h2>${escapeHtml(slip.full_name)}</h2>
      ${slip.worker_code ? `<p class="code">Worker number ${escapeHtml(slip.worker_code)}</p>` : ''}
      <p>${escapeHtml(pinSlipText(slip.pin))}</p>
    </section>`).join('');
  doc.open();
  doc.write(`<!doctype html><html><head><title>Time clock PIN slips</title><style>
    body { font-family: system-ui, sans-serif; margin: 24px; color: #111; }
    .slip { border: 1px dashed #555; border-radius: 8px; padding: 16px; margin-bottom: 16px; break-inside: avoid; }
    h2 { margin: 0 0 4px; font-size: 18px; } .code { margin: 0 0 8px; color: #444; } p { font-size: 16px; }
  </style></head><body>${cards}</body></html>`);
  doc.close();
  win.addEventListener('afterprint', cleanup, { once: true });
  // Some browsers (Safari in a child frame) never fire afterprint.
  timer = window.setTimeout(cleanup, 60_000);
  win.focus();
  win.print();
  return cleanup;
}

export type KioskToastTone = 'success' | 'error' | 'info';
// Page-level results show as a toast so nothing above a tapped control moves (UI-07).
export type KioskNotify = (tone: KioskToastTone, message: string) => void;
