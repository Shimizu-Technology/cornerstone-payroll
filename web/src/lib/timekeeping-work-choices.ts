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
      assignmentVersion: number | null;
      allowedSites: WorkSiteChoiceOption[];
      allowedWorkCategories: WorkCategoryChoiceOption[];
    }
  | {
      status: 'no_assignment_for_date';
      assignmentVersion: null;
      allowedSites: [];
      allowedWorkCategories: [];
    }
  | {
      status: 'none';
      assignmentVersion: null;
      allowedSites: [];
      allowedWorkCategories: [];
    };

function hasSelectableChoices(sites: readonly WorkSiteChoiceOption[], categories: readonly WorkCategoryChoiceOption[]): boolean {
  return sites.length > 0 && categories.length > 0;
}

export function resolveWorkChoicesAt(
  catalog: WorkChoiceCatalog | null | undefined,
  shiftStartIso: string | null,
): ResolvedWorkChoices {
  if (!catalog) {
    return { status: 'none', assignmentVersion: null, allowedSites: [], allowedWorkCategories: [] };
  }

  const history = catalog.history;
  const hasAnyChoices = hasSelectableChoices(catalog.allowedSites, catalog.allowedWorkCategories)
    || Boolean(history?.some((snap) => hasSelectableChoices(snap.allowedSites, snap.allowedWorkCategories)));

  if (!hasAnyChoices) {
    return { status: 'none', assignmentVersion: null, allowedSites: [], allowedWorkCategories: [] };
  }

  const parsedStart = shiftStartIso ? Date.parse(shiftStartIso) : Number.NaN;
  if (history && history.length > 0 && !Number.isNaN(parsedStart)) {
    const ordered = [...history].sort((a, b) => {
      if (b.assignmentVersion !== a.assignmentVersion) return b.assignmentVersion - a.assignmentVersion;
      return Date.parse(b.effectiveFrom) - Date.parse(a.effectiveFrom);
    });
    const matched = ordered.find((snap) => {
      const fromMs = Date.parse(snap.effectiveFrom);
      if (Number.isNaN(fromMs) || fromMs > parsedStart) return false;
      if (!snap.effectiveTo) return true;
      const toMs = Date.parse(snap.effectiveTo);
      return !Number.isNaN(toMs) && parsedStart < toMs;
    });

    if (!matched || !hasSelectableChoices(matched.allowedSites, matched.allowedWorkCategories)) {
      return { status: 'no_assignment_for_date', assignmentVersion: null, allowedSites: [], allowedWorkCategories: [] };
    }

    return {
      status: 'matched',
      assignmentVersion: matched.assignmentVersion,
      allowedSites: matched.allowedSites,
      allowedWorkCategories: matched.allowedWorkCategories,
    };
  }

  // No history array provided (or shift start not entered yet): fall back to active assignment choices.
  if (hasSelectableChoices(catalog.allowedSites, catalog.allowedWorkCategories)) {
    return {
      status: 'matched',
      assignmentVersion: catalog.assignmentVersion,
      allowedSites: catalog.allowedSites,
      allowedWorkCategories: catalog.allowedWorkCategories,
    };
  }

  return { status: 'no_assignment_for_date', assignmentVersion: null, allowedSites: [], allowedWorkCategories: [] };
}

export function singleChoiceDefaults(resolved: ResolvedWorkChoices): { siteId: string; workCategoryId: string } {
  if (resolved.status !== 'matched') return { siteId: '', workCategoryId: '' };
  return {
    siteId: resolved.allowedSites.length === 1 ? resolved.allowedSites[0].id : '',
    workCategoryId: resolved.allowedWorkCategories.length === 1 ? resolved.allowedWorkCategories[0].id : '',
  };
}
