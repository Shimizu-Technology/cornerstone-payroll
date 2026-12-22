// The worker's own time clock number and PIN (#877):
//   GET /employee/kiosk_pin  -> { kiosk_pin: { worker_code, set_by, configured_at, locked_until, can_change } | null }
//   PATCH /employee/kiosk_pin  { pin, pin_confirmation } (behind step-up) -> the same shape
// null means staff haven't given this worker a time clock number. The PIN is
// never sent back. The checks below mirror Timekeeping::KioskPinPolicy, so the
// server's refusals are rare and never the first a worker sees. In worker
// number + PIN mode simple PINs like 1234 are allowed; in PIN only the PIN must
// be from the company's minimum to 8 digits and not easy to guess (weakPin).
import type { EmployeeApi } from './api';

export interface KioskPinStatus {
  workerCode: string;
  setBy: 'you' | 'staff';
  configuredAt: string;
  lockedUntil: string | null;
  /** False when the time clock gives out PINs (PIN-only mode). */
  canChange: boolean;
  canGenerate: boolean;
  identificationMode: 'pin_only' | 'worker_code_and_pin';
  /** PIN only: the shortest PIN the company allows. */
  pinLength: number;
  /** PIN only: the longest PIN allowed. */
  pinMax: number;
  pinSelfSetPending: boolean;
}

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

function text(value: unknown): string | null {
  return typeof value === 'string' && value.trim() !== '' ? value : null;
}

export function parseKioskPin(data: unknown): KioskPinStatus | null {
  const row = record(record(data)?.kiosk_pin);
  const workerCode = text(row?.worker_code);
  const configuredAt = text(row?.configured_at);
  if (!row || !workerCode || !configuredAt) return null;
  return {
    workerCode,
    setBy: row.set_by === 'you' ? 'you' : 'staff',
    configuredAt,
    lockedUntil: text(row.locked_until),
    canChange: row.can_change === true,
    canGenerate: row.can_generate === true,
    identificationMode: row.identification_mode === 'pin_only' ? 'pin_only' : 'worker_code_and_pin',
    pinLength: typeof row.pin_length === 'number' ? row.pin_length : (row.identification_mode === 'pin_only' ? 6 : 4),
    pinMax: typeof row.pin_max === 'number' ? row.pin_max : 8,
    pinSelfSetPending: row.pin_self_set_pending === true,
  };
}

export async function loadKioskPin(api: EmployeeApi, linkId: string, signal: AbortSignal): Promise<KioskPinStatus | null> {
  return parseKioskPin(await api.request<unknown>('/employee/kiosk_pin', { linkId, signal }));
}

export async function changeKioskPin(api: EmployeeApi, linkId: string, pin: string, confirmation: string): Promise<KioskPinStatus | null> {
  return parseKioskPin(await api.request<unknown>('/employee/kiosk_pin', {
    linkId, method: 'PATCH', body: { pin, pin_confirmation: confirmation }, stepUp: true,
  }));
}

export async function generateKioskPin(api: EmployeeApi, linkId: string): Promise<{ pin: string; status: KioskPinStatus | null }> {
  const response = await api.request<unknown>('/employee/kiosk_pin/generate', { linkId, method: 'POST', body: {}, stepUp: true });
  const row = record(response);
  const pin = text(row?.pin);
  if (!pin) throw new Error('The server did not return a PIN.');
  return { pin, status: parseKioskPin(response) };
}

const PIN_FORMAT = /^\d{4,8}$/;

export interface KioskPinProblems {
  pin?: string;
  confirmation?: string;
}

/** What PIN only refuses as too easy to guess, in plain words. */
export const WEAK_PIN_HINT = 'Not one digit repeated (1111), a straight run (1234 or 4321), or a short pattern repeated (1212).';

/**
 * Mirrors Timekeeping::KioskPinPolicy.weak?: one digit repeated, a straight
 * run up or down (wrapping 9 to 0), or a block of 2 to 4 digits repeated.
 */
export function weakPin(pin: string): boolean {
  const digits = [...pin].map(Number);
  if (new Set(digits).size === 1) return true;
  const pairs = digits.slice(1).map((digit, index) => [digits[index], digit] as const);
  if (pairs.every(([a, b]) => b === (a + 1) % 10)) return true;
  if (pairs.every(([a, b]) => b === (a + 9) % 10)) return true;
  for (let size = 2; size <= Math.floor(pin.length / 2); size += 1) {
    if (pin.length % size === 0 && pin === pin.slice(0, size).repeat(pin.length / size)) return true;
  }
  return false;
}

export function kioskPinProblems(
  pin: string,
  confirmation: string,
  workerCode: string,
  pinOnly = false,
  range: { min: number; max: number } = { min: 6, max: 8 },
): KioskPinProblems {
  if (pinOnly) {
    if (!/^\d+$/.test(pin) || pin.length < range.min || pin.length > range.max) return { pin: `Enter ${range.min} to ${range.max} digits.` };
    if (weakPin(pin)) return { pin: `That PIN is too easy to guess. ${WEAK_PIN_HINT}` };
  } else if (!PIN_FORMAT.test(pin)) {
    return { pin: 'Enter 4 to 8 digits.' };
  }
  if (!pinOnly && pin === workerCode) return { pin: "Your PIN can't be the same as your worker number." };
  if (pin !== confirmation) return { confirmation: "The two PINs don't match." };
  return {};
}

const GUAM_TIME = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit' });
const GUAM_DATE = new Intl.DateTimeFormat('en-US', { timeZone: 'Pacific/Guam', month: 'short', day: 'numeric', year: 'numeric' });

export function guamTime(iso: string): string {
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? '' : GUAM_TIME.format(date);
}

export function guamDate(iso: string): string {
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? '' : GUAM_DATE.format(date);
}
