import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { useRunWithFeedback } from '@/components/ui/run-with-feedback';
import { ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { ArchivedListSection } from '@/components/ui/ArchivedListSection';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { ApiError } from '@/services/api';
import { useSupportSession } from '@/lib/support-session';
import { SupportSessionNote } from '@/components/support/SupportSessionNote';
import {
  parseTimeToMinutes,
  timekeepingAssignmentsApi,
  clientTimekeepingAssignmentsApi,
  type TimekeepingAssignmentsWorkspace,
  type TimekeepingSite,
  type TimekeepingWorkerDetail,
} from '@/services/timekeeping-assignments';

const WEEKDAYS = [
  { value: 0, label: 'Sun' },
  { value: 1, label: 'Mon' },
  { value: 2, label: 'Tue' },
  { value: 3, label: 'Wed' },
  { value: 4, label: 'Thu' },
  { value: 5, label: 'Fri' },
  { value: 6, label: 'Sat' },
];

interface WorkerDraft {
  employeeId: number;
  scheduleId: string;
  groupId: string;
  siteIds: number[];
  primarySiteId: number | null;
  categoryIds: number[];
  flexibleHours: boolean;
}

function buildDraftFromDetail(detail: TimekeepingWorkerDetail, flexibleHoursDefault: boolean): WorkerDraft {
  const current = detail.current_assignment;
  const activeSites = (current?.sites ?? []).filter((s) => s.status === 'active');
  const primary = activeSites.find((s) => s.is_primary) ?? activeSites[0] ?? null;
  const activeCategories = (current?.work_categories ?? []).filter((c) => c.status === 'active');
  return {
    employeeId: detail.employee.id,
    scheduleId: current?.schedule?.status === 'active' ? String(current.schedule.id) : '',
    groupId: current?.review_group?.status === 'active' ? String(current.review_group.id) : '',
    siteIds: activeSites.map((s) => s.id),
    primarySiteId: primary ? primary.id : null,
    categoryIds: activeCategories.map((c) => c.id),
    // A worker with no setup yet starts on the company's default; a saved choice always stays.
    flexibleHours: current ? current.flexible_hours === true : flexibleHoursDefault,
  };
}

function formatMinutes(minutes: number): string {
  const h24 = Math.floor(minutes / 60) % 24;
  const mins = minutes % 60;
  const suffix = h24 >= 12 ? 'PM' : 'AM';
  const h12 = h24 % 12 === 0 ? 12 : h24 % 12;
  return `${h12}:${String(mins).padStart(2, '0')} ${suffix}`;
}

export default function TimekeepingAssignments({ audience = 'staff' }: { audience?: 'staff' | 'client' }) {
  const workspaceApi = audience === 'client' ? clientTimekeepingAssignmentsApi : timekeepingAssignmentsApi;
  const [workspace, setWorkspace] = useState<TimekeepingAssignmentsWorkspace | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const { notify } = useFeedback();
  const run = useRunWithFeedback();
  const [switchedOff, setSwitchedOff] = useState(false);

  // Catalog form state
  const [siteName, setSiteName] = useState('');
  const [siteCode, setSiteCode] = useState('');
  const [editingSite, setEditingSite] = useState<TimekeepingSite | null>(null);
  const [editSiteName, setEditSiteName] = useState('');
  const [editSiteCode, setEditSiteCode] = useState('');
  const [editSiteError, setEditSiteError] = useState('');
  const [savingSiteEdit, setSavingSiteEdit] = useState(false);
  const [groupName, setGroupName] = useState('');
  const [reviewerSelections, setReviewerSelections] = useState<Record<number, string>>({});
  const [categoryName, setCategoryName] = useState('');
  const [scheduleName, setScheduleName] = useState('');
  const [scheduleStart, setScheduleStart] = useState('08:00');
  const [scheduleEnd, setScheduleEnd] = useState('17:00');
  const [scheduleDays, setScheduleDays] = useState<number[]>([1, 2, 3, 4, 5]);
  const [scheduleCrossesMidnight, setScheduleCrossesMidnight] = useState(false);

  // Worker assignment state bound to selectedEmployeeId and request sequence
  const [selectedEmployeeId, setSelectedEmployeeId] = useState<number | null>(null);
  const [workerDetail, setWorkerDetail] = useState<TimekeepingWorkerDetail | null>(null);
  const [draft, setDraft] = useState<WorkerDraft | null>(null);
  const [detailLoading, setDetailLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  // Sign in as or View As: reviewer access isn't given or ended (the server refuses it).
  const supportSession = useSupportSession();

  const selectedEmployeeIdRef = useRef<number | null>(null);
  const evidencePageRef = useRef(1);
  const flexibleHoursDefaultRef = useRef(false);
  const detailRequestSeqRef = useRef(0);
  selectedEmployeeIdRef.current = selectedEmployeeId;

  // "See where reviewers are added" (ReviewerNeeded) links straight to the review groups.
  const workspaceLoaded = workspace !== null;
  useEffect(() => {
    if (workspaceLoaded && window.location.hash === '#review-groups') document.getElementById('review-groups')?.scrollIntoView?.({ block: 'start' });
  }, [workspaceLoaded]);

  // After a save, a failed reload rejects so the caller shows one "saved, reload"
  // warning instead of a separate page error.
  const loadWorkspace = useCallback(async ({ afterSave = false }: { afterSave?: boolean } = {}) => {
    setLoading(true);
    setError('');
    setSwitchedOff(false);
    try {
      const data = await workspaceApi.getWorkspace();
      flexibleHoursDefaultRef.current = data.flexible_hours_default === true;
      setWorkspace(data);
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) {
        setSwitchedOff(true);
      } else if (afterSave) {
        throw err;
      } else {
        setError(err instanceof Error ? err.message : 'Failed to load schedules and work choices.');
      }
    } finally {
      setLoading(false);
    }
  }, [workspaceApi]);

  const loadWorkerDetail = useCallback(async (
    employeeId: number,
    page = 1,
    options?: { preserveDraft?: boolean; afterSave?: boolean },
  ) => {
    const requestSeq = ++detailRequestSeqRef.current;
    evidencePageRef.current = page;
    setDetailLoading(true);
    try {
      const detail = await workspaceApi.getWorkerDetail(employeeId, { evidencePage: page });
      if (
        detailRequestSeqRef.current !== requestSeq
        || selectedEmployeeIdRef.current !== employeeId
        || detail.employee.id !== employeeId
      ) {
        return;
      }
      setWorkerDetail(detail);
      evidencePageRef.current = detail.work_choice_evidence_pagination?.page ?? page;
      setDraft((prev) => {
        if (options?.preserveDraft && prev && prev.employeeId === detail.employee.id) {
          return prev;
        }
        return buildDraftFromDetail(detail, flexibleHoursDefaultRef.current);
      });
    } catch (err) {
      if (detailRequestSeqRef.current !== requestSeq || selectedEmployeeIdRef.current !== employeeId) {
        return;
      }
      if (options?.afterSave) throw err;
      setError(err instanceof Error ? err.message : 'Failed to load worker assignment detail.');
    } finally {
      if (detailRequestSeqRef.current === requestSeq && selectedEmployeeIdRef.current === employeeId) {
        setDetailLoading(false);
      }
    }
  }, [workspaceApi]);

  useEffect(() => {
    void loadWorkspace();
  }, [loadWorkspace]);

  function selectWorker(employeeId: number) {
    detailRequestSeqRef.current += 1;
    selectedEmployeeIdRef.current = employeeId;
    setSelectedEmployeeId(employeeId);
    setWorkerDetail(null);
    setDraft(null);
    setDetailLoading(true);
    setError('');
    void loadWorkerDetail(employeeId, 1, { preserveDraft: false });
  }

  function closeWorkerPanel() {
    detailRequestSeqRef.current += 1;
    selectedEmployeeIdRef.current = null;
    setSelectedEmployeeId(null);
    setWorkerDetail(null);
    setDraft(null);
    setDetailLoading(false);
    evidencePageRef.current = 1;
  }

  async function runCatalogAction(action: () => Promise<void>, successMessage: string) {
    setSaving(true);
    // Results go straight to the toast, so a repeated identical failure shows again;
    // a reload that fails after the save is one warning.
    await run(action, {
      success: successMessage,
      error: 'Action failed.',
      refresh: async () => {
        await loadWorkspace({ afterSave: true });
        if (selectedEmployeeIdRef.current !== null) {
          await loadWorkerDetail(selectedEmployeeIdRef.current, evidencePageRef.current, { preserveDraft: true, afterSave: true });
        }
      },
    });
    setSaving(false);
  }

  function openRenameSite(site: TimekeepingSite) {
    setEditingSite(site);
    setEditSiteName(site.name);
    setEditSiteCode(site.code ?? '');
    setEditSiteError('');
  }

  function closeRenameSite() {
    if (savingSiteEdit) return;
    setEditingSite(null);
    setEditSiteError('');
  }

  async function handleSaveSiteRename(event: FormEvent) {
    event.preventDefault();
    if (!editingSite || savingSiteEdit) return;
    const trimmedName = editSiteName.trim();
    if (!trimmedName) {
      setEditSiteError('Enter a site name.');
      return;
    }
    setSavingSiteEdit(true);
    setEditSiteError('');
    try {
      await workspaceApi.updateSite(editingSite.id, {
        name: trimmedName,
        code: editSiteCode.trim() || null,
      });
      setEditingSite(null);
      notify({ tone: 'success', message: `Renamed site to "${trimmedName}".` });
      try {
        await loadWorkspace({ afterSave: true });
        if (selectedEmployeeIdRef.current !== null) {
          await loadWorkerDetail(selectedEmployeeIdRef.current, evidencePageRef.current, { preserveDraft: true, afterSave: true });
        }
      } catch {
        notify({ tone: 'warning', message: 'Site saved, but the page could not refresh. Reload to see the latest list.' });
      }
    } catch (err) {
      setEditSiteError(err instanceof Error && err.message ? err.message : 'Unable to rename site.');
    } finally {
      setSavingSiteEdit(false);
    }
  }

  async function runAssignmentSave(targetEmployeeId: number, action: () => Promise<void>, successMessage: string) {
    setSaving(true);
    await run(action, {
      success: successMessage,
      error: 'Action failed.',
      refresh: async () => {
        await loadWorkspace({ afterSave: true });
        if (selectedEmployeeIdRef.current === targetEmployeeId) {
          await loadWorkerDetail(targetEmployeeId, evidencePageRef.current, { preserveDraft: false, afterSave: true });
        }
      },
    });
    setSaving(false);
  }

  function toggleDay(day: number) {
    setScheduleDays((prev) => (prev.includes(day) ? prev.filter((d) => d !== day) : [...prev, day].sort()));
  }

  function toggleSite(id: number) {
    setDraft((prev) => {
      if (!prev || prev.employeeId !== selectedEmployeeIdRef.current) return prev;
      const nextSiteIds = prev.siteIds.includes(id)
        ? prev.siteIds.filter((item) => item !== id)
        : [...prev.siteIds, id];
      let nextPrimary = prev.primarySiteId;
      if (nextPrimary === id && !nextSiteIds.includes(id)) {
        nextPrimary = nextSiteIds[0] ?? null;
      } else if (nextPrimary === null && nextSiteIds.length > 0) {
        nextPrimary = nextSiteIds[0];
      }
      return { ...prev, siteIds: nextSiteIds, primarySiteId: nextPrimary };
    });
  }

  function toggleCategory(id: number) {
    setDraft((prev) => {
      if (!prev || prev.employeeId !== selectedEmployeeIdRef.current) return prev;
      const nextCategoryIds = prev.categoryIds.includes(id)
        ? prev.categoryIds.filter((item) => item !== id)
        : [...prev.categoryIds, id];
      return { ...prev, categoryIds: nextCategoryIds };
    });
  }

  if (loading && !workspace) {
    return <div className="p-6 text-sm text-neutral-600">Loading schedules and work choices…</div>;
  }

  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert tone="warning">
          {audience === 'client' ? 'Time tracking is paused for this company.' : "Time tracking isn't turned on for this company yet. Ask an administrator to turn on the Phone clock to manage schedules and work choices."}
        </Alert>
      </div>
    );
  }

  if (!workspace) {
    return (
      <div className="p-6">
        <Alert tone="error">{error || 'Unable to load schedules and work choices.'}</Alert>
      </div>
    );
  }

  const activeSites = workspace.sites.filter((s) => s.status === 'active');
  const archivedSites = workspace.sites.filter((s) => s.status === 'archived');
  const activeGroups = workspace.review_groups.filter((g) => g.status === 'active');
  const activeCategories = workspace.work_categories.filter((c) => c.status === 'active');
  const activeSchedules = workspace.schedules.filter((s) => s.status === 'active');

  const parsedStartMinutes = parseTimeToMinutes(scheduleStart);
  const parsedEndMinutes = parseTimeToMinutes(scheduleEnd);
  const scheduleWindowValid = parsedStartMinutes !== null
    && parsedEndMinutes !== null
    && (scheduleCrossesMidnight
      ? parsedEndMinutes !== parsedStartMinutes
      : parsedEndMinutes > parsedStartMinutes);

  const detailReady = selectedEmployeeId !== null
    && !detailLoading
    && workerDetail !== null
    && workerDetail.employee.id === selectedEmployeeId
    && draft !== null
    && draft.employeeId === selectedEmployeeId;

  const activeSiteIdSet = new Set(activeSites.map((s) => s.id));
  const activeCategoryIdSet = new Set(activeCategories.map((c) => c.id));
  const activeScheduleIdSet = new Set(activeSchedules.map((s) => String(s.id)));
  const activeGroupIdSet = new Set(activeGroups.map((g) => String(g.id)));

  const archivedDraftSites = draft
    ? workspace.sites.filter((s) => s.status === 'archived' && draft.siteIds.includes(s.id))
    : [];
  const archivedDraftCategories = draft
    ? workspace.work_categories.filter((c) => c.status === 'archived' && draft.categoryIds.includes(c.id))
    : [];
  const archivedDraftSchedule = draft && draft.scheduleId !== '' && !activeScheduleIdSet.has(draft.scheduleId)
    ? workspace.schedules.find((s) => String(s.id) === draft.scheduleId) ?? null
    : null;
  const archivedDraftGroup = draft && draft.groupId !== '' && !activeGroupIdSet.has(draft.groupId)
    ? workspace.review_groups.find((g) => String(g.id) === draft.groupId) ?? null
    : null;

  const hasInvalidArchivedDraft = archivedDraftSites.length > 0
    || archivedDraftCategories.length > 0
    || archivedDraftSchedule !== null
    || archivedDraftGroup !== null;

  const evidencePagination = workerDetail?.work_choice_evidence_pagination;

  return (
    <div className="space-y-6 p-6">
      <div>
        <h1 className="text-2xl font-semibold">Assignments</h1>
        <p className="mt-1 text-sm text-neutral-600">
          Set up schedules, sites, review groups, and work categories for your team. Archived choices stay out of new shifts while keeping past records intact.
        </p>
      </div>

      {error && <ActionFeedback tone="error" message={error} />}

      <div className="grid gap-4 lg:grid-cols-2">
        <Card>
          <CardHeader><CardTitle>Sites</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <form
              className="flex flex-wrap gap-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!siteName.trim()) return;
                void runCatalogAction(async () => {
                  await workspaceApi.createSite({
                    name: siteName.trim(),
                    code: siteCode.trim() || undefined,
                  });
                  setSiteName('');
                  setSiteCode('');
                }, 'Site added.');
              }}
            >
              <Input value={siteName} onChange={(e) => setSiteName(e.target.value)} placeholder="Site name" aria-label="Site name" className="flex-1" />
              <Input value={siteCode} onChange={(e) => setSiteCode(e.target.value)} placeholder="Code (optional)" aria-label="Site code" className="w-32" />
              <Button type="submit" disabled={saving || !siteName.trim()}>Add site</Button>
            </form>
            {activeSites.length === 0 ? (
              <p className="rounded-lg border border-dashed border-neutral-200 bg-neutral-50/60 px-3 py-3 text-sm text-neutral-600">
                No active sites yet. Add a site above{archivedSites.length > 0 ? ' or restore an archived site below' : ''}.
              </p>
            ) : (
              <ul className="divide-y text-sm" data-testid="active-sites-list">
                {activeSites.map((site) => (
                  <li key={site.id} data-testid={`site-row-${site.id}`} className="flex flex-wrap items-center justify-between gap-2 py-2">
                    <span className="min-w-0 break-words font-medium text-neutral-900">
                      {site.name}{site.code ? ` (${site.code})` : ''}
                    </span>
                    <div className="flex flex-nowrap items-center gap-2 overflow-x-auto">
                      <Badge variant="success">active</Badge>
                      <Button
                        type="button"
                        size="sm"
                        variant="outline"
                        className="min-h-11 shrink-0 whitespace-nowrap"
                        disabled={saving || savingSiteEdit}
                        onClick={() => openRenameSite(site)}
                      >
                        Rename
                      </Button>
                      <Button
                        type="button"
                        size="sm"
                        variant="outline"
                        className="min-h-11 shrink-0 whitespace-nowrap"
                        disabled={saving || savingSiteEdit}
                        onClick={() => {
                          void runCatalogAction(async () => {
                            await workspaceApi.archiveSite(site.id);
                          }, `Archived site ${site.name}.`);
                        }}
                      >
                        Archive
                      </Button>
                    </div>
                  </li>
                ))}
              </ul>
            )}

            <ArchivedListSection
              label="Archived"
              count={archivedSites.length}
              description="Kept for audit history"
              data-testid="archived-sites-section"
            >
              <ul className="divide-y divide-neutral-200/80 rounded-lg border border-neutral-200 bg-white text-sm">
                {archivedSites.map((site) => (
                  <li key={site.id} data-testid={`site-row-${site.id}`} className="flex flex-wrap items-center justify-between gap-2 px-3 py-2.5">
                    <span className="min-w-0 break-words text-neutral-700">
                      {site.name}{site.code ? ` (${site.code})` : ''}
                    </span>
                    <div className="flex flex-nowrap items-center gap-2 overflow-x-auto">
                      <Badge variant="default">archived</Badge>
                      <Button
                        type="button"
                        size="sm"
                        variant="outline"
                        className="min-h-11 shrink-0 whitespace-nowrap"
                        disabled={saving || savingSiteEdit}
                        onClick={() => {
                          void runCatalogAction(async () => {
                            await workspaceApi.unarchiveSite(site.id);
                          }, `Restored site ${site.name}.`);
                        }}
                      >
                        Restore
                      </Button>
                    </div>
                  </li>
                ))}
              </ul>
            </ArchivedListSection>
          </CardContent>
        </Card>

        <Card id="review-groups" className="scroll-mt-24">
          <CardHeader>
            <CardTitle>Review groups</CardTitle>
            <p className="mt-1 text-sm text-neutral-600">A review group is the people whose hours the same reviewers approve.</p>
          </CardHeader>
          <CardContent className="space-y-3">
            {supportSession && <SupportSessionNote />}
            <form
              className="flex gap-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!groupName.trim()) return;
                void runCatalogAction(async () => {
                  await workspaceApi.createReviewGroup({ name: groupName.trim() });
                  setGroupName('');
                }, 'Review group added.');
              }}
            >
              <Input value={groupName} onChange={(e) => setGroupName(e.target.value)} placeholder="Review group name" aria-label="Review group name" className="flex-1" />
              <Button type="submit" disabled={saving || !groupName.trim()}>Add group</Button>
            </form>
            <ul className="divide-y text-sm">
              {workspace.review_groups.map((group) => {
                const assignedReviewers = group.reviewers ?? [];
                const assignedIds = new Set(assignedReviewers.map((r) => r.user_id));
                const availableReviewers = (workspace.eligible_reviewers ?? []).filter((u) => !assignedIds.has(u.id));
                const savedReviewerId = reviewerSelections[group.id];
                const selectedReviewerId = availableReviewers.some((reviewer) => String(reviewer.id) === savedReviewerId)
                  ? savedReviewerId
                  : '';
                return (
                  <li key={group.id} className="space-y-2 py-2">
                    <div className="flex items-center justify-between">
                      <span className="font-medium">{group.name}</span>
                      <div className="flex items-center gap-2">
                        <Badge variant={group.status === 'active' ? 'success' : 'default'}>{group.status}</Badge>
                        {group.status === 'active' && (
                          <Button
                            size="sm"
                            variant="outline"
                            disabled={saving}
                            onClick={() => {
                              void runCatalogAction(async () => {
                                await workspaceApi.archiveReviewGroup(group.id);
                              }, `Archived review group ${group.name}.`);
                            }}
                          >
                            Archive
                          </Button>
                        )}
                      </div>
                    </div>
                    {audience === 'staff' && (
                      <div className="space-y-1 pl-2">
                        <p className="text-xs text-muted-foreground">Assigned reviewers</p>
                        {assignedReviewers.length === 0 ? (
                          <p className="text-xs text-muted-foreground">No reviewers assigned yet.</p>
                        ) : (
                          <div className="flex flex-wrap gap-1.5">
                            {assignedReviewers.map((rev) => (
                              <span
                                key={rev.id}
                                className="inline-flex items-center gap-1 rounded border px-2 py-0.5 text-xs"
                              >
                                <span>{rev.user_name || rev.user_email || `User #${rev.user_id}`}</span>
                                {workspace.can_manage_reviewers !== false && !supportSession && (
                                  <button
                                    type="button"
                                    className="text-muted-foreground hover:text-destructive"
                                    disabled={saving}
                                    aria-label={`Revoke ${rev.user_name || rev.user_id} from ${group.name}`}
                                    onClick={() => {
                                      void runCatalogAction(async () => {
                                        await timekeepingAssignmentsApi.revokeReviewer(group.id, rev.user_id);
                                      }, `Revoked reviewer access for ${rev.user_name || 'reviewer'} on ${group.name}.`);
                                    }}
                                  >
                                    ×
                                  </button>
                                )}
                              </span>
                            ))}
                          </div>
                        )}
                        {workspace.can_manage_reviewers !== false && !supportSession && group.status === 'active' && availableReviewers.length > 0 && (
                          <div className="flex items-center gap-2 pt-1">
                            <select
                              aria-label={`Select reviewer for ${group.name}`}
                              className="h-8 rounded-md border bg-background px-2 text-xs"
                              value={selectedReviewerId}
                              onChange={(e) =>
                                setReviewerSelections((prev) => ({ ...prev, [group.id]: e.target.value }))
                              }
                            >
                              <option value="">Select staff reviewer…</option>
                              {availableReviewers.map((candidate) => (
                                <option key={candidate.id} value={String(candidate.id)}>
                                  {candidate.name} ({candidate.role})
                                </option>
                              ))}
                            </select>
                            <Button
                              size="sm"
                              variant="outline"
                              disabled={saving || !selectedReviewerId}
                              onClick={() => {
                                const userId = Number(selectedReviewerId);
                                if (!userId) return;
                                void runCatalogAction(async () => {
                                  await timekeepingAssignmentsApi.assignReviewer(group.id, userId);
                                  setReviewerSelections((prev) => ({ ...prev, [group.id]: '' }));
                                }, `Assigned reviewer to ${group.name}.`);
                              }}
                            >
                              Assign reviewer
                            </Button>
                          </div>
                        )}
                      </div>
                    )}
                  </li>
                );
              })}
            </ul>
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>Work categories</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <form
              className="flex gap-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!categoryName.trim()) return;
                void runCatalogAction(async () => {
                  await workspaceApi.createWorkCategory({ name: categoryName.trim() });
                  setCategoryName('');
                }, 'Work category added.');
              }}
            >
              <Input value={categoryName} onChange={(e) => setCategoryName(e.target.value)} placeholder="Category name" aria-label="Category name" className="flex-1" />
              <Button type="submit" disabled={saving || !categoryName.trim()}>Add category</Button>
            </form>
            <ul className="divide-y text-sm">
              {workspace.work_categories.map((cat) => (
                <li key={cat.id} className="flex items-center justify-between py-2">
                  <span>{cat.name}</span>
                  <div className="flex items-center gap-2">
                    <Badge variant={cat.status === 'active' ? 'success' : 'default'}>{cat.status}</Badge>
                    {cat.status === 'active' && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={saving}
                        onClick={() => {
                          void runCatalogAction(async () => {
                            await workspaceApi.archiveWorkCategory(cat.id);
                          }, `Archived work category ${cat.name}.`);
                        }}
                      >
                        Archive
                      </Button>
                    )}
                  </div>
                </li>
              ))}
            </ul>
          </CardContent>
        </Card>

        <Card>
          <CardHeader><CardTitle>Schedules</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <form
              className="space-y-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!scheduleName.trim() || scheduleDays.length === 0) return;
                if (parsedStartMinutes === null || parsedEndMinutes === null || !scheduleWindowValid) {
                  notify({ tone: 'error', message: 'Enter valid start and end times (HH:MM) for the schedule window.' });
                  return;
                }
                void runCatalogAction(async () => {
                  await workspaceApi.createSchedule({
                    name: scheduleName.trim(),
                    workdays: scheduleDays,
                    start_time_minutes: parsedStartMinutes,
                    end_time_minutes: parsedEndMinutes,
                    crosses_midnight: scheduleCrossesMidnight,
                  });
                  setScheduleName('');
                }, 'Schedule added.');
              }}
            >
              <div className="flex flex-wrap gap-2">
                <Input value={scheduleName} onChange={(e) => setScheduleName(e.target.value)} placeholder="Schedule name" aria-label="Schedule name" className="flex-1" />
                <Input type="time" value={scheduleStart} onChange={(e) => setScheduleStart(e.target.value)} aria-label="Start time" className="w-28" />
                <Input type="time" value={scheduleEnd} onChange={(e) => setScheduleEnd(e.target.value)} aria-label="End time" className="w-28" />
              </div>
              {!scheduleWindowValid && (
                <p className="text-xs text-danger-700">
                  Enter valid start and end times. Non-overnight schedules must end after they start.
                </p>
              )}
              <div className="flex flex-wrap items-center gap-2 text-xs">
                {WEEKDAYS.map((day) => (
                  <label key={day.value} className="inline-flex items-center gap-1">
                    <input type="checkbox" checked={scheduleDays.includes(day.value)} onChange={() => toggleDay(day.value)} />
                    <span>{day.label}</span>
                  </label>
                ))}
                <label className="ml-2 inline-flex items-center gap-1">
                  <input type="checkbox" checked={scheduleCrossesMidnight} onChange={(e) => setScheduleCrossesMidnight(e.target.checked)} />
                  <span>Overnight</span>
                </label>
                <Button
                  type="submit"
                  size="sm"
                  disabled={saving || !scheduleName.trim() || scheduleDays.length === 0 || !scheduleWindowValid}
                >
                  Add schedule
                </Button>
              </div>
            </form>
            <ul className="divide-y text-sm">
              {workspace.schedules.length === 0 && <li className="text-sm text-neutral-600">No schedules yet. Create one above to assign regular hours.</li>}
              {workspace.schedules.map((sched) => (
                <li key={sched.id} className="flex items-center justify-between py-2">
                  <div>
                    <div className="font-medium">{sched.name}</div>
                    <div className="text-xs text-neutral-500">
                      {formatMinutes(sched.start_time_minutes)} – {formatMinutes(sched.end_time_minutes)}
                      {sched.crosses_midnight ? ' (overnight)' : ''}
                    </div>
                  </div>
                  <div className="flex items-center gap-2">
                    <Badge variant={sched.status === 'active' ? 'success' : 'default'}>{sched.status}</Badge>
                    {sched.status === 'active' && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={saving}
                        onClick={() => {
                          void runCatalogAction(async () => {
                            await workspaceApi.archiveSchedule(sched.id);
                          }, `Archived schedule ${sched.name}.`);
                        }}
                      >
                        Archive
                      </Button>
                    )}
                  </div>
                </li>
              ))}
            </ul>
          </CardContent>
        </Card>
      </div>

      <Card>
        <CardHeader><CardTitle>Worker assignments</CardTitle></CardHeader>
        <CardContent className="space-y-4">
          <div className="overflow-x-auto">
            <table className="w-full text-left text-sm">
              <thead>
                <tr className="border-b text-xs uppercase text-neutral-500">
                  <th className="py-2 pr-3">Worker</th>
                  <th className="py-2 pr-3">Schedule</th>
                  <th className="py-2 pr-3">Review group</th>
                  <th className="py-2 pr-3">Sites</th>
                  <th className="py-2 pr-3">Work categories</th>
                  <th className="py-2 pr-3">Recorded work choices</th>
                  <th className="py-2">Action</th>
                </tr>
              </thead>
              <tbody className="divide-y">
                {workspace.workers.map((worker) => (
                  <tr key={worker.employee_id}>
                    <td className="py-2 pr-3 font-medium">{worker.full_name}</td>
                    <td className="py-2 pr-3">{worker.assignment?.schedule?.name ?? '—'}</td>
                    <td className="py-2 pr-3">{worker.assignment?.review_group?.name ?? '—'}</td>
                    <td className="py-2 pr-3">
                      {worker.assignment?.sites.map((s) => `${s.name}${s.status === 'archived' ? ' (archived)' : ''}`).join(', ') || '—'}
                    </td>
                    <td className="py-2 pr-3">
                      {worker.assignment?.work_categories.map((c) => `${c.name}${c.status === 'archived' ? ' (archived)' : ''}`).join(', ') || '—'}
                    </td>
                    <td className="py-2 pr-3">{worker.evidence_count}</td>
                    <td className="py-2">
                      <Button size="sm" variant="outline" onClick={() => selectWorker(worker.employee_id)}>
                        Manage
                      </Button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>

          {selectedEmployeeId !== null && (
            <div className="space-y-4 rounded border p-4">
              <div className="flex items-center justify-between">
                <h2 className="text-lg font-semibold">
                  {detailReady && workerDetail
                    ? `Assign ${workerDetail.employee.full_name}`
                    : 'Loading worker assignment…'}
                </h2>
                <Button size="sm" variant="ghost" onClick={closeWorkerPanel}>
                  Close
                </Button>
              </div>

              {!detailReady || !workerDetail || !draft ? (
                <p className="text-sm text-neutral-600" role="status">Loading worker assignment details…</p>
              ) : (
                <>
                  {hasInvalidArchivedDraft && (
                    <Alert tone="warning">
                      One or more selected options in this draft were archived. Remove or replace archived options before saving.
                    </Alert>
                  )}

                  <form
                    className="space-y-4"
                    onSubmit={(e: FormEvent) => {
                      e.preventDefault();
                      if (!detailReady || saving || hasInvalidArchivedDraft) return;
                      const targetEmployeeId = draft.employeeId;
                      const targetName = workerDetail.employee.full_name;
                      const validSiteIds = draft.siteIds.filter((id) => activeSiteIdSet.has(id));
                      const validCategoryIds = draft.categoryIds.filter((id) => activeCategoryIdSet.has(id));
                      const validPrimarySiteId = draft.primarySiteId && validSiteIds.includes(draft.primarySiteId)
                        ? draft.primarySiteId
                        : (validSiteIds[0] ?? null);
                      void runAssignmentSave(targetEmployeeId, async () => {
                        await workspaceApi.assignWorker(targetEmployeeId, {
                          schedule_id: draft.scheduleId ? Number(draft.scheduleId) : null,
                          review_group_id: draft.groupId ? Number(draft.groupId) : null,
                          site_ids: validSiteIds,
                          primary_site_id: validPrimarySiteId,
                          work_category_ids: validCategoryIds,
                          flexible_hours: draft.flexibleHours,
                        });
                      }, `Updated assignment for ${targetName}.`);
                    }}
                  >
                    <div className="grid gap-4 sm:grid-cols-2">
                      <label className="block text-sm">
                        <span className="mb-1 block font-medium">Schedule</span>
                        <select
                          className="w-full rounded border px-3 py-2 text-sm"
                          disabled={!detailReady || saving}
                          value={draft.scheduleId}
                          onChange={(e) => {
                            const value = e.target.value;
                            setDraft((prev) => (prev && prev.employeeId === selectedEmployeeId ? { ...prev, scheduleId: value } : prev));
                          }}
                        >
                          <option value="">No schedule</option>
                          {archivedDraftSchedule && (
                            <option value={String(archivedDraftSchedule.id)} disabled>
                              {archivedDraftSchedule.name} (archived — choose another)
                            </option>
                          )}
                          {activeSchedules.map((sched) => (
                            <option key={sched.id} value={sched.id}>{sched.name}</option>
                          ))}
                        </select>
                      </label>

                      <label className="block text-sm">
                        <span className="mb-1 block font-medium">Review group</span>
                        <select
                          className="w-full rounded border px-3 py-2 text-sm"
                          disabled={!detailReady || saving}
                          value={draft.groupId}
                          onChange={(e) => {
                            const value = e.target.value;
                            setDraft((prev) => (prev && prev.employeeId === selectedEmployeeId ? { ...prev, groupId: value } : prev));
                          }}
                        >
                          <option value="">No review group</option>
                          {archivedDraftGroup && (
                            <option value={String(archivedDraftGroup.id)} disabled>
                              {archivedDraftGroup.name} (archived — choose another)
                            </option>
                          )}
                          {activeGroups.map((group) => (
                            <option key={group.id} value={group.id}>{group.name}</option>
                          ))}
                        </select>
                      </label>
                    </div>

                    <label className="flex min-h-11 items-start gap-3 text-sm">
                      <input
                        type="checkbox"
                        className="mt-1 h-4 w-4"
                        disabled={!detailReady || saving}
                        checked={draft.flexibleHours}
                        onChange={(e) => {
                          const checked = e.target.checked;
                          setDraft((prev) => (prev && prev.employeeId === selectedEmployeeId ? { ...prev, flexibleHours: checked } : prev));
                        }}
                      />
                      <span>
                        <span className="block font-medium">Flexible hours</span>
                        <span className="block text-neutral-600">
                          They don&apos;t work to a set schedule, so a shift that isn&apos;t on it needs no extra check. On days they are scheduled, early and after-shift clock-in limits still apply.
                        </span>
                      </span>
                    </label>

                    <div className="grid gap-4 sm:grid-cols-2">
                      <div>
                        <p className="mb-1 text-sm font-medium">Allowed sites (active only)</p>
                        <div className="space-y-1 text-sm">
                          {archivedDraftSites.map((site) => (
                            <div key={site.id} className="flex items-center justify-between gap-2 text-neutral-500">
                              <label className="inline-flex items-center gap-2">
                                <input
                                  type="checkbox"
                                  checked
                                  disabled={saving}
                                  onChange={() => toggleSite(site.id)}
                                />
                                <span>{site.name} (archived — uncheck to remove)</span>
                              </label>
                            </div>
                          ))}
                          {activeSites.map((site) => (
                            <div key={site.id} className="flex items-center justify-between gap-2">
                              <label className="inline-flex items-center gap-2">
                                <input
                                  type="checkbox"
                                  disabled={!detailReady || saving}
                                  checked={draft.siteIds.includes(site.id)}
                                  onChange={() => toggleSite(site.id)}
                                />
                                <span>{site.name}</span>
                              </label>
                              {draft.siteIds.includes(site.id) && (
                                <label className="inline-flex items-center gap-1 text-xs text-neutral-600">
                                  <input
                                    type="radio"
                                    name="primary_site"
                                    disabled={!detailReady || saving}
                                    checked={draft.primarySiteId === site.id}
                                    onChange={() => {
                                      setDraft((prev) => (prev && prev.employeeId === selectedEmployeeId ? { ...prev, primarySiteId: site.id } : prev));
                                    }}
                                  />
                                  <span>Primary</span>
                                </label>
                              )}
                            </div>
                          ))}
                        </div>
                      </div>

                      <div>
                        <p className="mb-1 text-sm font-medium">Allowed work categories (active only)</p>
                        <div className="space-y-1 text-sm">
                          {archivedDraftCategories.map((cat) => (
                            <label key={cat.id} className="flex items-center gap-2 text-neutral-500">
                              <input
                                type="checkbox"
                                checked
                                disabled={saving}
                                onChange={() => toggleCategory(cat.id)}
                              />
                              <span>{cat.name} (archived — uncheck to remove)</span>
                            </label>
                          ))}
                          {activeCategories.map((cat) => (
                            <label key={cat.id} className="flex items-center gap-2">
                              <input
                                type="checkbox"
                                disabled={!detailReady || saving}
                                checked={draft.categoryIds.includes(cat.id)}
                                onChange={() => toggleCategory(cat.id)}
                              />
                              <span>{cat.name}</span>
                            </label>
                          ))}
                        </div>
                      </div>
                    </div>

                    <Button type="submit" disabled={!detailReady || saving || hasInvalidArchivedDraft}>
                      Save worker assignment
                    </Button>
                  </form>

                  <div className="border-t pt-4">
                    <h3 className="text-sm font-semibold">Historical work choice evidence</h3>
                    {workerDetail.work_choice_evidence.length > 0 ? (
                      <div className="mt-2 space-y-3">
                        <ul className="divide-y text-sm">
                          {workerDetail.work_choice_evidence.map((item) => (
                            <li key={item.id} className="py-2">
                              <div className="flex flex-wrap items-center justify-between gap-2">
                                <span className="font-medium">
                                  {item.site_name} ({item.site_status}) · {item.work_category_name} ({item.work_category_status})
                                </span>
                                <span className="text-xs text-neutral-500">{item.work_date}</span>
                              </div>
                              {(item.schedule_name || item.review_group_name) && (
                                <p className="text-xs text-neutral-500">
                                  {[
                                    item.schedule_name ? `Schedule: ${item.schedule_name}` : null,
                                    item.review_group_name ? `Review group: ${item.review_group_name}` : null,
                                  ].filter(Boolean).join(' · ')}
                                </p>
                              )}
                              {item.note && <p className="text-xs text-neutral-600">{item.note}</p>}
                            </li>
                          ))}
                        </ul>

                        {evidencePagination && (evidencePagination.total_pages > 1 || evidencePagination.page > 1) && (
                          <div className="flex flex-wrap items-center justify-between gap-2 border-t pt-2 text-xs text-neutral-600">
                            <span>
                              Page {evidencePagination.page} of {evidencePagination.total_pages} ({evidencePagination.total_count} total)
                            </span>
                            <div className="flex items-center gap-2">
                              <Button
                                size="sm"
                                variant="outline"
                                disabled={!evidencePagination.prev_page || detailLoading}
                                onClick={() => {
                                  if (!evidencePagination.prev_page || selectedEmployeeId === null) return;
                                  void loadWorkerDetail(selectedEmployeeId, evidencePagination.prev_page, { preserveDraft: true });
                                }}
                              >
                                Previous
                              </Button>
                              <Button
                                size="sm"
                                variant="outline"
                                disabled={!evidencePagination.next_page || detailLoading}
                                onClick={() => {
                                  if (!evidencePagination.next_page || selectedEmployeeId === null) return;
                                  void loadWorkerDetail(selectedEmployeeId, evidencePagination.next_page, { preserveDraft: true });
                                }}
                              >
                                Next
                              </Button>
                            </div>
                          </div>
                        )}
                      </div>
                    ) : (
                      <p className="mt-1 text-xs text-neutral-500">No work choices recorded yet for this worker.</p>
                    )}
                  </div>
                </>
              )}
            </div>
          )}
        </CardContent>
      </Card>

      <Dialog open={editingSite !== null} onOpenChange={(next) => { if (!next) closeRenameSite(); }}>
        <DialogContent className="w-full max-w-md overflow-x-hidden">
          <DialogHeader>
            <DialogTitle>Rename site</DialogTitle>
            <DialogDescription>
              Update the site name or optional short code. Past shifts keep their recorded site snapshot.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={(e) => { void handleSaveSiteRename(e); }} className="mt-4 space-y-4">
            <div className="space-y-1.5">
              <label htmlFor="rename-site-name" className="block text-sm font-medium text-neutral-800">
                Site name
              </label>
              <Input
                id="rename-site-name"
                value={editSiteName}
                onChange={(e) => {
                  setEditSiteName(e.target.value);
                  if (editSiteError) setEditSiteError('');
                }}
                maxLength={120}
                disabled={savingSiteEdit}
                placeholder="e.g. Tamuning Main Clinic"
              />
            </div>
            <div className="space-y-1.5">
              <label htmlFor="rename-site-code" className="block text-sm font-medium text-neutral-800">
                Code (optional)
              </label>
              <Input
                id="rename-site-code"
                value={editSiteCode}
                onChange={(e) => {
                  setEditSiteCode(e.target.value);
                  if (editSiteError) setEditSiteError('');
                }}
                maxLength={40}
                disabled={savingSiteEdit}
                placeholder="e.g. TAM"
              />
            </div>
            {editSiteError && (
              <p role="alert" className="text-sm text-red-700">
                {editSiteError}
              </p>
            )}
            <DialogFooter className="gap-2">
              <Button type="button" variant="outline" className="min-h-11" disabled={savingSiteEdit} onClick={closeRenameSite}>
                Cancel
              </Button>
              <Button type="submit" className="min-h-11" loading={savingSiteEdit} loadingLabel="Saving…">
                Save changes
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  );
}
