/** @vitest-environment node */
import { describe, expect, it } from 'vitest';
import { normalizePairingInput, PAIRING_ALPHABET } from './pairing';

describe('normalizePairingInput (4.17)', () => {
  it('uppercases and ignores spaces and dashes, like the server', () => {
    expect(normalizePairingInput('kx7m9-p2q4w')).toEqual({ code: 'KX7M9P2Q4W', bad: null });
    expect(normalizePairingInput(' KX7 M9 - P2Q 4W ')).toEqual({ code: 'KX7M9P2Q4W', bad: null });
  });

  it.each(['O', '0', 'I', '1'])('names %s and leaves it out of the code', (char) => {
    expect(normalizePairingInput(`KX7${char}`)).toEqual({ code: 'KX7', bad: char });
  });

  it('names a lowercase o or i as the capital it becomes', () => {
    expect(normalizePairingInput('kxo').bad).toBe('O');
    expect(normalizePairingInput('kxi').bad).toBe('I');
  });

  it('stops at 10 characters and keeps only the pairing alphabet', () => {
    expect(normalizePairingInput('KX7M9P2Q4WZZZ').code).toBe('KX7M9P2Q4W');
    expect(normalizePairingInput('K!X?7').code).toBe('KX7');
    expect([...PAIRING_ALPHABET].some((c) => 'O0I1'.includes(c))).toBe(false);
  });
});
