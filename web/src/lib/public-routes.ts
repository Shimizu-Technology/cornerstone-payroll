// Pages that must render for signed-out visitors without waiting for Clerk or
// the company context. Google's consent-screen review fetches the legal pages.
const PUBLIC_PATHS = new Set(['/', '/login', '/invite', '/privacy', '/terms', '/assisted-w4']);

export function isPublicPath(pathname: string): boolean {
  // React Router also matches "/privacy/", so ignore a trailing slash.
  const normalized = pathname.length > 1 ? pathname.replace(/\/+$/, '') : pathname;
  if (normalized === '/w9' || normalized.startsWith('/w9/')) return true;
  // Where a Payroll invitation lands, naming the invited login.
  if (/^\/login\/invite\/[1-9]\d*$/.test(normalized)) return true;
  return PUBLIC_PATHS.has(normalized);
}

/** The curated public Website templates, which mount outside the signed-in app. */
export function isPublicWebsitePath(pathname: string): boolean {
  return pathname === '/website-preview' || pathname.startsWith('/website-preview/');
}
