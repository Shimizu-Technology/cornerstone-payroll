import { advanceConfirmation, nextCheckNumberAdvanceFromError, nextCheckNumberChangedFromError, type NextCheckNumberAdvance } from './nextCheckNumberAdvance';
import type { PaymentSaveOptions } from '@/services/api';

export interface RecordLink {
  path: string;
  label: string;
}

/** The record that already uses a check number, as the server named it. */
export interface CheckNumberConflict {
  number: string;
  kind: string;
  /** A live check holds the number; otherwise it belongs to a voided or replaced check. */
  live: boolean;
  description: string;
  message: string;
  link: RecordLink | null;
  suggestedNumbers: string[];
}

export interface DuplicatePayment {
  id: number;
  check_number: string | null;
  description: string;
  amount: string;
  link: RecordLink;
}

/**
 * What the server asked instead of saving a payment. Nothing was saved.
 * - conflict: the number is used (blocked; shown with a link to the record).
 * - suggestion_changed: the suggested number went stale; the form asks again with the new one.
 * - duplicate: an active payment looks the same; Open it, or Create anyway with a reason.
 * - advance: the number moves the next check number; confirm first.
 */
export type PaymentSaveQuestion =
  | { kind: 'conflict'; message: string; conflict: CheckNumberConflict }
  | { kind: 'suggestion_changed'; message: string; seen: string; suggested: string }
  | { kind: 'duplicate'; message: string; existing: DuplicatePayment; matches: DuplicatePayment[]; token: string; askedAgain: boolean }
  | { kind: 'advance'; advance: NextCheckNumberAdvance };

function errorData(err: unknown): { status?: unknown; data: Record<string, unknown> } | null {
  if (typeof err !== 'object' || err === null) return null;
  const { status, data } = err as { status?: unknown; data?: unknown };
  if (typeof data !== 'object' || data === null) return null;
  return { status, data: data as Record<string, unknown> };
}

function link(value: unknown): RecordLink | null {
  if (typeof value !== 'object' || value === null) return null;
  const { path, label } = value as Record<string, unknown>;
  // Only in-app paths: never follow a link the server didn't build for this app.
  return typeof path === 'string' && path.startsWith('/') && !path.startsWith('//') && typeof label === 'string' ? { path, label } : null;
}

function duplicatePayment(value: unknown): DuplicatePayment | null {
  if (typeof value !== 'object' || value === null) return null;
  const raw = value as Record<string, unknown>;
  const existingLink = link(raw.link);
  if (typeof raw.id !== 'number' || !existingLink) return null;
  return {
    id: raw.id,
    check_number: typeof raw.check_number === 'string' ? raw.check_number : null,
    description: String(raw.description ?? ''),
    amount: String(raw.amount ?? ''),
    link: existingLink,
  };
}

/** The question a failed payment save carries, or null for an ordinary error. */
export function paymentSaveQuestionFromError(err: unknown): PaymentSaveQuestion | null {
  const advance = nextCheckNumberAdvanceFromError(err);
  if (advance) return { kind: 'advance', advance };

  const parsed = errorData(err);
  if (!parsed) return null;
  const { status, data } = parsed;
  const message = typeof data.error === 'string' ? data.error : '';

  if (status === 422 && data.code === 'check_number_conflict' && typeof data.conflict === 'object' && data.conflict) {
    const raw = data.conflict as Record<string, unknown>;
    return {
      kind: 'conflict',
      message,
      conflict: {
        number: String(raw.number ?? ''),
        kind: String(raw.kind ?? ''),
        live: raw.live === true,
        description: String(raw.description ?? ''),
        message: String(raw.message ?? message),
        link: link(raw.link),
        suggestedNumbers: Array.isArray(data.suggested_check_numbers)
          ? data.suggested_check_numbers.filter((number): number is string => typeof number === 'string' && /^[1-9]\d{0,6}$/.test(number))
          : [],
      },
    };
  }
  if (status === 409 && data.code === 'check_number_suggestion_changed' && typeof data.suggested_check_number === 'string') {
    return { kind: 'suggestion_changed', message, seen: String(data.seen_check_number ?? ''), suggested: data.suggested_check_number };
  }
  if (status === 409 && data.code === 'possible_duplicate_payment' && typeof data.existing === 'object' && data.existing) {
    const existing = duplicatePayment(data.existing);
    // Without its token an answer can't be bound to these matches: treat it as an ordinary error.
    if (!existing || typeof data.duplicate_token !== 'string' || !data.duplicate_token) return null;
    const matches = Array.isArray(data.matches)
      ? data.matches.map(duplicatePayment).filter((match): match is DuplicatePayment => match !== null)
      : [];
    return {
      kind: 'duplicate',
      message,
      existing,
      matches: matches.length > 0 ? matches : [existing],
      token: data.duplicate_token,
      askedAgain: data.asked_again === true,
    };
  }
  return null;
}

/**
 * The message for a save refused because the next check number changed
 * after the person confirmed moving it (409 next_check_number_changed), or
 * null. Nothing was saved, and the question and the confirmation it carried
 * no longer apply: the form drops both, so the next save starts fresh and
 * asks again against the current counter if it still needs to.
 */
export function counterChangedFromError(err: unknown): string | null {
  return nextCheckNumberChangedFromError(err)?.message ?? null;
}

/**
 * The answers a retry carries after the person answered question. A
 * duplicate answer carries the question's token, so the server saves only
 * when the matches shown (and the payment details they were found for) are
 * still the current ones; otherwise it asks again.
 */
export function answerOptions(question: PaymentSaveQuestion, previous: PaymentSaveOptions, reason?: string): PaymentSaveOptions {
  if (question.kind === 'advance') return { ...previous, ...advanceConfirmation(question.advance) };
  if (question.kind === 'duplicate' && reason?.trim()) {
    return { ...previous, duplicate_override_reason: reason.trim(), duplicate_override_token: question.token };
  }
  return previous;
}

/**
 * The answers to keep when the server asks a new question. A new duplicate
 * question replaces any earlier duplicate answer, which was about other
 * matches: it is never sent again.
 */
export function optionsForQuestion(question: PaymentSaveQuestion, options: PaymentSaveOptions): PaymentSaveOptions {
  if (question.kind !== 'duplicate') return options;
  const rest = { ...options };
  delete rest.duplicate_override_reason;
  delete rest.duplicate_override_token;
  return rest;
}

/** The suggested-number answer for a save: sent only when the person kept the suggestion. */
export function suggestionOption(checkNumber: string, suggested: string | null): PaymentSaveOptions {
  const number = checkNumber.trim();
  return suggested && number && number === suggested ? { suggested_check_number: suggested } : {};
}

/** The conflict a check-number save refusal carries, or null for other errors. */
export function checkNumberConflictFromError(err: unknown): CheckNumberConflict | null {
  const asked = paymentSaveQuestionFromError(err);
  return asked?.kind === 'conflict' ? asked.conflict : null;
}
