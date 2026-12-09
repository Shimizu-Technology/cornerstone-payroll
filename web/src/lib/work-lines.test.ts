import { describe, expect, it } from 'vitest';
import {
  applyLinePatch, categoriesForClient, checkLines, draftFromSaved, draftMinutes, durationLabel, missingDetails, newDraftLine, parseSavedLine, periodLabel,
  periodOptionGroups, toApiLine, usableLine, usableLines,
  type WorkChoiceCatalog, type WorkRules,
} from './work-lines';

const catalog: WorkChoiceCatalog = {
  clients: [
    { id: '1', name: 'Internal – Cornerstone', internal: true },
    { id: '2', name: 'Alpha Co', internal: false },
  ],
  categories: [
    { id: '10', name: 'Bookkeeping', internal: false, hasActiveTasks: true },
    { id: '11', name: 'Meetings with Dafne', internal: true, hasActiveTasks: false },
  ],
  tasks: [{ id: '20', categoryId: '10', name: 'Bank reconciliation' }],
};
const rules: WorkRules = { requiredFrom: '2026-12-07', taskRequired: true };

describe('required work details', () => {
  it('needs nothing before the required date and a client and category from it', () => {
    const blank = newDraftLine({ minutes: '30' });
    expect(missingDetails(blank, catalog, rules, '2026-12-06')).toEqual([]);
    expect(missingDetails(blank, catalog, rules, '2026-12-07')).toEqual(['client', 'category']);
    expect(missingDetails(blank, catalog, { requiredFrom: null, taskRequired: true }, '2026-12-07')).toEqual([]);
  });

  it('needs a task only when the setting is on and the category has active tasks', () => {
    const bookkeeping = newDraftLine({ minutes: '30', clientId: '2', categoryId: '10' });
    const meeting = newDraftLine({ minutes: '30', clientId: '1', categoryId: '11' });
    expect(missingDetails(bookkeeping, catalog, rules, '2026-12-07')).toEqual(['task']);
    expect(missingDetails({ ...bookkeeping, taskId: '20' }, catalog, rules, '2026-12-07')).toEqual([]);
    expect(missingDetails(meeting, catalog, rules, '2026-12-07')).toEqual([]);
    expect(missingDetails(bookkeeping, catalog, { ...rules, taskRequired: false }, '2026-12-07')).toEqual([]);
  });

  it('offers the internal client only internal categories, as Tax does', () => {
    expect(categoriesForClient(catalog, '1').map((row) => row.name)).toEqual(['Meetings with Dafne']);
    expect(categoriesForClient(catalog, '2').map((row) => row.name)).toEqual(['Bookkeeping']);
  });
});

describe('checking lines before a save', () => {
  it('makes a split add up to the session exactly', () => {
    const lines = [newDraftLine({ hours: '2', minutes: '30', clientId: '2', categoryId: '10', taskId: '20' }), newDraftLine({ minutes: '45', clientId: '1', categoryId: '11' })];
    const short = checkLines(lines, { catalog, rules, workDate: '2026-12-07', targetMinutes: 240 });
    expect(short).toMatchObject({ totalMinutes: 195, remainingMinutes: 45, ok: false });
    const exact = checkLines([lines[0], { ...lines[1], hours: '1', minutes: '30' }], { catalog, rules, workDate: '2026-12-07', targetMinutes: 240 });
    expect(exact).toMatchObject({ totalMinutes: 240, remainingMinutes: 0, ok: true, problems: {} });
  });

  it('names each line that misses a detail or a valid time', () => {
    const lines = [newDraftLine({ minutes: '30' }), newDraftLine({ minutes: '0', clientId: '2', categoryId: '10', taskId: '20' })];
    const result = checkLines(lines, { catalog, rules, workDate: '2026-12-07', targetMinutes: null });
    expect(result.problems[lines[0].key]).toBe('Needs a client and a category.');
    expect(result.problems[lines[1].key]).toBe('Enter between 1 minute and 24 hours.');
    expect(result.ok).toBe(false);
  });

  it('accepts only whole hours and minutes', () => {
    expect(draftMinutes({ hours: '1', minutes: '15' })).toBe(75);
    expect(draftMinutes({ hours: '1.5', minutes: '' })).toBeNull();
    expect(draftMinutes({ hours: '', minutes: '75' })).toBeNull();
    expect(draftMinutes({ hours: '25', minutes: '' })).toBeNull();
  });
});

