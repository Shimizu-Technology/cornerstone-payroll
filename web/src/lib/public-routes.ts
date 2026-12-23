// Pages that must render for signed-out visitors without waiting for Clerk or
// the company context. Google's consent-screen review fetches the legal pages.
const PUBLIC_PATHS = new Set(['/', '/login', '/invite', '/privacy', '/terms', '/assisted-w4']);

export function isPublicPath(pathname: string): boolean {
  // React Router also matches "/privacy/", so ignore a trailing slash.
  const normalized = pathname.length > 1 ? pathname.replace(/\/+$/, '') : pathname;
  // Where a Payroll invitation lands, naming the invited login.
  if (/^\/login\/invite\/[1-9]\d*$/.test(normalized)) return true;
  return PUBLIC_PATHS.has(normalized);
}

/**
 * The contractor's W-9 link page. It mounts outside the staff app so nothing a
 * staff browser remembers (a signed-in account or an active company) can
 * remount it and drop the one-time token it took from the link.
 */
export function isPublicW9Path(pathname: string): boolean {
  return pathname.replace(/\/+$/, '') === '/w9';
}

/**
 * A W-2 employee's emailed W-4 link page, isolated the same way as the W-9
 * link page (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md).
 */
export function isPublicW4Path(pathname: string): boolean {
  return pathname.replace(/\/+$/, '') === '/w4';
}

/** An emailed form link page (W-9 or W-4): no service worker or analytics. */
export function isPublicFormLinkPath(pathname: string): boolean {
  return isPublicW9Path(pathname) || isPublicW4Path(pathname);
}

/** Public Personal Tax Intake and Business Tax Inquiry at a site's root (#991). */
export function isPublicIntakePath(pathname: string): boolean {
  return pathname === '/intake' || pathname.startsWith('/intake/');
}

/**
 * The public Website surface, which mounts outside the signed-in app with no
 * service worker or analytics: the curated templates and the intake forms.
 */
export function isPublicWebsitePath(pathname: string): boolean {
  return pathname === '/website-preview' || pathname.startsWith('/website-preview/') || isPublicIntakePath(pathname);
}
