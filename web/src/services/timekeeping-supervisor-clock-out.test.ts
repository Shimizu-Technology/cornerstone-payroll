// @vitest-environment jsdom
import { describe, expect, it } from 'vitest';
import { breakRulesFrom, openBreakNote, type ClockOutTarget } from './timekeeping-supervisor-clock-out';

const rules = { longBreakLimits: { unpaid_meal: 5400, paid_rest: 1800, on_duty_meal: 5400 }, mealReliefQuestion: false };
const target = (openBreak: ClockOutTarget['openBreak'], breakRules: ClockOutTarget['breakRules'] = rules): ClockOutTarget => ({
  employeeId: 1, name: 'Riley Tan', shiftId: '9', clockedInAt: '2026-12-16T08:00:00+10:00', openBreak, breakRules,
});
const lunch = { type: 'unpaid_meal', label: 'Lunch', startedAt: '2026-12-16T12:00:00+10:00' };

describe('openBreakNote: what a clock-out does to a break still open', () => {
  it('says nothing when no break is open', () => {
    expect(openBreakNote(target(null), '2026-12-16T13:00:00+10:00')).toBeNull();
  });

  it('closes a lunch unpaid at any length up to the limit', () => {
    expect(openBreakNote(target(lunch), '2026-12-16T12:05:00+10:00')).toBe('Their lunch wasn’t ended. It ends at the same time and isn’t paid.');
    expect(openBreakNote(target(lunch), '2026-12-16T13:30:00+10:00')).toBe('Their lunch wasn’t ended. It ends at the same time and isn’t paid.');
  });

  it('keeps a lunch over the limit paid until a reviewer checks it', () => {
    expect(openBreakNote(target(lunch), '2026-12-16T13:30:01+10:00')).toBe(
      'Their lunch wasn’t ended. It ends at the same time. At 1\u00a0h 31\u00a0min it’s over the company’s 1\u00a0h 30\u00a0min limit, so it stays paid until a reviewer checks it in Review shifts.',
    );
  });

  it('keeps a short break paid, and uses the company’s own limit for it', () => {
    const rest = { type: 'paid_rest', label: null, startedAt: '2026-12-16T10:00:00+10:00' };
    expect(openBreakNote(target(rest), '2026-12-16T10:10:00+10:00')).toBe('Their short break wasn’t ended. It ends at the same time and is paid.');
    expect(openBreakNote(target(rest), '2026-12-16T10:45:00+10:00')).toContain('At 45\u00a0min it’s over the company’s 30\u00a0min limit');
  });

  it('keeps an unanswered lunch paid where the company asks the lunch question', () => {
    expect(openBreakNote(target(lunch, { ...rules, mealReliefQuestion: true }), '2026-12-16T12:30:00+10:00')).toBe(
      'Their lunch wasn’t ended. It ends at the same time and stays paid: this company asks workers whether they worked through lunch, and nobody has answered.',
    );
  });

  it('gives the rule in general words when the company’s limits didn’t load', () => {
    expect(openBreakNote(target(lunch, null), '2026-12-16T12:30:00+10:00')).toBe(
      'Their lunch wasn’t ended. It ends at the same time. It isn’t paid, unless it runs past the company’s long-break limit or the company asks workers whether they worked through lunch: then it stays paid.',
    );
  });

  it('reads the limits from Who’s working, or nothing when they are missing', () => {
    expect(breakRulesFrom({ long_break_limits: { unpaid_meal: 3600 }, meal_relief_question: true })).toEqual({
      longBreakLimits: { unpaid_meal: 3600 }, mealReliefQuestion: true,
    });
    expect(breakRulesFrom({})).toBeNull();
    expect(breakRulesFrom(null)).toBeNull();
  });
});
