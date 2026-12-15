import { describe, expect, it } from 'vitest';
import { formatGuamInstant, readableSummary } from '@/lib/guam-instant';

describe('guam-instant', () => {
  it('shows an instant as Guam time and leaves anything unreadable alone', () => {
    expect(formatGuamInstant('2026-12-05T23:30:00Z')).toMatch(/^Dec 6, 9:30\sAM$/);
    expect(formatGuamInstant(null)).toBe('');
    expect(formatGuamInstant('not a time')).toBe('not a time');
  });

  it('replaces every ISO-8601 instant in a sentence', () => {
    const text = readableSummary('Correction 2: 2026-12-05T09:00:00.000000+10:00 to 2026-12-05T15:00:00+10:00 (locked period override)');
    expect(text).toMatch(/^Correction 2: Dec 5, 9:00\sAM to Dec 5, 3:00\sPM \(locked period override\)$/);
  });
});
