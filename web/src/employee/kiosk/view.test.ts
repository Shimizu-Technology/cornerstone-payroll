import { describe, expect, it } from 'vitest';
import { tilesPerPage } from './view';

describe('tilesPerPage (4.7)', () => {
  const base = { phone: false, shortPhone: false, leaving: false, notice: false };

  it('keeps 6 on tablets and 3 / 2 on phones upright', () => {
    expect(tilesPerPage(base)).toBe(6);
    expect(tilesPerPage({ ...base, phone: true })).toBe(3);
    expect(tilesPerPage({ ...base, phone: true, shortPhone: true })).toBe(2);
  });

  it('shows two rows of two on a phone turned sideways, one row under Safari\'s address bar', () => {
    expect(tilesPerPage({ ...base, compact: true })).toBe(4);
    expect(tilesPerPage({ ...base, compact: 'short' })).toBe(2);
  });

  it('gives a row to "I\'m going home now" sideways, never less than one full row', () => {
    expect(tilesPerPage({ ...base, compact: true, leaving: true })).toBe(2);
    // Two columns sideways: one row of two, never a lone tile beside an empty slot.
    expect(tilesPerPage({ ...base, compact: 'short', leaving: true })).toBe(2);
    expect(tilesPerPage({ ...base, leaving: true })).toBe(4);
    expect(tilesPerPage({ ...base, phone: true, shortPhone: true, leaving: true, notice: true })).toBe(1);
    // The notice sits in the other column sideways, so it takes no tiles.
    expect(tilesPerPage({ ...base, compact: true, notice: true })).toBe(4);
  });
});
