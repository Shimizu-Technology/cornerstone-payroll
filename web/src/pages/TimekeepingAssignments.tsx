import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { ApiError } from '@/services/api';
import {
  timekeepingAssignmentsApi,
  type TimekeepingAssignmentsWorkspace,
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

function formatMinutes(minutes: number): string {
  const h24 = Math.floor(minutes / 60) % 24;
  const mins = minutes % 60;
  const suffix = h24 >= 12 ? 'PM' : 'AM';
  const h12 = h24 % 12 === 0 ? 12 : h24 % 12;
  return `${h12}:${String(mins).padStart(2, '0')} ${suffix}`;
}

function parseTimeToMinutes(value: string): number {
  const [h, m] = value.split(':').map((part) => Number(part));
  if (!Number.isInteger(h) || !Number.isInteger(m)) return 480;
  return h * 60 + m;
}

export default function TimekeepingAssignments() {
  const [workspace, setWorkspace] = useState<TimekeepingAssignmentsWorkspace | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [switchedOff, setSwitchedOff] = useState(false);
  const [feedback, setFeedback] = useState('');

  // Catalog form state
  const [siteName, setSiteName] = useState('');
  const [siteCode, setSiteCode] = useState('');
  const [groupName, setGroupName] = useState('');
  const [categoryName, setCategoryName] = useState('');
  const [scheduleName, setScheduleName] = useState('');
  const [scheduleStart, setScheduleStart] = useState('08:00');
  const [scheduleEnd, setScheduleEnd] = useState('17:00');
  const [scheduleDays, setScheduleDays] = useState<number[]>([1, 2, 3, 4, 5]);
  const [scheduleCrossesMidnight, setScheduleCrossesMidnight] = useState(false);

  // Worker assignment state
  const [selectedEmployeeId, setSelectedEmployeeId] = useState<number | null>(null);
  const [workerDetail, setWorkerDetail] = useState<TimekeepingWorkerDetail | null>(null);
  const [assignScheduleId, setAssignScheduleId] = useState('');
  const [assignGroupId, setAssignGroupId] = useState('');
  const [assignSiteIds, setAssignSiteIds] = useState<number[]>([]);
  const [assignPrimarySiteId, setAssignPrimarySiteId] = useState<number | null>(null);
  const [assignCategoryIds, setAssignCategoryIds] = useState<number[]>([]);
  const [saving, setSaving] = useState(false);

  const loadWorkspace = useCallback(async () => {
    setLoading(true);
    setError('');
    setSwitchedOff(false);
    try {
      const data = await timekeepingAssignmentsApi.getWorkspace();
      setWorkspace(data);
    } catch (err) {
      if (err instanceof ApiError && err.status === 404) {
        setSwitchedOff(true);
      } else {
        setError(err instanceof Error ? err.message : 'Failed to load schedules and work choices.');
      }
    } finally {
      setLoading(false);
    }
  }, []);

  const loadWorkerDetail = useCallback(async (employeeId: number) => {
    try {
      const detail = await timekeepingAssignmentsApi.getWorkerDetail(employeeId);
      setWorkerDetail(detail);
      const current = detail.current_assignment;
      setAssignScheduleId(current?.schedule?.status === 'active' ? String(current.schedule.id) : '');
      setAssignGroupId(current?.review_group?.status === 'active' ? String(current.review_group.id) : '');
      const activeSites = (current?.sites ?? []).filter((s) => s.status === 'active');
      setAssignSiteIds(activeSites.map((s) => s.id));
      const primary = activeSites.find((s) => s.is_primary) ?? activeSites[0] ?? null;
      setAssignPrimarySiteId(primary ? primary.id : null);
      const activeCategories = (current?.work_categories ?? []).filter((c) => c.status === 'active');
      setAssignCategoryIds(activeCategories.map((c) => c.id));
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load worker assignment detail.');
    }
  }, []);

  useEffect(() => {
    void loadWorkspace();
  }, [loadWorkspace]);

  useEffect(() => {
    if (selectedEmployeeId !== null) {
      void loadWorkerDetail(selectedEmployeeId);
    }
  }, [selectedEmployeeId, loadWorkerDetail]);

  async function runAction(action: () => Promise<void>, successMessage: string) {
    setSaving(true);
    setError('');
    setFeedback('');
    try {
      await action();
      setFeedback(successMessage);
      await loadWorkspace();
      if (selectedEmployeeId !== null) {
        await loadWorkerDetail(selectedEmployeeId);
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Action failed.');
    } finally {
      setSaving(false);
    }
  }

  function toggleDay(day: number) {
    setScheduleDays((prev) => (prev.includes(day) ? prev.filter((d) => d !== day) : [...prev, day].sort()));
  }

  function toggleSite(id: number) {
    setAssignSiteIds((prev) => {
      const next = prev.includes(id) ? prev.filter((item) => item !== id) : [...prev, id];
      if (assignPrimarySiteId === id && !next.includes(id)) {
        setAssignPrimarySiteId(next[0] ?? null);
      } else if (assignPrimarySiteId === null && next.length > 0) {
        setAssignPrimarySiteId(next[0]);
      }
      return next;
    });
  }

  function toggleCategory(id: number) {
    setAssignCategoryIds((prev) => (prev.includes(id) ? prev.filter((item) => item !== id) : [...prev, id]));
  }

  if (loading) {
    return <div className="p-6 text-sm text-neutral-600">Loading schedules and work choices…</div>;
  }

  if (switchedOff) {
    return (
      <div className="p-6">
        <Alert variant="warning">
          Phone clock is switched off for this company. Turn on the demo Phone clock module switch to manage schedules and work choices.
        </Alert>
      </div>
    );
  }

  if (!workspace) {
    return (
      <div className="p-6">
        <Alert variant="error">{error || 'Unable to load schedules and work choices.'}</Alert>
      </div>
    );
  }

  const activeSites = workspace.sites.filter((s) => s.status === 'active');
  const activeGroups = workspace.review_groups.filter((g) => g.status === 'active');
  const activeCategories = workspace.work_categories.filter((c) => c.status === 'active');
  const activeSchedules = workspace.schedules.filter((s) => s.status === 'active');

  return (
    <div className="space-y-6 p-6">
      <div>
        <h1 className="text-2xl font-semibold">Schedules & work choices</h1>
        <p className="mt-1 text-sm text-neutral-600">
          Assign representative schedules, sites, review groups, and work categories for demo timekeeping. Archived choices stay out of new work while preserving historical evidence.
        </p>
      </div>

      {error && <Alert variant="error">{error}</Alert>}
      {feedback && <Alert variant="success">{feedback}</Alert>}

      <div className="grid gap-4 lg:grid-cols-2">
        <Card>
          <CardHeader><CardTitle>Sites</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <form
              className="flex flex-wrap gap-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!siteName.trim()) return;
                void runAction(async () => {
                  await timekeepingAssignmentsApi.createSite({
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
            <ul className="divide-y text-sm">
              {workspace.sites.map((site) => (
                <li key={site.id} className="flex items-center justify-between py-2">
                  <span>
                    {site.name}{site.code ? ` (${site.code})` : ''}
                  </span>
                  <div className="flex items-center gap-2">
                    <Badge variant={site.status === 'active' ? 'success' : 'secondary'}>{site.status}</Badge>
                    {site.status === 'active' && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={saving}
                        onClick={() => {
                          void runAction(async () => {
                            await timekeepingAssignmentsApi.archiveSite(site.id);
                          }, `Archived site ${site.name}.`);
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
          <CardHeader><CardTitle>Review groups</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <form
              className="flex gap-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!groupName.trim()) return;
                void runAction(async () => {
                  await timekeepingAssignmentsApi.createReviewGroup({ name: groupName.trim() });
                  setGroupName('');
                }, 'Review group added.');
              }}
            >
              <Input value={groupName} onChange={(e) => setGroupName(e.target.value)} placeholder="Review group name" aria-label="Review group name" className="flex-1" />
              <Button type="submit" disabled={saving || !groupName.trim()}>Add group</Button>
            </form>
            <ul className="divide-y text-sm">
              {workspace.review_groups.map((group) => (
                <li key={group.id} className="flex items-center justify-between py-2">
                  <span>{group.name}</span>
                  <div className="flex items-center gap-2">
                    <Badge variant={group.status === 'active' ? 'success' : 'secondary'}>{group.status}</Badge>
                    {group.status === 'active' && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={saving}
                        onClick={() => {
                          void runAction(async () => {
                            await timekeepingAssignmentsApi.archiveReviewGroup(group.id);
                          }, `Archived review group ${group.name}.`);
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
          <CardHeader><CardTitle>Work categories</CardTitle></CardHeader>
          <CardContent className="space-y-3">
            <form
              className="flex gap-2"
              onSubmit={(e: FormEvent) => {
                e.preventDefault();
                if (!categoryName.trim()) return;
                void runAction(async () => {
                  await timekeepingAssignmentsApi.createWorkCategory({ name: categoryName.trim() });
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
                    <Badge variant={cat.status === 'active' ? 'success' : 'secondary'}>{cat.status}</Badge>
                    {cat.status === 'active' && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={saving}
                        onClick={() => {
                          void runAction(async () => {
                            await timekeepingAssignmentsApi.archiveWorkCategory(cat.id);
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
                void runAction(async () => {
                  await timekeepingAssignmentsApi.createSchedule({
                    name: scheduleName.trim(),
                    workdays: scheduleDays,
                    start_time_minutes: parseTimeToMinutes(scheduleStart),
                    end_time_minutes: parseTimeToMinutes(scheduleEnd),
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
                <Button type="submit" size="sm" disabled={saving || !scheduleName.trim() || scheduleDays.length === 0}>
                  Add schedule
                </Button>
              </div>
            </form>
            <ul className="divide-y text-sm">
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
                    <Badge variant={sched.status === 'active' ? 'success' : 'secondary'}>{sched.status}</Badge>
                    {sched.status === 'active' && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={saving}
                        onClick={() => {
                          void runAction(async () => {
                            await timekeepingAssignmentsApi.archiveSchedule(sched.id);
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
                  <th className="py-2 pr-3">Evidence</th>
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
                      <Button size="sm" variant="outline" onClick={() => setSelectedEmployeeId(worker.employee_id)}>
                        Manage
                      </Button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>

          {selectedEmployeeId !== null && workerDetail && (
            <div className="space-y-4 rounded border p-4">
              <div className="flex items-center justify-between">
                <h2 className="text-lg font-semibold">Assign {workerDetail.employee.full_name}</h2>
                <Button size="sm" variant="ghost" onClick={() => { setSelectedEmployeeId(null); setWorkerDetail(null); }}>
                  Close
                </Button>
              </div>

              <form
                className="space-y-4"
                onSubmit={(e: FormEvent) => {
                  e.preventDefault();
                  void runAction(async () => {
                    await timekeepingAssignmentsApi.assignWorker(selectedEmployeeId, {
                      schedule_id: assignScheduleId ? Number(assignScheduleId) : null,
                      review_group_id: assignGroupId ? Number(assignGroupId) : null,
                      site_ids: assignSiteIds,
                      primary_site_id: assignPrimarySiteId,
                      work_category_ids: assignCategoryIds,
                    });
                  }, `Updated assignment for ${workerDetail.employee.full_name}.`);
                }}
              >
                <div className="grid gap-4 sm:grid-cols-2">
                  <label className="block text-sm">
                    <span className="mb-1 block font-medium">Schedule</span>
                    <select
                      className="w-full rounded border px-3 py-2 text-sm"
                      value={assignScheduleId}
                      onChange={(e) => setAssignScheduleId(e.target.value)}
                    >
                      <option value="">No schedule</option>
                      {activeSchedules.map((sched) => (
                        <option key={sched.id} value={sched.id}>{sched.name}</option>
                      ))}
                    </select>
                  </label>

                  <label className="block text-sm">
                    <span className="mb-1 block font-medium">Review group</span>
                    <select
                      className="w-full rounded border px-3 py-2 text-sm"
                      value={assignGroupId}
                      onChange={(e) => setAssignGroupId(e.target.value)}
                    >
                      <option value="">No review group</option>
                      {activeGroups.map((group) => (
                        <option key={group.id} value={group.id}>{group.name}</option>
                      ))}
                    </select>
                  </label>
                </div>

                <div className="grid gap-4 sm:grid-cols-2">
                  <div>
                    <p className="mb-1 text-sm font-medium">Allowed sites (active only)</p>
                    <div className="space-y-1 text-sm">
                      {activeSites.map((site) => (
                        <div key={site.id} className="flex items-center justify-between gap-2">
                          <label className="inline-flex items-center gap-2">
                            <input type="checkbox" checked={assignSiteIds.includes(site.id)} onChange={() => toggleSite(site.id)} />
                            <span>{site.name}</span>
                          </label>
                          {assignSiteIds.includes(site.id) && (
                            <label className="inline-flex items-center gap-1 text-xs text-neutral-600">
                              <input
                                type="radio"
                                name="primary_site"
                                checked={assignPrimarySiteId === site.id}
                                onChange={() => setAssignPrimarySiteId(site.id)}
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
                      {activeCategories.map((cat) => (
                        <label key={cat.id} className="flex items-center gap-2">
                          <input type="checkbox" checked={assignCategoryIds.includes(cat.id)} onChange={() => toggleCategory(cat.id)} />
                          <span>{cat.name}</span>
                        </label>
                      ))}
                    </div>
                  </div>
                </div>

                <Button type="submit" disabled={saving}>Save worker assignment</Button>
              </form>

              <div className="border-t pt-4">
                <h3 className="text-sm font-semibold">Historical work choice evidence</h3>
                {workerDetail.work_choice_evidence.length > 0 ? (
                  <ul className="mt-2 divide-y text-sm">
                    {workerDetail.work_choice_evidence.map((item) => (
                      <li key={item.id} className="py-2">
                        <div className="flex flex-wrap items-center justify-between gap-2">
                          <span className="font-medium">
                            {item.site_name} ({item.site_status}) · {item.work_category_name} ({item.work_category_status})
                          </span>
                          <span className="text-xs text-neutral-500">{item.work_date}</span>
                        </div>
                        {item.note && <p className="text-xs text-neutral-600">{item.note}</p>}
                      </li>
                    ))}
                  </ul>
                ) : (
                  <p className="mt-1 text-xs text-neutral-500">No work choices recorded yet for this worker.</p>
                )}
              </div>
            </div>
          )}
        </CardContent>
      </Card>
    </div>
  );
}
