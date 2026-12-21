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
  type CopelandCategory,
  type CopelandDeductionType,
  type CopelandDeductionsResponse,
  type CopelandEmployeeDeduction,
} from '@/services/certified-payroll';
import { CertifiedPayrollOffState } from './CertifiedPayrollOffState';

const CATEGORY_LABELS: Record<CopelandCategory, string> = {
  unclassified: 'Not classified yet',
  statutory: 'Required by law (garnishment or support)',
  permitted_3_5: 'Allowed (29 CFR 3.5)',
  dol_approved_3_6: 'Approved by DOL (29 CFR 3.6)',
  restricted: 'Mainly for the employer (tools, uniforms, housing)',
};

const CATEGORY_HELP: Record<CopelandCategory, string> = {
  unclassified: 'Blocks approval of any paycheck with covered hours until you choose a class.',
  statutory: 'Always allowed. Taxes are handled separately.',
  permitted_3_5: 'Loan repayments, benefits and savings the worker agreed to. Loans must carry no interest or fees.',
  dol_approved_3_6: 'Needs the DOL approval reference, and its end date if it has one.',
  restricted: 'Allowed only with a current DOL approval, and never below the prevailing wage.',
};

function message(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

export function CertifiedPayrollDeductions() {
  const { companyId: rawCompanyId } = useParams();
  const companyId = Number(rawCompanyId);
  const { isClient } = useAuth();
  const { notify } = useFeedback();
  // undefined while loading, null when the module is off.
  const [data, setData] = useState<CopelandDeductionsResponse | null | undefined>();
  const [error, setError] = useState('');
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    if (!Number.isFinite(companyId) || companyId <= 0) return;
    const controller = new AbortController();
    certifiedPayrollApi.listDeductions(companyId, controller.signal)
      .then((result) => { if (!controller.signal.aborted) { setError(''); setData(result); } })
      .catch((problem: unknown) => {
        if (controller.signal.aborted) return;
        if (isCertifiedPayrollOff(problem)) setData(null);
        else setError(message(problem, 'Deductions could not be loaded.'));
      });
    return () => controller.abort();
  }, [companyId, attempt]);

  function reload(done: string) {
    notify({ tone: 'success', message: done });
    setAttempt((value) => value + 1);
  }

  const types = data?.deduction_types ?? [];
  const waiting = types.filter((type) => type.copeland_category === 'unclassified').length;

  return (
    <div className="min-w-0 space-y-6">
      <Header
        title="Deductions on certified pay"
        description="Federal law (the Copeland Act) limits what can come out of pay for covered hours. Classify each deduction once; Payroll checks every covered paycheck against it."
      />
      <div className="mx-auto max-w-5xl space-y-4 px-4 pb-8 sm:px-6">
        <Link to={`/companies/${companyId}/certified-payroll/projects`} className="inline-flex min-h-11 items-center text-sm font-medium text-primary-700 underline">
          Back to projects
        </Link>
        {error && <Alert tone="error">{error}</Alert>}
        {data === undefined && !error && <p role="status" className="text-sm text-neutral-600">Loading deductions…</p>}
        {data === null && <CertifiedPayrollOffState companyId={companyId} canOpenModules={!isClient} />}

        {data && (
          <>
            <Alert tone={waiting > 0 ? 'warning' : 'success'}>
              {waiting > 0
                ? `${waiting} of ${types.length} deduction${types.length === 1 ? '' : 's'} still need a class. A paycheck with covered hours and an unclassified deduction can't be approved.`
                : 'Every deduction has a class.'}
            </Alert>
            {types.length === 0 ? (
              <Card><CardContent className="pt-6 text-sm text-neutral-600">This company has no employee deductions set up.</CardContent></Card>
            ) : (
              <ul className="space-y-4">
                {types.map((type) => (
                  <li key={type.id}>
                    <DeductionCard key={type.id} companyId={companyId} type={type} canManage={data.can_manage} onSaved={reload} />
                  </li>
                ))}
              </ul>
            )}
          </>
        )}
      </div>
    </div>
  );
}

type FormState = { category: CopelandCategory; authorization: boolean; reference: string; expires: string };

function initialForm(type: CopelandDeductionType): FormState {
  return {
    category: type.copeland_category,
    authorization: type.written_authorization_required,
    reference: type.dol_approval_reference ?? '',
    expires: type.dol_approval_expires_on ?? '',
  };
}

