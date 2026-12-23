import { Children, isValidElement, type ReactNode } from 'react';

// "W-4" and "W-9": a form's name, which must never break at its hyphen
// ("W-" at the end of one line, "4" on the next).
const FORM_NAME = /(\bW-[49]\b)/;

/**
 * Keeps each form name in text on one line by wrapping it in a nowrap span.
 * The text itself doesn't change, so copying, searching and screen readers
 * still read "W-4". Elements pass through untouched.
 */
export function keepFormNames(node: ReactNode): ReactNode {
  if (typeof node === 'string') {
    if (!FORM_NAME.test(node)) return node;
    // One span around the whole text, so a flex button still sees one label.
    return <span>{node.split(FORM_NAME).map((part, index) => (
      index % 2 === 1 ? <span key={index} className="emp-nowrap">{part}</span> : part
    ))}</span>;
  }
  if (Array.isArray(node)) {
    return Children.map(node, (child) => (isValidElement(child) ? child : keepFormNames(child)));
  }
  return node;
}
