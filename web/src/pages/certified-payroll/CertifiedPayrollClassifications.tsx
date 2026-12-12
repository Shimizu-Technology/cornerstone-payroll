import { useEffect, useState, type FormEvent } from 'react';
import { Link, useParams } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { useFeedback } from '@/components/ui/action-feedback';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { useAuth } from '@/contexts/AuthContext';
import {
  certifiedPayrollApi,
  isCertifiedPayrollOff,
  type CertifiedPayrollClassificationRecord,
  type CertifiedPayrollClassificationsResponse,
} from '@/services/certified-payroll';
import { CertifiedPayrollOffState } from './CertifiedPayrollOffState';

type FormState = { code: string; name: string; categoryId: string; occupationKey: string };
const EMPTY_FORM: FormState = { code: '', name: '', categoryId: '', occupationKey: '' };

function message(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

export function CertifiedPayrollClassifications() {
  const { companyId: rawCompanyId } = useParams();
  const companyId = Number(rawCompanyId);
  const { isClient } = useAuth();
  const { notify } = useFeedback();

  // undefined while loading, null when the module is off.
  const [data, setData] = useState<CertifiedPayrollClassificationsResponse | null | undefined>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);
  const [editing, setEditing] = useState<CertifiedPayrollClassificationRecord | 'new' | null>(null);
  // Classifications whose archive or restore is still being saved; a second click is ignored.
  const [pending, setPending] = useState<ReadonlySet<number>>(new Set());

  useEffect(() => {
    if (!Number.isFinite(companyId) || companyId <= 0) return;
    const controller = new AbortController();
    certifiedPayrollApi.listClassifications(companyId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (isCertifiedPayrollOff(problem)) setData(null);
        else setError(message(problem, 'Classifications could not be loaded.'));
      });
    return () => controller.abort();
  }, [companyId, attempt]);

  function reload(done?: string) {
    if (done) notify({ tone: 'success', message: done });
    setEditing(null);
    setAttempt((value) => value + 1);
  }

  function markPending(id: number, on: boolean) {
    setPending((current) => {
      const next = new Set(current);
      if (on) next.add(id); else next.delete(id);
      return next;
    });
  }

  async function setStatus(record: CertifiedPayrollClassificationRecord, status: 'active' | 'archived') {
    if (pending.has(record.id)) return;
    markPending(record.id, true);
    try {
      await certifiedPayrollApi.updateClassification(companyId, record.id, { status });
      reload(status === 'archived' ? `Archived ${record.name}.` : `Restored ${record.name}.`);
    } catch (problem) {
      notify({ tone: 'error', message: message(problem, 'The classification could not be changed.') });
    } finally {
      markPending(record.id, false);
    }
  }

  const active = data?.classifications.filter((row) => row.status === 'active') ?? [];
  const archived = data?.classifications.filter((row) => row.status === 'archived') ?? [];

  return (
    <div className="min-w-0 space-y-6">
      <Header
        title="Classifications"
        description="The crafts and trades you pay and report under, such as Carpenter or Laborer. One list is shared by every certified payroll project."
      />
      <div className="mx-auto max-w-5xl space-y-4 px-4 pb-8 sm:px-6">
        <Link to={`/companies/${companyId}/certified-payroll/projects`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
          Back to projects
        </Link>
        {error && <Alert tone="error">{error}</Alert>}
        {data === undefined && !error && <p role="status" className="text-sm text-neutral-600">Loading classifications…</p>}
        {data === null && <CertifiedPayrollOffState companyId={companyId} canOpenModules={!isClient} />}

        {data && (
          <>
            <Card>
              <CardHeader>
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <CardTitle>Active classifications</CardTitle>
                  {data.can_manage && editing === null && (
                    <Button type="button" className="min-h-11" onClick={() => setEditing('new')}>Add classification</Button>
                  )}
                </div>
              </CardHeader>
              <CardContent className="space-y-4">
                {editing !== null && data.can_manage && (
                  <ClassificationForm
                    key={editing === 'new' ? 'new' : editing.id}
                    companyId={companyId}
                    record={editing === 'new' ? null : editing}
                    categories={data.options.work_categories}
                    onSaved={(name, created) => reload(created ? `Added ${name}.` : `Saved ${name}.`)}
                    onCancel={() => setEditing(null)}
                  />
                )}
                {active.length === 0 ? (
                  <p className="text-sm text-neutral-600">No classifications yet. Add the crafts your wage determinations list.</p>
                ) : (
                  <ul className="divide-y divide-neutral-200">
                    {active.map((row) => (
                      <ClassificationRow key={row.id} record={row} canManage={data.can_manage} busy={pending.has(row.id)}
                        onEdit={() => setEditing(row)} onToggle={() => void setStatus(row, 'archived')} />
                    ))}
                  </ul>
                )}
              </CardContent>
            </Card>

            {archived.length > 0 && (
              <Card>
                <CardHeader><CardTitle>Archived classifications</CardTitle></CardHeader>
                <CardContent>
                  <p className="mb-2 text-sm text-neutral-600">Archived classifications are kept for past reports. Restore one to use it again.</p>
                  <ul className="divide-y divide-neutral-200">
                    {archived.map((row) => (
                      <ClassificationRow key={row.id} record={row} canManage={data.can_manage} busy={pending.has(row.id)}
                        onToggle={() => void setStatus(row, 'active')} />
                    ))}
                  </ul>
                </CardContent>
              </Card>
            )}
          </>
        )}
      </div>
    </div>
  );
}

