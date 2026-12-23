/**
 * The built-in break names the worker's Phone and Kiosk use, shared by the staff and supervisor
 * screens (Today, Review shifts) so everyone reads the same words (WG-Fix-2).
 */
export const BUILT_IN_BREAK_NAMES: Record<string, string> = {
  unpaid_meal: 'Lunch',
  meal: 'Lunch',
  on_duty_meal: 'On-duty meal',
  paid_rest: 'Short break',
  rest: 'Short break',
};

/** A break's name: the company's configured name when it has one, else the built-in word, else `fallback`. */
export function breakDisplayName(breakType: string | null | undefined, configuredName: string | null | undefined, fallback: string): string {
  const configured = configuredName?.trim();
  if (configured) return configured;
  return (breakType && BUILT_IN_BREAK_NAMES[breakType]) || fallback;
}
