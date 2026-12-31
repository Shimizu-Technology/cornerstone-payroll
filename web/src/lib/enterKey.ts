import type { KeyboardEvent } from 'react';

/**
 * For a form that sends something to another person: Enter in a box, a tick
 * or a dropdown stays there instead of sending the form (on Windows a
 * dropdown does that too). Only its Send button sends.
 */
export function enterNeverSends(event: KeyboardEvent<HTMLFormElement>): void {
  if (event.key !== 'Enter' || !(event.target instanceof Element)) return;
  if (event.target.matches('select, input:not([type="submit"], [type="button"], [type="reset"], [type="file"])')) event.preventDefault();
}
