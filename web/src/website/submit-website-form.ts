import { trackedFetch } from '@/lib/tracked-fetch';
import type { WebsiteFormKind } from './types';

// Public form posts go straight to Rails without cookies or tokens. The API
// finds the site from the browser's Origin, so nothing here names a tenant.
export const PUBLIC_API_BASE = (import.meta.env.VITE_API_URL || '/api/v1').replace(/\/+$/, '');

export interface WebsiteFormValues {
  form_kind: WebsiteFormKind;
  name: string;
  email: string;
  phone?: string;
  business_name?: string;
  topic?: string;
  subject?: string;
  message?: string;
  entity_type?: string;
  tax_year?: string;
  preferred_contact?: string;
  services?: string[];
  source_path?: string;
  website_url?: string;
}

export type WebsiteFormResult =
  | { kind: 'received'; sensitiveDataRemoved: boolean }
  | { kind: 'invalid'; errors: Record<string, string> }
  | { kind: 'too_large' }
  | { kind: 'unavailable' };

/**
 * Sends one public form. A 413 means the message is too long to send. Anything
 * else other than a stored submission or field errors (network failure, 404,
 * 429, 503) comes back as unavailable, so the page can show the office's phone
 * and email instead.
 */
export async function submitWebsiteForm(values: WebsiteFormValues, apiBase: string = PUBLIC_API_BASE): Promise<WebsiteFormResult> {
  let response: Response;
  try {
    response = await trackedFetch(`${apiBase}/public/website_forms`, {
      method: 'POST',
      credentials: 'omit',
      headers: { 'Content-Type': 'application/json', Accept: 'application/json' },
      body: JSON.stringify(values),
    });
  } catch {
    return { kind: 'unavailable' };
  }

  const body = await response.json().catch(() => null) as { sensitive_data_removed?: unknown; errors?: unknown } | null;
  if (response.status === 413) return { kind: 'too_large' };
  if (response.status === 201) return { kind: 'received', sensitiveDataRemoved: body?.sensitive_data_removed === true };
  if (response.status === 422 && body && typeof body.errors === 'object' && body.errors !== null) {
    const errors = Object.fromEntries(
      Object.entries(body.errors as Record<string, unknown>).filter((entry): entry is [string, string] => typeof entry[1] === 'string'),
    );
    if (Object.keys(errors).length > 0) return { kind: 'invalid', errors };
  }
  return { kind: 'unavailable' };
}
