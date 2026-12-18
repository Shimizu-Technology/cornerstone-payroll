import type { NonEmployeeCheck } from '@/types';

/**
 * What a page shows for a standalone check it acts on: the number and the
 * saved version. Print, check PDFs, Mark Printed and edits send it back, and
 * the server refuses (409 check_changed) if either moved since.
 */
export type ReviewedCheck = Pick<NonEmployeeCheck, 'id' | 'check_number' | 'version'>;

/** One check the server found changed since it was reviewed. */
export interface ChangedCheck {
  id: number;
  shown_number: string | null;
  current_number: string | null;
}

/** The checks named by a 409 check_changed answer, or null for any other error. */
export function changedChecksFromError(error: unknown): ChangedCheck[] | null {
  const status = (error as { status?: unknown } | null)?.status;
  const data = (error as { data?: unknown } | null)?.data as { code?: unknown; changed?: unknown } | undefined;
  if (status !== 409 || data?.code !== 'check_changed') return null;
  if (!Array.isArray(data.changed)) return [];
  return data.changed.flatMap((entry) => {
    const row = entry as Partial<ChangedCheck> | null;
    if (!row || typeof row.id !== 'number') return [];
    return [{
      id: row.id,
      shown_number: typeof row.shown_number === 'string' && row.shown_number ? row.shown_number : null,
      current_number: typeof row.current_number === 'string' && row.current_number ? row.current_number : null,
    }];
  });
}

function describe(check: ChangedCheck): string {
  const { shown_number: shown, current_number: current } = check;
  if (shown && current && shown !== current) return `check #${shown} (now #${current})`;
  if (shown && !current) return `check #${shown} (its number was cleared)`;
  if (shown) return `check #${shown}`;
  if (current) return `check #${current}`;
  return 'a check without a number';
}

function list(items: string[]): string {
  if (items.length <= 1) return items[0] ?? '';
  return `${items.slice(0, -1).join(', ')} and ${items[items.length - 1]}`;
}

/**
 * The sentence shown after a check_changed refusal, once the list has been
 * reloaded: which checks changed and that nothing was done.
 * nothingDone: "marked printed", "printed", "saved".
 */
export function checkChangedMessage(changed: ChangedCheck[], nothingDone: string): string {
  const names = [...new Set(changed.map(describe))];
  const named = list(names) || 'a check';
  const subject = named.charAt(0).toUpperCase() + named.slice(1);
  const pronoun = names.length > 1 ? 'them' : 'it';
  return `${subject} changed after you reviewed ${pronoun}, so nothing was ${nothingDone}. The list now shows what is saved; check ${pronoun} again.`;
}
