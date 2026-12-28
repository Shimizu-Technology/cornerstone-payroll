// Where the one-page new invoice keeps what's being written, so a reload or
// Back finds it. It names the signed-in person, the organization and the book,
// so another sign-in never reads it, and its prefix is in
// STAFF_DRAFT_STORAGE_PREFIXES (services/api.ts), so signing out clears it.
export const INVOICE_NEW_STORAGE_PREFIX = 'invoice-new:';

export function invoiceNewStorageKey(userId: number | null | undefined, organizationId: number | null | undefined, bookId: number): string {
  return `${INVOICE_NEW_STORAGE_PREFIX}${userId ?? 'me'}:${organizationId ?? 'own'}:${bookId}`;
}
