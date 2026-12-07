import type { ClipboardEvent } from 'react';

function unwrap(text: string): string {
  let value = text.trim();
  if (value.startsWith('<')) value = value.slice(1);
  if (value.endsWith('>')) value = value.slice(0, -1);
  return value.trim();
}

// A mailto link escapes characters such as "+" and "@"; only printable ASCII is decoded.
function decode(text: string): string {
  return text.replace(/%([0-9a-f]{2})/gi, (escaped, hex: string) => {
    const code = parseInt(hex, 16);
    return code >= 0x21 && code <= 0x7e ? String.fromCharCode(code) : escaped;
  });
}

// The address part of a mailto link, or its "to" field when the address part
// is empty ("mailto:?to=name@example.com").
function mailtoAddress(body: string): string {
  const queryStart = body.indexOf('?');
  let address = queryStart === -1 ? body : body.slice(0, queryStart);
  if (!address.trim() && queryStart !== -1) {
    const field = body.slice(queryStart + 1).split('&').map((pair) => pair.split('='))
      .find(([key]) => key.toLowerCase() === 'to');
    address = field ? field.slice(1).join('=') : '';
  }
  return unwrap(decode(address));
}

/**
 * The address alone from a pasted email: drops surrounding spaces, angle
 * brackets, a leading "mailto:" (any case) and a trailing "?subject=..." query;
 * a "mailto:?to=..." link gives its "to" address. Anything that isn't one plain
 * address is left for validation to reject. Case is kept; the server compares
 * addresses in lowercase. Matches the API's EmailInput.clean.
 */
export function cleanEmailInput(value: string): string {
  const text = unwrap(value);
  if (/^mailto:/i.test(text)) return mailtoAddress(text.replace(/^mailto:/i, ''));
  // The query starts after the domain, so a "?" before the "@" is kept.
  return unwrap(text.replace(/(@[^?]*)\?[\s\S]*$/, '$1'));
}

/**
 * Paste handler for an email field: once the browser has pasted, the field
 * keeps the cleaned address. Email inputs don't expose the text selection, so
 * the browser places the paste and this cleans the result.
 */
export function pasteCleanEmail(event: ClipboardEvent<HTMLInputElement>, setValue: (value: string) => void): void {
  const input = event.currentTarget;
  window.setTimeout(() => {
    const cleaned = cleanEmailInput(input.value);
    if (cleaned !== input.value) setValue(cleaned);
  }, 0);
}