describe('service periods', () => {
  it('offers months, quarters and years around the work date with readable labels', () => {
    const groups = periodOptionGroups('2026-12-07');
    expect(groups.map((group) => group.label)).toEqual(['Months', 'Quarters', 'Years']);
    expect(groups[0].options[0]).toEqual({ value: 'month:2027-01-01', label: 'January 2027' });
    expect(groups[0].options.map((option) => option.value)).toContain('month:2026-11-01');
    expect(groups[1].options.map((option) => option.label)).toContain('4th Quarter 2026');
    expect(groups[2].options.map((option) => option.value)).toEqual(['year:2027-01-01', 'year:2026-01-01', 'year:2025-01-01', 'year:2024-01-01']);
    expect(periodLabel('quarter', '2026-07-01')).toBe('3rd Quarter 2026');
  });

  it('keeps an older saved period at the top of its group', () => {
    expect(periodOptionGroups('2026-12-07', 'month:2020-03-01')[0].options[0]).toEqual({ value: 'month:2020-03-01', label: 'March 2020' });
  });

  it('sends the period as its type and first day, and blanks as null', () => {
    const line = newDraftLine({ hours: '1', clientId: '2', categoryId: '10', period: 'quarter:2026-10-01', description: '  Q4 review ' });
    expect(toApiLine(line)).toEqual({
      minutes: 60, client_id: '2', category_id: '10', task_id: null, period_type: 'quarter', period_start: '2026-10-01', description: 'Q4 review',
    });
    expect(toApiLine(newDraftLine({ minutes: '5' }))).toMatchObject({ client_id: null, period_type: null, period_start: null, description: null });
  });
});

describe('choices that hang off a parent', () => {
  const full = newDraftLine({ minutes: '30', clientId: '2', categoryId: '10', taskId: '20' });

  it('clears the category and task when the client is cleared, and the task when the category is', () => {
    expect(applyLinePatch(catalog, full, { clientId: '' })).toMatchObject({ clientId: '', categoryId: '', taskId: '' });
    expect(applyLinePatch(catalog, full, { categoryId: '' })).toMatchObject({ clientId: '2', categoryId: '', taskId: '' });
    expect(applyLinePatch(catalog, full, { clientId: '1' })).toMatchObject({ clientId: '1', categoryId: '', taskId: '' });
    expect(applyLinePatch(catalog, full, { minutes: '45' })).toMatchObject({ clientId: '2', categoryId: '10', taskId: '20', minutes: '45' });
  });

  it('keeps only picks the catalog still offers, and hands back the same lines when nothing changed', () => {
    const lines = [full, newDraftLine({ clientId: '9', categoryId: '10', taskId: '20' })];
    expect(usableLine(catalog, lines[1])).toMatchObject({ clientId: '', categoryId: '', taskId: '' });
    expect(usableLine(catalog, full)).toBe(full);
    expect(usableLines(catalog, [full])).toEqual([full]);
    const same = [full];
    expect(usableLines(catalog, same)).toBe(same);
    expect(usableLines(catalog, lines)[1].key).toBe(lines[1].key);
  });

  it('starts a correction from a saved line without a choice that has since been archived, unless a reviewer keeps it', () => {
    const saved = parseSavedLine({
      position: 1, minutes: 60, client: { id: '2', name: 'Alpha Co', status: 'archived', internal: false },
      category: { id: '10', name: 'Bookkeeping', status: 'active' }, task: { id: '20', name: 'Bank reconciliation', status: 'active' },
      period_type: null, period_start: null, description: null, missing: [],
    });
    expect(saved).not.toBeNull();
    expect(draftFromSaved(saved!)).toMatchObject({ clientId: '', categoryId: '', taskId: '' });
    expect(draftFromSaved(saved!, { keepRetired: true })).toMatchObject({ clientId: '2', categoryId: '10', taskId: '20' });
    const retiredCategory = { ...saved!, client: { ...saved!.client!, status: 'active' }, category: { ...saved!.category!, status: 'merged' } };
    expect(draftFromSaved(retiredCategory)).toMatchObject({ clientId: '2', categoryId: '', taskId: '' });
  });
});

describe('durationLabel', () => {
  it('writes whole hours and minutes', () => {
    expect([0, 5, 30, 60, 90, 125, 1440].map(durationLabel)).toEqual(['0 min', '5 min', '30 min', '1 h', '1 h 30 min', '2 h 5 min', '24 h']);
  });

  it('puts one minus in front of a negative total, never one on each part', () => {
    expect([-30, -60, -90, -125].map(durationLabel)).toEqual(['-30 min', '-1 h', '-1 h 30 min', '-2 h 5 min']);
  });
});
