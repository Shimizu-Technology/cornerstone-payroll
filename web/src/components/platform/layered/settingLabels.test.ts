import { describe, expect, it } from 'vitest';
import { settingValueLabel } from './settingLabels';

describe('settingValueLabel', () => {
  it('names the payday settings in plain English', () => {
    expect(settingValueLabel('payday.non_business_day_rule', 'no_shift')).toBe('Keep the scheduled date');
    expect(settingValueLabel('payday.non_business_day_rule', 'keep_in_calendar_year'))
      .toBe('Previous business day, keeping the pay count in the calendar year (recommended)');
    expect(settingValueLabel('payday.calendar', 'fed_and_guam')).toBe('Federal Reserve and Guam holidays');
    expect(settingValueLabel('payday.calendar', 'fed_only')).toBe('Federal Reserve holidays only');
  });
});
