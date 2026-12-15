import { describe, expect, it } from 'vitest';
import { resolveWorkChoicesAt, singleChoiceDefaults, type WorkChoiceCatalog } from './timekeeping-work-choices';

const catalog: WorkChoiceCatalog = {
  assignmentVersion: 5,
  allowedSites: [{ id: '11', name: 'North Ramp', isPrimary: true }],
  allowedWorkCategories: [{ id: '21', name: 'Admin Duties' }],
  history: [
    {
      assignmentVersion: 5,
      effectiveFrom: '2026-12-10T00:00:00.000000+10:00',
      effectiveTo: null,
      allowedSites: [{ id: '11', name: 'North Ramp', isPrimary: true }],
      allowedWorkCategories: [{ id: '21', name: 'Admin Duties' }],
    },
    {
      assignmentVersion: 4,
      effectiveFrom: '2026-12-01T00:00:00.000000+10:00',
      effectiveTo: '2026-12-10T00:00:00.000000+10:00',
      allowedSites: [{ id: '10', name: 'Main Hangar', isPrimary: true }],
      allowedWorkCategories: [{ id: '20', name: 'Flight Hours' }],
    },
  ],
};

describe('resolveWorkChoicesAt', () => {
  it('resolves exact half-open [effectiveFrom, effectiveTo) windows matching backend validation', () => {
    const yesterday = resolveWorkChoicesAt(catalog, '2026-12-09T23:59:00+10:00');
    expect(yesterday.status).toBe('matched');
    expect(yesterday.assignmentVersion).toBe(4);
    expect(yesterday.allowedSites.map((s) => s.name)).toEqual(['Main Hangar']);

    const exactBoundary = resolveWorkChoicesAt(catalog, '2026-12-10T00:00:00+10:00');
    expect(exactBoundary.status).toBe('matched');
    expect(exactBoundary.assignmentVersion).toBe(5);
    expect(exactBoundary.allowedSites.map((s) => s.name)).toEqual(['North Ramp']);
  });

  it('returns no_assignment_for_date when shift start precedes all historical snapshots', () => {
    const older = resolveWorkChoicesAt(catalog, '2026-11-25T08:00:00+10:00');
    expect(older).toEqual({
      status: 'no_assignment_for_date',
      assignmentVersion: null,
      allowedSites: [],
      allowedWorkCategories: [],
    });
    expect(singleChoiceDefaults(older)).toEqual({ siteId: '', workCategoryId: '' });
  });

  it('auto-selects single site/category defaults only when matched', () => {
    const matched = resolveWorkChoicesAt(catalog, '2026-12-05T08:00:00+10:00');
    expect(singleChoiceDefaults(matched)).toEqual({ siteId: '10', workCategoryId: '20' });
  });
});