function DeductionCard({ companyId, type, canManage, onSaved }: {
  companyId: number;
  type: CopelandDeductionType;
  canManage: boolean;
  onSaved: (done: string) => void;
}) {
  const [form, setForm] = useState<FormState>(() => initialForm(type));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  // When the saved class changes (this card saved, and the server may have
  // normalized it), show what the server holds. A reload for another reason,
  // such as a worker's authorization date, keeps any unsaved class draft.
  const saved = JSON.stringify(initialForm(type));
  const [lastSaved, setLastSaved] = useState(saved);
  if (saved !== lastSaved) {
    setLastSaved(saved);
    setForm(initialForm(type));
  }
  const needsApproval = form.category === 'dol_approved_3_6' || form.category === 'restricted';
  const suggestion = type.suggestion;
  const changed = JSON.stringify(form) !== saved;

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setSaving(true);
    setError('');
    try {
      const { deduction_type: savedType } = await certifiedPayrollApi.updateDeduction(companyId, type.id, {
        copeland_category: form.category,
        written_authorization_required: form.category === 'permitted_3_5' && form.authorization,
        dol_approval_reference: needsApproval ? form.reference.trim() || null : null,
        dol_approval_expires_on: needsApproval && form.reference.trim() ? form.expires || null : null,
      });
      // Show what the server stored even when it matches the old saved value
      // (" WHD-1 " trims back to "WHD-1"), so the input drops the spaces and
      // the button settles. The reload then reconciles as usual.
      setForm(initialForm(savedType));
      onSaved(`Saved ${type.name}.`);
    } catch (problem) {
      setError(message(problem, 'The deduction could not be saved.'));
    } finally {
      setSaving(false);
    }
  }

  function useSuggestion() {
    if (!suggestion) return;
    setForm({ ...form, category: suggestion.category, authorization: Boolean(suggestion.written_authorization_required) });
  }

  return (
    <Card>
      <CardHeader>
        <div className="flex min-w-0 flex-wrap items-center gap-2 [overflow-wrap:anywhere]">
          <CardTitle className="min-w-0">{type.name}</CardTitle>
          <Badge variant="outline">{type.category === 'pre_tax' ? 'Pre-tax' : 'After tax'}</Badge>
          {type.sub_category && <Badge variant="outline">{type.sub_category.replace(/_/g, ' ')}</Badge>}
          {!type.active && <Badge variant="outline">Inactive</Badge>}
          {type.copeland_category === 'unclassified' && <Badge variant="warning">Needs a class</Badge>}
        </div>
      </CardHeader>
      <CardContent className="space-y-4">
        {error && <Alert tone="error">{error}</Alert>}
        {suggestion && type.copeland_category === 'unclassified' && (
          <div className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm">
            <p className="min-w-0 flex-1 basis-56 text-neutral-700">
              <span className="font-medium text-neutral-950">Suggested: {CATEGORY_LABELS[suggestion.category]}.</span> {suggestion.reason}
            </p>
            {canManage && (
              <Button type="button" variant="outline" className="min-h-11" onClick={useSuggestion} aria-label={`Use the suggestion for ${type.name}`}>
                Use suggestion
              </Button>
            )}
          </div>
        )}
        {canManage ? (
          <form onSubmit={(event) => void submit(event)} className="space-y-3" aria-label={`Classify ${type.name}`}>
            <div className="space-y-1">
              <Select label="Class" value={form.category} aria-describedby={`copeland-help-${type.id}`}
                onChange={(event) => setForm({ ...form, category: event.target.value as CopelandCategory })}>
                {(Object.keys(CATEGORY_LABELS) as CopelandCategory[]).map((key) => (
                  <option key={key} value={key}>{CATEGORY_LABELS[key]}</option>
                ))}
              </Select>
              <p id={`copeland-help-${type.id}`} className="text-sm text-neutral-600">{CATEGORY_HELP[form.category]}</p>
            </div>
            {form.category === 'permitted_3_5' && (
              <label className="flex min-h-11 items-start gap-3 text-sm text-neutral-900">
                <input type="checkbox" className="mt-1 h-4 w-4" checked={form.authorization}
                  onChange={(event) => setForm({ ...form, authorization: event.target.checked })} />
                <span>
                  <span className="font-medium">Needs the worker's written authorization</span>
                  <span className="block text-neutral-600">Benefit and savings deductions do. Record each worker's signed date below.</span>
                </span>
              </label>
            )}
            {needsApproval && (
              <div className="grid gap-3 sm:grid-cols-2">
                <Input label="DOL approval reference" maxLength={200} value={form.reference}
                  required={form.category === 'dol_approved_3_6'}
                  onChange={(event) => setForm({ ...form, reference: event.target.value })}
                  helperText="The number or letter date on the DOL approval." />
                <Input label="Approval ends (optional)" type="date" value={form.expires} disabled={!form.reference.trim()}
                  onChange={(event) => setForm({ ...form, expires: event.target.value })} />
              </div>
            )}
            <Button type="submit" className="min-h-11" disabled={saving || !changed}>{saving ? 'Saving…' : 'Save class'}</Button>
          </form>
        ) : (
          <p className="text-sm text-neutral-700">{CATEGORY_LABELS[type.copeland_category]}</p>
        )}
        {type.copeland_category === 'permitted_3_5' && type.written_authorization_required && (
          <AuthorizationList companyId={companyId} type={type} canManage={canManage} onSaved={onSaved} />
        )}
      </CardContent>
    </Card>
  );
}

