import { companiesApi, type CompanyListResponse } from '@/services/api';

/**
 * The client list read at sign-in, sent beside /auth/me instead of after it.
 *
 * The read carries the same token as /auth/me, so the server checks it the
 * same way (and refuses it the same way). Nothing uses the answer until
 * /auth/me confirms that token belongs to a Payroll user: CompanyProvider
 * takes it only for that confirmed user, and any failed, refused or
 * signed-out /auth/me drops it.
 */
type EarlyCompanyList = { token: string | null; userId: number | null; promise: Promise<CompanyListResponse> };

let early: EarlyCompanyList | null = null;

export function startEarlyCompanyList(token: string | null): void {
  // Silent: a refusal (second step needed, maintenance) is reported by /auth/me, never by this read.
  const options = { notifyMaintenance: false, notifyMfa: false, ...(token === null ? {} : { authToken: token }) };
  const promise = Promise.resolve().then(() => companiesApi.list(undefined, options));
  // A refusal here is answered by /auth/me; CompanyProvider reads again if it still needs the list.
  promise.catch(() => undefined);
  early = { token, userId: null, promise };
}

/** /auth/me answered this token with this user: the list may now be used for them. */
export function confirmEarlyCompanyList(token: string | null, userId: number): void {
  if (early && early.token === token) early.userId = userId;
  else early = null;
}

export function dropEarlyCompanyList(): void {
  early = null;
}

/** The confirmed list for this user, once. Anything else is dropped. */
export function takeEarlyCompanyList(userId: number): Promise<CompanyListResponse> | null {
  const taken = early;
  early = null;
  return taken && taken.userId === userId ? taken.promise : null;
}
