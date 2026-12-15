/**
 * Pure effective-dated work-choice resolver for manual time entries
 * (worker outage recovery and staff-assisted entries).
 *
 * Mirrors `Timekeeping::Assignments.validate_selection!` (`assigned_at <= at`
 * and `superseded_at IS NULL OR superseded_at > at`, ordered by `version DESC`).
 */

export interface WorkSiteChoiceOption {
  id: string;
  name: string;
  isPrimary: boolean;
}

export interface WorkCategoryChoiceOption {
  id: string;
  name: string;
}

export interface WorkChoiceSnapshot {
  assignmentVersion: number;
  effectiveFrom: string;
  effectiveTo: string | null;
  allowedSites: WorkSiteChoiceOption[];
  allowedWorkCategories: WorkCategoryChoiceOption[];
}

export interface WorkChoiceCatalog {
  assignmentVersion: number | null;
  allowedSites: WorkSiteChoiceOption[];
  allowedWorkCategories: WorkCategoryChoiceOption[];
  history?: WorkChoiceSnapshot[];
}

export type ResolvedWorkChoices =
  | {
      status: 'matched';
      windowKey: string;
      assignmentVersion: number | null;
      allowedSites: WorkSiteChoiceOption[];
      allowedWorkCategories: WorkCategoryChoiceOption[];
    }
  | {
      status: 'no_assignment_for_date';
      windowKey: 'no_assignment_for_date';
      assignmentVersion: null;
      allowedSites: [];
      allowedWorkCategories: [];
    }
  | {
      status: 'none';
      windowKey: 'none';
      assignmentVersion: null;
      allowedSites: [];
      allowedWorkCategories: [];
    };

