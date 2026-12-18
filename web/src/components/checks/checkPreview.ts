import type { NonEmployeeCheck } from '@/types';

type PreviewableCheck = Pick<NonEmployeeCheck, 'check_number' | 'voided' | 'caught_up' | 'paid_at'>;

// No check without a number has a printable face, paid or not: the server
// refuses its PDF. A check recorded through the paper-check catch-up is the
// exception: its preview is stamped HISTORICAL RECORD / NOT NEGOTIABLE.
export function hasNoCheckToPreview(check: PreviewableCheck) {
  return !check.check_number && !check.voided && !check.caught_up;
}

export function previewBlockedReason(check: PreviewableCheck) {
  if (!hasNoCheckToPreview(check)) return undefined;
  return check.paid_at ? 'Paid without a check number, so there is no check to preview' : 'Add a check number before previewing or printing';
}
