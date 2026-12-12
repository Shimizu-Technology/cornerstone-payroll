import { emptyIntake, INTAKE_STEPS, type IntakeStep, type IntakeValues } from './tax-intake-fields';

// Back and reload resilience for Public Personal Tax Intake (#991, UX-05).
// Only the tab's sessionStorage, never localStorage, and never birth dates,
// bank numbers, the submission id or the upload token. Kiosk mode keeps
// nothing at all.

export const INTAKE_DRAFT_KEY = 'public-tax-intake:draft';
/** Set once the answers are sent, so a reload says so instead of offering a second copy. */
export const INTAKE_SENT_KEY = 'public-tax-intake:sent';

const SENSITIVE_FIELDS = ['date_of_birth', 'spouse_dob', 'bank_routing_number', 'bank_account_number', 'bank_account_type'] as const;

export interface IntakeDraft {
  step: IntakeStep;
  values: IntakeValues;
}

type DraftStore = Pick<Storage, 'getItem' | 'setItem' | 'removeItem'>;

function store(): DraftStore | null {
  try {
    return globalThis.sessionStorage ?? null;
  } catch {
    return null;
  }
}

/** The answers without anything sensitive: birth dates and bank details are typed again after a reload. */
export function safeDraftValues(values: IntakeValues): IntakeValues {
  const safe = { ...values, dependents: values.dependents.map((dependent) => ({ ...dependent, date_of_birth: '' })) };
  SENSITIVE_FIELDS.forEach((field) => { safe[field] = '' as never; });
  return { ...safe, wants_direct_deposit: false };
}

export function saveIntakeDraft(draft: IntakeDraft, storage: DraftStore | null = store()): void {
  try {
    storage?.setItem(INTAKE_DRAFT_KEY, JSON.stringify({ step: draft.step, values: safeDraftValues(draft.values) }));
  } catch {
    // A full or blocked store only loses the reload convenience.
  }
}

export function readIntakeDraft(storage: DraftStore | null = store()): IntakeDraft | null {
  try {
    const raw = storage?.getItem(INTAKE_DRAFT_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<IntakeDraft>;
    const step = INTAKE_STEPS.find(([key]) => key === parsed.step)?.[0];
    if (!step || !parsed.values || typeof parsed.values !== 'object') return null;
    const base = emptyIntake();
    const values = Object.fromEntries(Object.entries(base).map(([key, fallback]) => {
      const saved = (parsed.values as unknown as Record<string, unknown>)[key];
      return [key, typeof saved === typeof fallback && Array.isArray(saved) === Array.isArray(fallback) ? saved : fallback];
    })) as unknown as IntakeValues;
    values.dependents = values.dependents
      .filter((item) => item && typeof item === 'object')
      .slice(0, 10)
      .map((item) => ({ name: String(item.name ?? ''), relationship: String(item.relationship ?? ''), date_of_birth: '' }));
    return { step, values: safeDraftValues(values) };
  } catch {
    return null;
  }
}

export function markIntakeSent(storage: DraftStore | null = store()): void {
  try {
    storage?.removeItem(INTAKE_DRAFT_KEY);
    storage?.setItem(INTAKE_SENT_KEY, '1');
  } catch {
    // Nothing else to do.
  }
}

export function intakeWasSent(storage: DraftStore | null = store()): boolean {
  try {
    return storage?.getItem(INTAKE_SENT_KEY) === '1';
  } catch {
    return false;
  }
}

/** Removes everything this form ever stored in the tab. */
export function clearIntakeStorage(storage: DraftStore | null = store()): void {
  try {
    storage?.removeItem(INTAKE_DRAFT_KEY);
    storage?.removeItem(INTAKE_SENT_KEY);
  } catch {
    // Nothing else to do.
  }
}
