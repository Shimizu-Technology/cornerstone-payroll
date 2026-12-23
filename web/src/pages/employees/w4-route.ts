export type W4Route = 'link' | 'app' | null | undefined;

/**
 * How a W-4 invite reaches this person, for the review lists. Null when the server didn't say (an older API):
 * the list then makes no claim rather than guess.
 */
export function w4RouteLabel(route: W4Route): string | null {
  if (route === 'link') return 'Emailed link';
  if (route === 'app') return 'Employee app';
  return null;
}

/** The routes of a whole W-4 list: all emailed links, all app invites, a mix, or not known (empty or unreported). */
export function w4RouteSummary(routes: W4Route[]): 'link' | 'app' | 'mixed' | 'unknown' {
  if (routes.length === 0 || routes.some((route) => route !== 'link' && route !== 'app')) return 'unknown';
  if (routes.every((route) => route === 'link')) return 'link';
  if (routes.every((route) => route === 'app')) return 'app';
  return 'mixed';
}

/** One sentence for a review header saying how the invites go out, or null when the routes aren't known. */
export function w4RouteSentence(routes: W4Route[]): string | null {
  switch (w4RouteSummary(routes)) {
    case 'link': return 'Each gets an emailed link. They confirm a code sent to that email and sign, no login needed.';
    case 'app': return 'Each gets an invite to sign in the employee app.';
    case 'mixed': return 'The list shows who gets an emailed link and who signs in the employee app.';
    default: return null;
  }
}

/**
 * The routes in a review are a prediction: the send checks each person again, so the header says so wherever it
 * names a route.
 */
export const W4_ROUTE_RECHECK = 'This is checked again when you send, so anyone who starts or stops using the employee app '
  + 'before then gets the other kind of invite.';
