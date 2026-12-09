// The worker's own time clock number and PIN (#877):
//   GET /employee/kiosk_pin  -> { kiosk_pin: { worker_code, set_by, configured_at, locked_until, can_change } | null }
//   PATCH /employee/kiosk_pin  { pin, pin_confirmation } (behind step-up) -> the same shape
// null means staff haven't given this worker a time clock number. The PIN is
// never sent back. The checks below mirror Timekeeping::KioskPinPolicy, so the
// server's refusals are rare and never the first a worker sees.
import type { EmployeeApi } from './api';

export interface KioskPinStatus {
  workerCode: string;
  setBy: 'you' | 'staff';
  configuredAt: string;
  lockedUntil: string | null;
  /** False when the time clock gives out PINs (PIN-only mode). */
  canChange: boolean;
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

const PIN_FORMAT = /^\d{4,8}$/;
const COMMON_PINS = new Set(['1212', '1122', '1313', '2000', '2580', '0852', '1004', '6969', '5683', '121212', '112233']);

/** One digit repeated, a straight run up or down (wrapping 9 to 0), or a very common PIN. */
export function isWeakPin(pin: string): boolean {
  const digits = [...pin].map(Number);
  const pairs = digits.slice(1).map((digit, index) => [digits[index], digit] as const);
  if (pairs.every(([a, b]) => a === b)) return true;
  if (pairs.every(([a, b]) => b === (a + 1) % 10)) return true;
  if (pairs.every(([a, b]) => b === (a + 9) % 10)) return true;
  return COMMON_PINS.has(pin);
}

export interface KioskPinProblems {
  pin?: string;
  confirmation?: string;
}

export function kioskPinProblems(pin: string, confirmation: string, workerCode: string): KioskPinProblems {
  if (!PIN_FORMAT.test(pin)) return { pin: 'Enter 4 to 8 digits.' };
  if (isWeakPin(pin)) return { pin: "Choose a PIN that's harder to guess. Avoid repeated digits and counting up or down." };
  if (pin === workerCode) return { pin: "Your PIN can't be the same as your worker number." };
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
