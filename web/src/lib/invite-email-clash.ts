import { ApiError } from '@/services/api';

/** The person in this firm who already has the address, when the server could name them. */
export interface ExistingLogin { id: number; name: string | null; email: string }

/**
 * An invite the server refused because the address already has a login
 * (codes email_in_use and email_unavailable). email_in_use names someone
 * this admin manages, so the form can link to them; email_unavailable is the
 * same neutral answer for everyone else.
 */
export function inviteEmailClash(err: unknown): { message: string; existing: ExistingLogin | null } | null {
  if (!(err instanceof ApiError) || !err.data || typeof err.data !== 'object') return null;
  const body = err.data as { code?: unknown; error?: unknown; existing_user?: unknown };
  if (body.code !== 'email_in_use' && body.code !== 'email_unavailable') return null;
  const message = typeof body.error === 'string' && body.error ? body.error : 'This email can’t be invited right now. Try another email or contact support.';
  const raw = body.existing_user as Partial<ExistingLogin> | undefined;
  const existing = body.code === 'email_in_use' && raw && typeof raw.id === 'number' && typeof raw.email === 'string'
    ? { id: raw.id, name: typeof raw.name === 'string' ? raw.name : null, email: raw.email }
    : null;
  return { message, existing };
}

/** Where Users & access opens with that person in view. */
export function existingLoginHref(existing: ExistingLogin): string {
  return `/settings/users?person=${existing.id}`;
}
