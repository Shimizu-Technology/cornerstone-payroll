// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { timeZoneLabel } from './timekeeping-cutoff';

describe('timeZoneLabel', () => {
  it('names the zone as it is at the time shown, on either side of a daylight-saving change', () => {
    expect(timeZoneLabel('America/New_York', '2027-03-09T17:00:00-05:00')).toBe('Eastern Standard Time');
    expect(timeZoneLabel('America/New_York', '2027-03-15T09:00:00-04:00')).toBe('Eastern Daylight Time');
    expect(timeZoneLabel('America/New_York', new Date('2027-11-08T12:00:00Z'))).toBe('Eastern Standard Time');
  });

  it('uses the generic zone name when no time is shown', () => {
    expect(timeZoneLabel('America/New_York')).toBe('Eastern Time');
  });

  it('keeps the plain Guam and Saipan names and reads unknown zones from their code', () => {
    expect(timeZoneLabel('Pacific/Guam', '2027-03-15T09:00:00+10:00')).toBe('Guam time (ChST)');
    expect(timeZoneLabel('Pacific/Saipan')).toBe('Saipan time (ChST)');
    expect(timeZoneLabel('Nowhere/Made_Up_City')).toBe('Made Up City time');
  });
});
