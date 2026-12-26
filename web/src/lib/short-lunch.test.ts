import { describe, expect, it } from 'vitest';
import { shortLunchNoteText } from './short-lunch';

describe('shortLunchNoteText', () => {
  it('says how long the lunch was in whole minutes and what to do', () => {
    expect(shortLunchNoteText({ duration_seconds: 720, label: 'Lunch' }))
      .toBe("Short lunch: 12 minutes. It's unpaid. If they kept working or it was just a quick break, mark it paid.");
    expect(shortLunchNoteText({ duration_seconds: 1199, label: 'Lunch' })).toMatch(/^Short lunch: 19 minutes\./);
    expect(shortLunchNoteText({ duration_seconds: 60, label: 'Lunch' })).toMatch(/^Short lunch: 1 minute\./);
    expect(shortLunchNoteText({ duration_seconds: 0, label: 'Lunch' })).toMatch(/^Short lunch: less than a minute\./);
    expect(shortLunchNoteText({ duration_seconds: 59, label: 'Lunch' })).toMatch(/^Short lunch: less than a minute\./);
  });

  it("doesn't tell someone to mark it paid when they can't", () => {
    expect(shortLunchNoteText({ duration_seconds: 720, label: 'Lunch' }, false)).toBe("Short lunch: 12 minutes. It's unpaid.");
  });

  it("uses the company's name for the break", () => {
    expect(shortLunchNoteText({ duration_seconds: 600, label: 'Dinner' })).toMatch(/^Short dinner: 10 minutes\./);
  });
});
