// The front-desk tablet code (#1531). A Tax admin makes one in Tax Practice
// settings and pastes it once on the office tablet's front-desk intake page.
// It is device setup, not anyone's answers, so it lives in this browser's
// localStorage until someone removes it. Submissions from the tablet send it,
// and the API counts them against the office's front-desk limit instead of
// the anonymous per-address limit. A missing or stale code only means the
// ordinary limit.

export const FRONT_DESK_CODE_KEY = 'public-tax-intake:front-desk-code';
export const FRONT_DESK_CODE_HEADER = 'X-Tax-Intake-Office-Token';
const MAX_LENGTH = 1024;

type CodeStore = Pick<Storage, 'getItem' | 'setItem' | 'removeItem'>;

function store(): CodeStore | null {
  try {
    return globalThis.localStorage ?? null;
  } catch {
    return null;
  }
}

/** The code with surrounding spaces removed, or null if it can't be one. */
export function normalizeFrontDeskCode(value: string): string | null {
  const code = value.trim();
  return code.length > 0 && code.length <= MAX_LENGTH && !/\s/.test(code) ? code : null;
}

export function readFrontDeskCode(storage: CodeStore | null = store()): string | null {
  try {
    const saved = storage?.getItem(FRONT_DESK_CODE_KEY);
    return saved ? normalizeFrontDeskCode(saved) : null;
  } catch {
    return null;
  }
}

/** False when the browser won't keep it (private mode, storage off). */
export function saveFrontDeskCode(code: string, storage: CodeStore | null = store()): boolean {
  try {
    if (!storage) return false;
    storage.setItem(FRONT_DESK_CODE_KEY, code);
    return storage.getItem(FRONT_DESK_CODE_KEY) === code;
  } catch {
    return false;
  }
}

export function clearFrontDeskCode(storage: CodeStore | null = store()): void {
  try {
    storage?.removeItem(FRONT_DESK_CODE_KEY);
  } catch {
    // Nothing else to do.
  }
}