function ClassificationRow({ record, canManage, busy, onEdit, onToggle }: {
  record: CertifiedPayrollClassificationRecord;
  canManage: boolean;
  busy: boolean;
  onEdit?: () => void;
  onToggle: () => void;
}) {
  const archived = record.status === 'archived';
  return (
    <li className="flex flex-wrap items-start justify-between gap-3 py-3">
      <div className="min-w-0 max-w-full space-y-1 [overflow-wrap:anywhere]">
        <div className="flex flex-wrap items-center gap-2">
          <h3 className="font-medium text-neutral-950">{record.name}</h3>
          <Badge variant="outline">{record.code}</Badge>
          {archived && <Badge variant="outline">Archived</Badge>}
        </div>
        {record.timekeeping_work_category_name && (
          <p className="text-sm text-neutral-600">Clock-in work category: {record.timekeeping_work_category_name}</p>
        )}
        {record.guam_ccpwr_occupation_key && (
          <p className="text-sm text-neutral-600">Guam H-2B occupation: {record.guam_ccpwr_occupation_key}</p>
        )}
      </div>
      {canManage && (
        <div className="flex flex-wrap gap-2">
          {onEdit && <Button type="button" variant="outline" className="min-h-11" onClick={onEdit} aria-label={`Edit ${record.name}`}>Edit</Button>}
          <Button type="button" variant="outline" className="min-h-11" onClick={onToggle} disabled={busy}
            aria-label={`${archived ? 'Restore' : 'Archive'} ${record.name}`}>
            {archived ? 'Restore' : 'Archive'}
          </Button>
        </div>
      )}
    </li>
  );
}

function ClassificationForm({ companyId, record, categories, onSaved, onCancel }: {
  companyId: number;
  record: CertifiedPayrollClassificationRecord | null;
  categories: Array<{ id: number; name: string; code: string | null }>;
  onSaved: (name: string, created: boolean) => void;
  onCancel: () => void;
}) {
  const [form, setForm] = useState<FormState>(record ? {
    code: record.code,
    name: record.name,
    categoryId: record.timekeeping_work_category_id ? String(record.timekeeping_work_category_id) : '',
    occupationKey: record.guam_ccpwr_occupation_key ?? '',
  } : EMPTY_FORM);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setSaving(true);
    setError('');
    const payload = {
      code: form.code.trim(),
      name: form.name.trim(),
      timekeeping_work_category_id: form.categoryId ? Number(form.categoryId) : null,
      guam_ccpwr_occupation_key: form.occupationKey.trim() || null,
    };
    try {
      if (record) await certifiedPayrollApi.updateClassification(companyId, record.id, payload);
      else await certifiedPayrollApi.createClassification(companyId, payload);
      onSaved(payload.name, !record);
    } catch (problem) {
      setError(message(problem, 'The classification could not be saved.'));
      setSaving(false);
    }
  }

  return (
    <form onSubmit={(event) => void submit(event)} className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50 p-4" aria-label={record ? 'Edit classification' : 'Add classification'}>
      {error && <Alert tone="error">{error}</Alert>}
      <div className="grid gap-3 sm:grid-cols-2">
        <Input label="Name" required maxLength={160} value={form.name}
          onChange={(event) => setForm({ ...form, name: event.target.value })}
          helperText="As the wage determination lists it, for example Carpenter (Form Work Only)." />
        <Input label="Code" required maxLength={40} value={form.code}
          onChange={(event) => setForm({ ...form, code: event.target.value })}
          helperText="A short code you use for this trade, such as CARP-FW." />
        <Select label="Clock-in work category (optional)" value={form.categoryId}
          onChange={(event) => setForm({ ...form, categoryId: event.target.value })}>
          <option value="">None</option>
          {/* A category archived since it was linked stays visible, so the stored link isn't hidden. */}
          {record?.timekeeping_work_category_id && !categories.some((category) => category.id === record.timekeeping_work_category_id) && (
            <option value={record.timekeeping_work_category_id}>
              {record.timekeeping_work_category_name ?? 'Linked category'} (no longer active)
            </option>
          )}
          {categories.map((category) => <option key={category.id} value={category.id}>{category.name}</option>)}
        </Select>
        <Input label="Guam H-2B occupation key (optional)" maxLength={80} value={form.occupationKey}
          onChange={(event) => setForm({ ...form, occupationKey: event.target.value })}
          helperText="Leave blank unless you employ H-2B workers in this trade." />
      </div>
      <div className="flex flex-wrap gap-2">
        <Button type="submit" className="min-h-11" disabled={saving}>{saving ? 'Saving…' : 'Save classification'}</Button>
        <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={saving}>Cancel</Button>
      </div>
    </form>
  );
}