const ISO_TIMESTAMP_RE = /^(\d{4})-(\d{2})-(\d{2})[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?(?:([Zz])|([+-])(\d{2}):?(\d{2}))$/;

/**
 * Exact UTC microsecond parser for ISO-8601 timestamps (supporting `Z`,
 * `±HH:MM`, and 0–6 fractional digits padded right to microseconds, matching
 * Rails/PostgreSQL `timestamp(6)` comparison without millisecond truncation).
 */
export function parseIsoToUtcMicros(iso: string): bigint | null {
  const match = ISO_TIMESTAMP_RE.exec(iso.trim());
  if (!match) return null;

  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const hour = Number(match[4]);
  const minute = Number(match[5]);
  const second = match[6] ? Number(match[6]) : 0;
  const fracRaw = match[7] ?? '';
  const isUtc = Boolean(match[8]);
  const offsetSign = match[9];
  const offsetHour = match[10] ? Number(match[10]) : 0;
  const offsetMinute = match[11] ? Number(match[11]) : 0;

  if (
    month < 1 || month > 12
    || day < 1 || day > 31
    || hour > 23 || minute > 59 || second > 59
    || offsetHour > 23 || offsetMinute > 59
  ) {
    return null;
  }

  const baseMs = Date.UTC(year, month - 1, day, hour, minute, second);
  if (Number.isNaN(baseMs)) return null;
  const verify = new Date(baseMs);
  if (
    verify.getUTCFullYear() !== year
    || verify.getUTCMonth() !== month - 1
    || verify.getUTCDate() !== day
  ) {
    return null;
  }

  const offsetMinutes = isUtc
    ? 0
    : (offsetSign === '+' ? 1 : -1) * (offsetHour * 60 + offsetMinute);
  const microsPart = BigInt(fracRaw.slice(0, 6).padEnd(6, '0'));
  return (BigInt(baseMs) - BigInt(offsetMinutes) * 60_000n) * 1000n + microsPart;
}

function snapshotWindowKey(snap: WorkChoiceSnapshot): string {
  return `${snap.assignmentVersion}:${snap.effectiveFrom}:${snap.effectiveTo ?? 'open'}`;
}

function hasSelectableChoices(sites: readonly WorkSiteChoiceOption[], categories: readonly WorkCategoryChoiceOption[]): boolean {
  return sites.length > 0 && categories.length > 0;
}

export function resolveWorkChoicesAt(
  catalog: WorkChoiceCatalog | null | undefined,
  shiftStartIso: string | null,
): ResolvedWorkChoices {
  if (!catalog) {
    return { status: 'none', windowKey: 'none', assignmentVersion: null, allowedSites: [], allowedWorkCategories: [] };
  }

  const history = catalog.history;
  const hasAnyChoices = hasSelectableChoices(catalog.allowedSites, catalog.allowedWorkCategories)
    || Boolean(history?.some((snap) => hasSelectableChoices(snap.allowedSites, snap.allowedWorkCategories)));

  if (!hasAnyChoices) {
    return { status: 'none', windowKey: 'none', assignmentVersion: null, allowedSites: [], allowedWorkCategories: [] };
  }

  const parsedStart = shiftStartIso ? parseIsoToUtcMicros(shiftStartIso) : null;
  if (history && history.length > 0 && parsedStart !== null) {
    const ordered = [...history].sort((a, b) => {
      if (b.assignmentVersion !== a.assignmentVersion) return b.assignmentVersion - a.assignmentVersion;
      const aFrom = parseIsoToUtcMicros(a.effectiveFrom);
      const bFrom = parseIsoToUtcMicros(b.effectiveFrom);
      if (aFrom === null && bFrom === null) return 0;
      if (bFrom === null) return -1;
      if (aFrom === null) return 1;
      return bFrom > aFrom ? 1 : bFrom < aFrom ? -1 : 0;
    });
    const matched = ordered.find((snap) => {
      const fromMicros = parseIsoToUtcMicros(snap.effectiveFrom);
      if (fromMicros === null || fromMicros > parsedStart) return false;
      if (!snap.effectiveTo) return true;
      const toMicros = parseIsoToUtcMicros(snap.effectiveTo);
      return toMicros !== null && parsedStart < toMicros;
    });

    if (!matched || !hasSelectableChoices(matched.allowedSites, matched.allowedWorkCategories)) {
      return {
        status: 'no_assignment_for_date',
        windowKey: 'no_assignment_for_date',
        assignmentVersion: null,
        allowedSites: [],
        allowedWorkCategories: [],
      };
    }

    return {
      status: 'matched',
      windowKey: snapshotWindowKey(matched),
      assignmentVersion: matched.assignmentVersion,
      allowedSites: matched.allowedSites,
      allowedWorkCategories: matched.allowedWorkCategories,
    };
  }

  // No history array provided (or shift start not entered yet): fall back to active assignment choices.
  if (hasSelectableChoices(catalog.allowedSites, catalog.allowedWorkCategories)) {
    const activeSnap = history?.find(
      (snap) => snap.effectiveTo === null
        && (catalog.assignmentVersion === null || snap.assignmentVersion === catalog.assignmentVersion),
    );
    return {
      status: 'matched',
      windowKey: activeSnap ? snapshotWindowKey(activeSnap) : `${catalog.assignmentVersion ?? 'none'}:active:open`,
      assignmentVersion: catalog.assignmentVersion,
      allowedSites: catalog.allowedSites,
      allowedWorkCategories: catalog.allowedWorkCategories,
    };
  }

  return {
    status: 'no_assignment_for_date',
    windowKey: 'no_assignment_for_date',
    assignmentVersion: null,
    allowedSites: [],
    allowedWorkCategories: [],
  };
}

export function singleChoiceDefaults(resolved: ResolvedWorkChoices): { siteId: string; workCategoryId: string } {
  if (resolved.status !== 'matched') return { siteId: '', workCategoryId: '' };
  return {
    siteId: resolved.allowedSites.length === 1 ? resolved.allowedSites[0].id : '',
    workCategoryId: resolved.allowedWorkCategories.length === 1 ? resolved.allowedWorkCategories[0].id : '',
  };
}
