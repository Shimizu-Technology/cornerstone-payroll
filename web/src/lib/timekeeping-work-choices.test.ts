import { describe, expect, it } from 'vitest';
import {
  parseIsoToUtcMicros,
  resolveWorkChoicesAt,
  singleChoiceDefaults,
  type WorkChoiceCatalog,
} from './timekeeping-work-choices';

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

  it('preserves exact microsecond precision when v5 starts at a sub-millisecond fractional offset', () => {
    const subMsCatalog: WorkChoiceCatalog = {
      assignmentVersion: 5,
      allowedSites: [{ id: '11', name: 'North Ramp', isPrimary: true }],
      allowedWorkCategories: [{ id: '21', name: 'Admin Duties' }],
      history: [
        {
          assignmentVersion: 5,
          effectiveFrom: '2026-12-14T09:00:00.000500+10:00',
          effectiveTo: null,
          allowedSites: [{ id: '11', name: 'North Ramp', isPrimary: true }],
          allowedWorkCategories: [{ id: '21', name: 'Admin Duties' }],
        },
        {
          assignmentVersion: 4,
          effectiveFrom: '2026-12-01T00:00:00.000000+10:00',
          effectiveTo: '2026-12-14T09:00:00.000500+10:00',
          allowedSites: [{ id: '10', name: 'Main Hangar', isPrimary: true }],
          allowedWorkCategories: [{ id: '20', name: 'Flight Hours' }],
        },
      ],
    };

    // 09:00:00.000000 is 500 microseconds BEFORE v5's 09:00:00.000500 -> must resolve v4!
    const atWholeSecond = resolveWorkChoicesAt(subMsCatalog, '2026-12-14T09:00:00+10:00');
    expect(atWholeSecond.status).toBe('matched');
    expect(atWholeSecond.assignmentVersion).toBe(4);
    expect(atWholeSecond.allowedSites.map((s) => s.name)).toEqual(['Main Hangar']);

    // At the exact 09:00:00.000500 boundary -> resolves v5.
    const atExactMicro = resolveWorkChoicesAt(subMsCatalog, '2026-12-14T09:00:00.000500+10:00');
    expect(atExactMicro.status).toBe('matched');
    expect(atExactMicro.assignmentVersion).toBe(5);
    expect(atExactMicro.allowedSites.map((s) => s.name)).toEqual(['North Ramp']);

    // Verify Z vs +10:00 equivalence, >6 fractional digit rejection, and invalid calendar rejection.
    expect(parseIsoToUtcMicros('2026-12-14T09:00:00.0005+10:00')).toBe(
      parseIsoToUtcMicros('2026-12-13T23:00:00.000500Z'),
    );
    expect(parseIsoToUtcMicros('2026-12-14T09:00:00.0000009+10:00')).toBeNull();
    expect(parseIsoToUtcMicros('2026-02-30T09:00:00+10:00')).toBeNull();
  });

  it('returns no_assignment_for_date when shift start precedes all historical snapshots', () => {
    const older = resolveWorkChoicesAt(catalog, '2026-11-25T08:00:00+10:00');
    expect(older).toEqual({
      status: 'no_assignment_for_date',
      windowKey: 'no_assignment_for_date',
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
