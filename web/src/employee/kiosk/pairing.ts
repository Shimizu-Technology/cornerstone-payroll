// Pairing-code input rules for Setup (kiosk spec 4.17). Pure, so they test without a DOM.

/** The server's pairing alphabet: no O, 0, I or 1 (kiosk_pin_verifier.rb:10). */
export const PAIRING_ALPHABET = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
export const PAIRING_CODE_LENGTH = 10;
/** The bad-character message stays this long, or until the code is complete (4.17, CU4-N4). */
export const BAD_CHAR_MS = 8_000;

const LOOKALIKE = /[O0I1]/;

/**
 * Uppercases and drops spaces and dashes, as the server does (kiosk_pin_verifier.rb:62–69), keeps
 * only pairing-alphabet characters, and names the first O, 0, I or 1 in what was typed.
 */
export function normalizePairingInput(raw: string): { code: string; bad: string | null } {
  const upper = raw.toUpperCase().replace(/[\s-]/g, '');
  const bad = LOOKALIKE.exec(upper)?.[0] ?? null;
  const code = [...upper].filter((c) => PAIRING_ALPHABET.includes(c)).join('').slice(0, PAIRING_CODE_LENGTH);
  return { code, bad };
}
