import { trackedFetch } from '@/lib/tracked-fetch';
import { PUBLIC_API_BASE } from './submit-website-form';
import { FRONT_DESK_CODE_HEADER } from './front-desk-code';

// Public Personal Tax Intake (#991) posts go straight to Rails without cookies
// or a sign-in. The API finds the firm from the browser's Origin, and answers
// with the submission id and a 24-hour upload token bound to it. Neither is
// ever written to storage: they live only in the page's memory.

export const UPLOAD_TOKEN_HEADER = 'X-Tax-Intake-Upload-Token';

export interface UploadLimits {
  max_files: number;
  max_total_bytes: number;
  max_file_bytes: number;
  allowed_content_types: string[];
  files_remaining: number;
  bytes_remaining: number;
}

/** The anonymous caps (15 files, 100 MB in all, 25 MB each) until the API sends its own. */
export const DEFAULT_UPLOAD_LIMITS: UploadLimits = {
  max_files: 15,
  max_total_bytes: 100 * 1024 * 1024,
  max_file_bytes: 25 * 1024 * 1024,
  allowed_content_types: ['application/pdf', 'image/png', 'image/jpeg'],
  files_remaining: 15,
  bytes_remaining: 100 * 1024 * 1024,
};

export interface IntakeReceipt {
  submissionId: string;
  uploadToken: string;
  uploadLimits: UploadLimits;
}

export type IntakeSubmitResult =
  | { kind: 'received'; receipt: IntakeReceipt }
  | { kind: 'invalid'; fields: string[] }
  | { kind: 'too_large' }
  | { kind: 'unavailable' };

export interface UploadedDocument {
  id: number;
  filename: string;
  byte_size: number;
  category: string;
  scan_status: string;
}

export type IntakeUploadResult =
  | { kind: 'uploaded'; document: UploadedDocument; limits: UploadLimits }
  | { kind: 'limit'; limits: UploadLimits | null }
  | { kind: 'rejected'; message: string }
  | { kind: 'closed' }
  | { kind: 'unavailable' };

function readLimits(value: unknown): UploadLimits | null {
  if (!value || typeof value !== 'object') return null;
  const limits = value as Partial<UploadLimits>;
  const numbers = [limits.max_files, limits.max_total_bytes, limits.max_file_bytes, limits.files_remaining, limits.bytes_remaining];
  if (!numbers.every((number) => typeof number === 'number' && Number.isFinite(number))) return null;
  return {
    ...DEFAULT_UPLOAD_LIMITS,
    ...limits,
    allowed_content_types: Array.isArray(limits.allowed_content_types) ? limits.allowed_content_types.map(String) : DEFAULT_UPLOAD_LIMITS.allowed_content_types,
  } as UploadLimits;
}

/**
 * Sends the questionnaire. Field errors come back as field names only (never
 * values). A 413 means the answers are too long; anything else other than a
 * stored submission (network failure, 403, 404, 429, 503) is unavailable, so
 * the page shows the office's phone and email instead.
 */
/** frontDeskCode: the office tablet's code (front-desk-code.ts), sent only from front-desk mode. */
export async function submitTaxIntake(
  payload: Record<string, unknown>, signal?: AbortSignal, apiBase: string = PUBLIC_API_BASE, frontDeskCode: string | null = null,
): Promise<IntakeSubmitResult> {
  const headers: Record<string, string> = { 'Content-Type': 'application/json', Accept: 'application/json' };
  if (frontDeskCode) headers[FRONT_DESK_CODE_HEADER] = frontDeskCode;
  let response: Response;
  try {
    response = await trackedFetch(`${apiBase}/public/tax_intake/submissions`, {
      method: 'POST',
      credentials: 'omit',
      headers,
      body: JSON.stringify({ submission: payload }),
      signal,
    });
  } catch {
    return { kind: 'unavailable' };
  }

  const body = await response.json().catch(() => null) as { submission?: Record<string, unknown>; fields?: unknown } | null;
  if (response.status === 413) return { kind: 'too_large' };
  if (response.status === 201 && body?.submission) {
    const { id, upload_token: token, upload_limits: limits } = body.submission;
    if (typeof id === 'string' && typeof token === 'string') {
      return { kind: 'received', receipt: { submissionId: id, uploadToken: token, uploadLimits: readLimits(limits) ?? DEFAULT_UPLOAD_LIMITS } };
    }
  }
  if (response.status === 422 && Array.isArray(body?.fields)) {
    const fields = body.fields.filter((field): field is string => typeof field === 'string');
    if (fields.length > 0) return { kind: 'invalid', fields };
  }
  return { kind: 'unavailable' };
}

/** Uploads one supporting document with the submission's token. */
export async function uploadIntakeDocument(
  receipt: Pick<IntakeReceipt, 'submissionId' | 'uploadToken'>,
  file: File,
  category: string,
  signal?: AbortSignal,
  apiBase: string = PUBLIC_API_BASE,
): Promise<IntakeUploadResult> {
  const form = new FormData();
  form.append('file', file);
  form.append('category', category);
  let response: Response;
  try {
    response = await trackedFetch(`${apiBase}/public/tax_intake/submissions/${encodeURIComponent(receipt.submissionId)}/documents`, {
      method: 'POST',
      credentials: 'omit',
      headers: { Accept: 'application/json', [UPLOAD_TOKEN_HEADER]: receipt.uploadToken },
      body: form,
      signal,
    });
  } catch {
    return { kind: 'unavailable' };
  }

  const body = await response.json().catch(() => null) as { document?: UploadedDocument; upload_limits?: unknown; code?: unknown; error?: unknown } | null;
  if (response.status === 201 && body?.document) {
    return { kind: 'uploaded', document: body.document, limits: readLimits(body.upload_limits) ?? DEFAULT_UPLOAD_LIMITS };
  }
  if (response.status === 422 && body?.code === 'tax_intake_upload_limit') return { kind: 'limit', limits: readLimits(body.upload_limits) };
  if (response.status === 413) return { kind: 'rejected', message: 'This file is too large. Each file can be up to 25 MB.' };
  if (response.status === 422) {
    const message = typeof body?.error === 'string' && body.error.startsWith('The file') ? `${body.error}.`.replace(/\.\.$/, '.') : 'This file couldn’t be accepted. Use a PDF, PNG, or JPEG.';
    return { kind: 'rejected', message };
  }
  if (response.status === 403 || response.status === 404) return { kind: 'closed' };
  return { kind: 'unavailable' };
}
