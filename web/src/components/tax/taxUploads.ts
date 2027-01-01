import { errorCode, validationMessage } from '@/lib/tax-practice';
import { ApiError } from '@/services/api';
import { taxPracticeApi, type TaxDocument } from '@/services/tax-practice';

/** The taxpayer's signed signature form is stored as Other, with this as its description. */
export const SIGNED_FORM_LABEL = 'Signed signature form (Form 8879)';

/** A failed upload, in plain English, with what to do next. */
export function uploadProblem(error: unknown): string {
  const code = errorCode(error);
  if (code === 'tax_document_file_invalid') return `${validationMessage(error, 'This file can’t be uploaded.')} Choose a PDF, image or office document up to 50 MB.`;
  if (code === 'tax_document_uploads_unavailable') return 'Uploads are paused because the virus scanner or document storage isn’t ready. Nothing was uploaded. Try again later.';
  if (code === 'tax_document_storage_unavailable') return 'Document storage is briefly unavailable. Nothing was uploaded. Try again in a few minutes.';
  if (error instanceof ApiError && error.status === 413) return 'This file is larger than 50 MB. Choose a smaller file or split it.';
  return `${validationMessage(error, 'The file couldn’t be uploaded.')} Nothing was uploaded.`;
}

async function fingerprint(file: File): Promise<string | undefined> {
  if (!globalThis.crypto?.subtle) return undefined;
  const hash = await crypto.subtle.digest('SHA-256', await file.arrayBuffer());
  return Array.from(new Uint8Array(hash), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

/**
 * The same file, if an upload whose answer never came did reach the return,
 * so trying again doesn't put it there twice. One that failed its virus check
 * doesn't count.
 */
export async function findUploaded(returnId: number, file: File): Promise<TaxDocument | undefined> {
  const checksum = await fingerprint(file);
  if (!checksum) return undefined;
  let after: number | null = null;
  do {
    const page = await taxPracticeApi.listDocuments(returnId, after ? { per_page: 100, after_id: after } : { per_page: 100 });
    const same = page.documents.find((document) => document.checksum_sha256 === checksum && document.scan_status !== 'infected');
    if (same) return same;
    after = page.nextAfterId;
  } while (after);
  return undefined;
}
