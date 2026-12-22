/** How a W-4 invite reaches this person, for the review lists. */
export function w4RouteLabel(route: 'link' | 'app' | null | undefined): string {
  return route === 'app' ? 'Employee app' : 'Emailed link';
}