function AuthorizationList({ companyId, type, canManage, onSaved }: {
  companyId: number;
  type: CopelandDeductionType;
  canManage: boolean;
  onSaved: (done: string) => void;
}) {
  if (type.employee_deductions.length === 0) {
    return <p className="text-sm text-neutral-600">No worker has this deduction yet.</p>;
  }
  return (
    <section aria-label={`Written authorizations for ${type.name}`} className="space-y-2">
      <h3 className="text-sm font-semibold text-neutral-950">Written authorizations</h3>
      <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200">
        {type.employee_deductions.map((row) => (
          <AuthorizationRow key={row.id} companyId={companyId} typeName={type.name} row={row} canManage={canManage} onSaved={onSaved} />
        ))}
      </ul>
    </section>
  );
}

function AuthorizationRow({ companyId, typeName, row, canManage, onSaved }: {
  companyId: number;
  typeName: string;
  row: CopelandEmployeeDeduction;
  canManage: boolean;
  onSaved: (done: string) => void;
}) {
  const [date, setDate] = useState(row.written_authorization_on_file_on ?? '');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  // Only this row's saved date resets this row; other workers' drafts stay.
  const savedDate = row.written_authorization_on_file_on ?? '';
  const [lastSavedDate, setLastSavedDate] = useState(savedDate);
  if (savedDate !== lastSavedDate) {
    setLastSavedDate(savedDate);
    setDate(savedDate);
  }

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setSaving(true);
    setError('');
    try {
      const { employee_deduction: savedRow } = await certifiedPayrollApi.recordDeductionAuthorization(companyId, row.id, date || null);
      setDate(savedRow.written_authorization_on_file_on ?? '');
      onSaved(`Saved ${row.employee_name}'s authorization.`);
    } catch (problem) {
      setError(message(problem, 'The authorization could not be saved.'));
    } finally {
      setSaving(false);
    }
  }

  return (
    <li className="space-y-2 p-3">
      <div className="flex flex-wrap items-center gap-2 [overflow-wrap:anywhere]">
        <span className="font-medium text-neutral-950">{row.employee_name}</span>
        {!row.active && <Badge variant="outline">Inactive</Badge>}
        {!row.written_authorization_on_file_on && <Badge variant="warning">Not on file</Badge>}
      </div>
      {error && <Alert tone="error">{error}</Alert>}
      {canManage ? (
        <form onSubmit={(event) => void save(event)} className="flex flex-wrap items-end gap-2" aria-label={`Authorization for ${row.employee_name}, ${typeName}`}>
          <div className="min-w-0 flex-1 basis-48">
            <Input label="Signed on" type="date" value={date} onChange={(event) => setDate(event.target.value)} />
          </div>
          <Button type="submit" variant="outline" className="min-h-11" disabled={saving || date === (row.written_authorization_on_file_on ?? '')}>
            {saving ? 'Saving…' : 'Save date'}
          </Button>
        </form>
      ) : (
        <p className="text-sm text-neutral-600">{row.written_authorization_on_file_on ? `Signed on ${row.written_authorization_on_file_on}` : 'Not on file'}</p>
      )}
    </li>
  );
}
