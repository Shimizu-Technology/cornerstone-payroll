import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Download, FileSpreadsheet } from 'lucide-react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatCurrency, formatGuamDateTimeShort } from '@/lib/utils';
import { ApiError } from '@/services/api';
import {
  box12ClassificationsApi,
  type Box12ClassificationInput,
  type Box12ClassificationMethod,
  type Box12ClassificationsWorkspace,
  type Box12CsvPreviewRow,
  type Box12ProposedAmount,
  type Box12EmployeeRow,
  type Box12MethodOption,
  type Box12SourceEntry,
} from '@/services/box12-classifications';

type FilterMode = 'all' | 'unresolved' | 'resolved';

function scopeLabel(scope: Box12SourceEntry['source_scope']): string {
  switch (scope) {
    case 'payroll_item': return 'Native paycheck';
    case 'historical_balance': return 'Historical YTD balance';
    case 'historical_paycheck': return 'Imported check';
  }
}

function StatusBadge({ status }: { status: Box12SourceEntry['status'] }): ReactElement {
  if (status === 'resolved') return <Badge variant="success">Reviewed</Badge>;
  if (status === 'stale') return <Badge variant="danger">Source changed — re-review</Badge>;
  return <Badge variant="warning">Needs review</Badge>;
}

function formatNullableAmount(value: number | null): string {
  if (value === null) return 'Not set';
  return value === 0 ? '$0.00 (reviewed zero)' : formatCurrency(value);
}

function ClassificationDialog({
  employee,
  source,
  year,
  methods,
  onDismiss,
  onSave,
  onRefresh,
}: {
  employee: Box12EmployeeRow;
  source: Box12SourceEntry;
  year: number;
  methods: Box12MethodOption[];
  onDismiss: () => void;
  onSave: (input: Box12ClassificationInput) => Promise<void>;
  onRefresh: () => void;
}): ReactElement {
  const existing = source.classification;
  const nativeTpLocked = source.native_cash_tips_reported !== null;
  const nativeTtLocked = source.native_qualified_overtime_compensation !== null;

  const [tpText, setTpText] = useState(
    !nativeTpLocked && existing?.cash_tips_reported !== null && existing?.cash_tips_reported !== undefined
      ? existing.cash_tips_reported.toFixed(2)
      : '',
  );
  const [ttText, setTtText] = useState(
    !nativeTtLocked && existing?.qualified_overtime_compensation !== null && existing?.qualified_overtime_compensation !== undefined
      ? existing.qualified_overtime_compensation.toFixed(2)
      : '',
  );
  const [method, setMethod] = useState<string>(existing?.classification_method ?? '');
  const [evidence, setEvidence] = useState(existing?.evidence_reference ?? '');
  const [usedDraftTp, setUsedDraftTp] = useState(false);
  const [usedDraftTt, setUsedDraftTt] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [staleConflict, setStaleConflict] = useState(false);

  const selectedMethod = methods.find((entry) => entry.value === method);
  const trimmedTp = tpText.trim();
  const trimmedTt = ttText.trim();
  const trimmedEvidence = evidence.trim();
  const hasAnyAmount = (!nativeTpLocked && trimmedTp !== '') || (!nativeTtLocked && trimmedTt !== '');
  const tpValid = nativeTpLocked || trimmedTp === '' || /^-?\d+(\.\d{1,2})?$/.test(trimmedTp);
  const ttValid = nativeTtLocked || trimmedTt === '' || /^-?\d+(\.\d{1,2})?$/.test(trimmedTt);
  const canSubmit = hasAnyAmount && tpValid && ttValid && method !== '' && trimmedEvidence.length >= 5 && trimmedEvidence.length <= 2000;

  function updateTp(value: string, fromDraft = false) {
    setTpText(value);
    setUsedDraftTp(fromDraft);
  }

  function updateTt(value: string, fromDraft = false) {
    setTtText(value);
    setUsedDraftTt(fromDraft);
  }

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!canSubmit || saving || staleConflict) return;
    setSaving(true);
    setError(null);
    const draftDigest = (usedDraftTp && !nativeTpLocked && trimmedTp !== '') || (usedDraftTt && !nativeTtLocked && trimmedTt !== '')
      ? source.proposal?.digest
      : undefined;
    try {
      await onSave({
        tax_year: year,
        employee_id: employee.employee_id,
        source_scope: source.source_scope,
        payroll_item_id: source.source_scope === 'payroll_item' ? source.source_id : null,
        historical_paycheck_id: source.source_scope === 'historical_paycheck' ? source.source_id : null,
        historical_employee_ytd_balance_id: source.source_scope === 'historical_balance' ? source.source_id : null,
        cash_tips_reported: nativeTpLocked || trimmedTp === '' ? null : trimmedTp,
        qualified_overtime_compensation: nativeTtLocked || trimmedTt === '' ? null : trimmedTt,
        classification_method: method as Box12ClassificationMethod,
        evidence_reference: trimmedEvidence,
        expected_source_digest: source.current_source_digest,
        ...(draftDigest ? { expected_proposal_digest: draftDigest } : {}),
      });
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not save the Box 12 classification.');
      setStaleConflict(err instanceof ApiError && err.status === 409);
    } finally {
      setSaving(false);
    }
  }

  return (
    <Dialog open onOpenChange={(open) => { if (!open && !saving) onDismiss(); }} dismissOnEscape={!saving}>
      <DialogContent className="max-w-lg">
        <DialogHeader>
          <DialogTitle>{existing ? 'Update Box 12 classification' : 'Record Box 12 classification'}</DialogTitle>
          <DialogDescription className="[overflow-wrap:anywhere]">
            {employee.employee_name} · {source.label}
          </DialogDescription>
        </DialogHeader>
        <form className="space-y-4" onSubmit={(event) => void handleSubmit(event)}>
          <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-xs text-neutral-700 space-y-1">
            <p>
              <strong>Source facts (read-only):</strong> Gross {formatCurrency(source.gross_pay)} · Reported tips {formatCurrency(source.reported_tips)}
              {source.overtime_info ? ` · Overtime/premium ${source.overtime_info}` : ''}
            </p>
            <p>
              Leave a field blank if it is not reviewed yet. Enter <strong>0.00</strong> for verified nonqualifying pay (e.g., non-FLSA overtime or non-cash tips with $0 in Box 7). Never calculate TT from an earnings label or multiplier alone — verify FLSA workweek hours and regular rate.
            </p>
            <p>
              If amounts booked in Box 7 tips are actually <strong>mandatory service charges (wages)</strong>, choose the mandatory service charge method — W-2 close-out stays blocked until payroll/reconciliation moves them out of Box 7.
            </p>
            {source.coverage_note && (
              <p className="font-medium text-warning-800">{source.coverage_note}</p>
            )}
          </div>

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            {nativeTpLocked ? (
              <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                <p className="text-xs font-medium text-neutral-700">Box 12 TP — Cash tips</p>
                <p className="mt-1 text-sm font-semibold text-neutral-950">{formatCurrency(source.native_cash_tips_reported!)}</p>
                <p className="mt-0.5 text-xs text-neutral-600">Authoritative native value on paycheck.</p>
              </div>
            ) : (
              <div className="space-y-1.5">
                {source.proposal?.tp && (
                  <ProposedAmount code="TP" proposal={source.proposal.tp} disabled={saving || staleConflict} onUse={(amount) => updateTp(amount, true)} />
                )}
                <Input
                  label="Box 12 TP — Cash tips ($)"
                  inputMode="decimal"
                  placeholder="Blank = unreviewed; 0.00 = zero"
                  value={tpText}
                  onChange={(event) => updateTp(event.target.value, usedDraftTp && event.target.value.trim() !== '')}
                  error={!tpValid ? 'Enter a valid dollar amount (up to 2 decimals).' : undefined}
                  disabled={saving || staleConflict}
                />
                <button
                  type="button"
                  className="text-xs font-semibold text-primary-700 underline"
                  onClick={() => updateTp('0.00')}
                  disabled={saving || staleConflict}
                >
                  Set reviewed $0.00
                </button>
              </div>
            )}

            {nativeTtLocked ? (
              <div className="rounded-lg border border-neutral-200 bg-neutral-50 p-3">
                <p className="text-xs font-medium text-neutral-700">Box 12 TT — Qualified overtime</p>
                <p className="mt-1 text-sm font-semibold text-neutral-950">{formatCurrency(source.native_qualified_overtime_compensation!)}</p>
                <p className="mt-0.5 text-xs text-neutral-600">Authoritative native value on paycheck.</p>
              </div>
            ) : (
              <div className="space-y-1.5">
                {source.proposal?.tt && (
                  <ProposedAmount code="TT" proposal={source.proposal.tt} disabled={saving || staleConflict} onUse={(amount) => updateTt(amount, true)} />
                )}
                {source.proposal?.tt_review_basis && (
                  <p className="text-xs font-medium text-warning-800">{source.proposal.tt_review_basis}</p>
                )}
                <Input
                  label="Box 12 TT — Qualified OT ($)"
                  inputMode="decimal"
                  placeholder="Blank = unreviewed; 0.00 = zero"
                  value={ttText}
                  onChange={(event) => updateTt(event.target.value, usedDraftTt && event.target.value.trim() !== '')}
                  error={!ttValid ? 'Enter a valid dollar amount (up to 2 decimals).' : undefined}
                  disabled={saving || staleConflict}
                />
                <button
                  type="button"
                  className="text-xs font-semibold text-primary-700 underline"
                  onClick={() => updateTt('0.00')}
                  disabled={saving || staleConflict}
                >
                  Set reviewed $0.00
                </button>
              </div>
            )}
          </div>

          <div className="space-y-1">
            <Select
              label="Classification method"
              placeholder="Choose how amounts were verified"
              required
              value={method}
              onChange={(event) => setMethod(event.target.value)}
              disabled={saving || staleConflict}
              options={methods.map((entry) => ({ value: entry.value, label: entry.label }))}
            />
            {method === 'service_charge_wage_reclassification' && !nativeTpLocked ? (
              <p className="rounded-lg border border-warning-200 bg-warning-50 px-2.5 py-2 text-xs text-warning-900">
                Service charges are wages, not tips. Enter $0.00 for tips here and save; Payroll will then block close-out until the payroll correction moves these amounts out of Box 7.
              </p>
            ) : selectedMethod ? (
              <p className="text-xs text-neutral-600">{selectedMethod.description}</p>
            ) : null}
          </div>

          <div className="space-y-1.5">
            <label htmlFor="box12-evidence-reference" className="text-sm font-medium text-neutral-900">
              Evidence reference
            </label>
            <Textarea
              id="box12-evidence-reference"
              rows={3}
              required
              minLength={5}
              maxLength={2000}
              value={evidence}
              onChange={(event) => setEvidence(event.target.value)}
              disabled={saving || staleConflict}
              placeholder="Cite the POS tender export, weekly time/rate worksheet, or employer attestation (5–2,000 characters)."
            />
          </div>

          {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}

          <DialogFooter className="gap-2">
            <Button type="button" variant="outline" disabled={saving} onClick={onDismiss}>Cancel</Button>
            {staleConflict ? (
              <Button type="button" onClick={onRefresh}>Refresh sources</Button>
            ) : (
              <Button type="submit" disabled={!canSubmit} loading={saving} loadingLabel="Saving…">
                Save classification
              </Button>
            )}
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function ProposedAmount({ code, proposal, disabled, onUse }: {
  code: 'TP' | 'TT';
  proposal: Box12ProposedAmount;
  disabled: boolean;
  onUse: (amount: string) => void;
}): ReactElement {
  return (
    <div className="space-y-1 rounded-lg border border-primary-200 bg-primary-50 p-2.5 text-xs text-neutral-800">
      <p className="font-semibold">Draft {code} · {formatCurrency(proposal.amount)}</p>
      <p>{proposal.basis}</p>
      <Button size="sm" variant="outline" type="button" className="min-h-11" disabled={disabled}
        onClick={() => onUse(proposal.amount.toFixed(2))}
      >
        Use draft {code} amount
      </Button>
    </div>
  );
}

function SourceRow({
  employee,
  source,
  canReview,
  allowEdit = true,
  disabledReason,
  onSelect,
  onRemove,
  removingId,
}: {
  employee: Box12EmployeeRow;
  source: Box12SourceEntry;
  canReview: boolean;
  allowEdit?: boolean;
  disabledReason?: string;
  onSelect: (employee: Box12EmployeeRow, source: Box12SourceEntry) => void;
  onRemove: (id: number) => Promise<void>;
  removingId: number | null;
}): ReactElement {
  const cls = source.classification;
  return (
    <div className="rounded-xl border border-neutral-200 bg-white p-3 space-y-2.5 [overflow-wrap:anywhere]">
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="min-w-0 space-y-0.5">
          <div className="flex flex-wrap items-center gap-1.5">
            <Badge variant="outline">{scopeLabel(source.source_scope)}</Badge>
            <span className="text-sm font-semibold text-neutral-950">{source.label}</span>
          </div>
          <p className="text-xs text-neutral-600">
            Gross {formatCurrency(source.gross_pay)} · Reported tips {formatCurrency(source.reported_tips)}
            {source.overtime_info ? ` · Overtime: ${source.overtime_info}` : ''}
          </p>
        </div>
        <div className="flex flex-wrap gap-1.5">
          {source.tip_wage_misclassification && <Badge variant="danger">Wage vs tip correction needed</Badge>}
          <StatusBadge status={source.status} />
        </div>
      </div>

      {source.coverage_note && (
        <p className="rounded-lg border border-warning-200 bg-warning-50 px-2.5 py-2 text-xs text-warning-900">
          {source.coverage_note}
        </p>
      )}

      {source.tip_wage_misclassification && (
        <p className="rounded-lg border border-danger-200 bg-danger-50 px-2.5 py-2 text-xs text-danger-800">
          Amounts booked in Box 7 Social Security tips were reviewed as mandatory service charges or non-tip wages. Issue a corrective paycheck (or historical adjustment) and reconcile affected 941s before close-out.
        </p>
      )}

      <div className="grid grid-cols-1 gap-2 text-xs sm:grid-cols-2">
        <div className="rounded-lg bg-neutral-50 px-2.5 py-2">
          <p className="font-medium text-neutral-600">Box 12 TP (Cash tips)</p>
          <p className="mt-0.5 font-semibold text-neutral-950">
            {source.native_cash_tips_reported !== null
              ? `${formatCurrency(source.native_cash_tips_reported)} (native)`
              : cls
                ? formatNullableAmount(cls.cash_tips_reported)
                : source.uses_unresolved_tip_fallback
                  ? `${formatCurrency(source.effective_cash_tips_reported)} (unresolved preview fallback)`
                  : 'Not set'}
          </p>
        </div>
        <div className="rounded-lg bg-neutral-50 px-2.5 py-2">
          <p className="font-medium text-neutral-600">Box 12 TT (Qualified overtime)</p>
          <p className="mt-0.5 font-semibold text-neutral-950">
            {source.native_qualified_overtime_compensation !== null
              ? `${formatCurrency(source.native_qualified_overtime_compensation)} (native)`
              : cls
                ? formatNullableAmount(cls.qualified_overtime_compensation)
                : 'Not set'}
          </p>
        </div>
      </div>

      {cls && (
        <div className="rounded-lg bg-neutral-50 px-2.5 py-2 text-xs text-neutral-700 space-y-0.5">
          <p className="font-medium text-neutral-900">{cls.classification_method_label}</p>
          <p className="whitespace-pre-wrap">{cls.evidence_reference}</p>
          <p className="text-neutral-600">
            Reviewed by {cls.reviewed_by.name}
            {cls.reviewed_at ? ` on ${formatGuamDateTimeShort(cls.reviewed_at)}` : ''}
          </p>
        </div>
      )}

      {disabledReason && (
        <p className="text-xs text-neutral-600">{disabledReason}</p>
      )}

      {canReview && (!disabledReason || cls) && (
        <div className="flex flex-wrap gap-2">
          {allowEdit && !disabledReason && (
            <Button
              size="sm"
              variant={cls && !cls.stale ? 'outline' : 'primary'}
              className="min-h-11"
              onClick={() => onSelect(employee, source)}
            >
              {cls ? (cls.stale ? 'Re-review' : 'Edit review') : (source.proposal?.tp || source.proposal?.tt) ? 'Review draft amounts' : 'Enter review'}
            </Button>
          )}
          {cls && (
            <Button
              size="sm"
              variant="outline"
              className="min-h-11"
              loading={removingId === cls.id}
              loadingLabel="Removing…"
              onClick={() => void onRemove(cls.id)}
            >
              Remove
            </Button>
          )}
        </div>
      )}
    </div>
  );
}

function CsvPreviewTable({ rows }: { rows: Box12CsvPreviewRow[] }): ReactElement {
  if (rows.length === 0) {
    return <p className="text-sm text-neutral-600">No Box 12 classification rows to preview.</p>;
  }

  return (
    <div className="overflow-x-auto rounded-xl border border-neutral-200">
      <table className="min-w-full divide-y divide-neutral-200 text-left text-xs">
        <thead className="bg-neutral-50 text-neutral-700">
          <tr>
            <th className="px-3 py-2 font-semibold">Employee</th>
            <th className="px-3 py-2 font-semibold">Source</th>
            <th className="px-3 py-2 font-semibold text-right">Reviewed TP</th>
            <th className="px-3 py-2 font-semibold text-right">Effective TP</th>
            <th className="px-3 py-2 font-semibold text-right">Reviewed TT</th>
            <th className="px-3 py-2 font-semibold text-right">Effective TT</th>
            <th className="px-3 py-2 font-semibold">Status</th>
            <th className="px-3 py-2 font-semibold">Method &amp; Evidence</th>
          </tr>
        </thead>
        <tbody className="divide-y divide-neutral-100 bg-white">
          {rows.map((row) => (
            <tr key={`${row.employee_name}-${row.source_scope}-${row.source_reference}`}>
              <td className="px-3 py-2 font-medium text-neutral-950 whitespace-nowrap">{row.employee_name}</td>
              <td className="px-3 py-2 text-neutral-700">{row.source_reference}</td>
              <td className="px-3 py-2 text-right font-mono text-neutral-900 whitespace-nowrap">
                {row.reviewed_tp === null ? '—' : formatCurrency(row.reviewed_tp)}
              </td>
              <td className="px-3 py-2 text-right font-mono text-neutral-900 whitespace-nowrap">
                {formatCurrency(row.effective_tp)}
                {row.uses_unresolved_tip_fallback ? ' *' : ''}
              </td>
              <td className="px-3 py-2 text-right font-mono text-neutral-900 whitespace-nowrap">
                {row.reviewed_tt === null ? '—' : formatCurrency(row.reviewed_tt)}
              </td>
              <td className="px-3 py-2 text-right font-mono text-neutral-900 whitespace-nowrap">
                {formatCurrency(row.effective_tt)}
              </td>
              <td className="px-3 py-2 whitespace-nowrap"><StatusBadge status={row.status} /></td>
              <td className="px-3 py-2 text-neutral-700 max-w-xs [overflow-wrap:anywhere]">
                {row.classification_method ? (
                  <>
                    <span className="font-medium text-neutral-900">{row.classification_method}</span>
                    {row.evidence_reference ? ` — ${row.evidence_reference}` : ''}
                  </>
                ) : '—'}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      <p className="border-t border-neutral-100 bg-neutral-50 px-3 py-1.5 text-[11px] text-neutral-600">
        “—” indicates an unreviewed NULL field (distinct from $0.00 reviewed zero). “*” indicates an unresolved reported-tips preview fallback.
      </p>
    </div>
  );
}

export function Box12Classifications({
  companyId,
  year,
  onSaved,
  onRefresh,
}: {
  companyId: number;
  year: number;
  onSaved: (message: string) => Promise<void>;
  onRefresh: () => Promise<void>;
}): ReactElement {
  const heading = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    if (window.location.hash === '#box12-classifications') {
      heading.current?.scrollIntoView?.();
    }
  }, []);

  const [workspace, setWorkspace] = useState<Box12ClassificationsWorkspace | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [filter, setFilter] = useState<FilterMode>('all');
  const [showCsvPreview, setShowCsvPreview] = useState(false);
  const [downloadingCsv, setDownloadingCsv] = useState(false);
  const [downloadError, setDownloadError] = useState<string | null>(null);
  const [selected, setSelected] = useState<{ employee: Box12EmployeeRow; source: Box12SourceEntry } | null>(null);
  const [removingId, setRemovingId] = useState<number | null>(null);
  const [refreshTick, setRefreshTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    void box12ClassificationsApi.list(companyId, year).then(
      (result) => {
        if (!cancelled) {
          setWorkspace(result.data);
          setLoadError(null);
        }
      },
      (err: unknown) => {
        if (!cancelled) setLoadError(err instanceof Error ? err.message : 'Could not load Box 12 classifications.');
      },
    );
    return () => { cancelled = true; };
  }, [companyId, year, refreshTick]);

  function reloadAll() {
    setSelected(null);
    setLoadError(null);
    setRefreshTick((tick) => tick + 1);
    void onRefresh();
  }

  async function handleDownloadCsv() {
    setDownloadingCsv(true);
    setDownloadError(null);
    try {
      const { blob, filename } = await box12ClassificationsApi.downloadCsvPreview(companyId, year);
      const url = URL.createObjectURL(blob);
      const anchor = document.createElement('a');
      anchor.href = url;
      anchor.download = filename ?? `w2gu_box12_classifications_${year}.csv`;
      document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      URL.revokeObjectURL(url);
    } catch (err) {
      setDownloadError(err instanceof Error ? err.message : 'Could not download CSV preview.');
    } finally {
      setDownloadingCsv(false);
    }
  }

  async function handleRemove(id: number) {
    setRemovingId(id);
    try {
      await box12ClassificationsApi.remove(companyId, id);
      setRefreshTick((tick) => tick + 1);
      await onSaved('Removed Box 12 classification.');
    } catch (err) {
      setLoadError(err instanceof Error ? err.message : 'Could not remove Box 12 classification.');
    } finally {
      setRemovingId(null);
    }
  }

  const employees = workspace?.employees ?? [];
  const isEmployeeActionNeeded = (employee: Box12EmployeeRow): boolean =>
    employee.missing_tip_classification ||
    employee.missing_qualified_overtime ||
    employee.tip_wage_misclassification === true ||
    employee.missing_box14b_occupation_code === true;
  const filteredEmployees = employees.filter((employee) => {
    const unresolved = isEmployeeActionNeeded(employee);
    if (filter === 'unresolved') return unresolved;
    if (filter === 'resolved') return !unresolved;
    return true;
  });

  // No one to check: one line instead of a card of zeros.
  if (workspace && !loadError && employees.length === 0) {
    return (
      <section aria-labelledby="box12-classifications" className="rounded-2xl border border-neutral-200/80 bg-white px-4 py-3 sm:px-5">
        <h2 ref={heading} id="box12-classifications" className="scroll-mt-24 text-base font-display font-bold text-neutral-950">Tips and overtime on the W-2 (Box 12 TP and TT)</h2>
        <p className="text-sm text-neutral-600">No employees have tips or overtime to check for {year}.</p>
      </section>
    );
  }

  return (
    <section aria-labelledby="box12-classifications">
      <Card>
        <CardHeader className="space-y-2">
          <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
            <div className="min-w-0">
              <h2
                ref={heading}
                id="box12-classifications"
                className="scroll-mt-24 text-base font-display font-bold text-neutral-950"
              >
                Tips and overtime on the W-2 (Box 12 TP and TT)
              </h2>
              <CardDescription className="mt-1">
                Reporting-only reviewed cash tips (TP) and FLSA qualified overtime premiums (TT) for {year} W-2GUs. Committed and imported checks are never modified.
              </CardDescription>
            </div>
            {workspace && workspace.csv_preview_rows.length > 0 && (
              <div className="flex flex-wrap gap-2">
                <Button
                  size="sm"
                  variant="outline"
                  className="min-h-11"
                  onClick={() => setShowCsvPreview((open) => !open)}
                >
                  <FileSpreadsheet className="mr-1.5 h-4 w-4" aria-hidden="true" />
                  {showCsvPreview ? 'Hide CSV preview' : 'Preview CSV'}
                </Button>
                <Button
                  size="sm"
                  variant="outline"
                  className="min-h-11"
                  loading={downloadingCsv}
                  loadingLabel="Downloading…"
                  onClick={() => void handleDownloadCsv()}
                >
                  <Download className="mr-1.5 h-4 w-4" aria-hidden="true" />
                  Download CSV
                </Button>
              </div>
            )}
          </div>
        </CardHeader>

        <CardContent className="space-y-4">
          {loadError && (
            <div className="space-y-2">
              <p role="alert" className="text-sm text-danger-700">{loadError}</p>
              <Button size="sm" variant="outline" onClick={reloadAll}>Try again</Button>
            </div>
          )}

          {downloadError && <p role="alert" className="text-sm text-danger-700">{downloadError}</p>}

          {!workspace && !loadError && (
            <p role="status" className="text-sm text-neutral-600">Loading Box 12 classifications…</p>
          )}

          {workspace && (
            <>
              <div className="grid grid-cols-2 gap-2.5 sm:grid-cols-4">
                <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                  <p className="text-xs font-medium text-neutral-600">Unresolved tips</p>
                  <p className="mt-1 text-lg font-bold text-neutral-950">{workspace.summary.unresolved_tip_employees}</p>
                </div>
                <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                  <p className="text-xs font-medium text-neutral-600">Unresolved overtime</p>
                  <p className="mt-1 text-lg font-bold text-neutral-950">{workspace.summary.unresolved_overtime_employees}</p>
                </div>
                <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                  <p className="text-xs font-medium text-neutral-600">Total Box 12 TP</p>
                  <p className="mt-1 text-lg font-bold text-neutral-950">{formatCurrency(workspace.summary.total_box12_tp)}</p>
                </div>
                <div className="rounded-xl border border-neutral-200 bg-neutral-50 p-3">
                  <p className="text-xs font-medium text-neutral-600">Total Box 12 TT</p>
                  <p className="mt-1 text-lg font-bold text-neutral-950">{formatCurrency(workspace.summary.total_box12_tt)}</p>
                </div>
              </div>

              {workspace.summary.stale_classification_count > 0 && (
                <p role="alert" className="rounded-lg border border-danger-200 bg-danger-50 px-3 py-2 text-sm text-danger-800">
                  {workspace.summary.stale_classification_count} reviewed classification{workspace.summary.stale_classification_count === 1 ? ' is' : 's are'} stale because the underlying payroll source changed. Re-review before marking W-2s ready.
                </p>
              )}

              {showCsvPreview && (
                <div className="space-y-2">
                  <h3 className="text-sm font-semibold text-neutral-900">CSV preview ({workspace.csv_preview_rows.length} rows)</h3>
                  <CsvPreviewTable rows={workspace.csv_preview_rows} />
                </div>
              )}

              {employees.length === 0 ? (
                <p className="text-sm text-neutral-600">No employees require Box 12 TP or TT classification review for {year}.</p>
              ) : (
                <>
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <div className="-m-2 flex min-w-0 flex-nowrap gap-1.5 overflow-x-auto p-2" role="group" aria-label="Filter employees" data-scroll-row>
                      {([
                        ['all', `All (${employees.length})`],
                        ['unresolved', `Needs review (${employees.filter(isEmployeeActionNeeded).length})`],
                        ['resolved', `Reviewed (${employees.filter((e) => !isEmployeeActionNeeded(e)).length})`],
                      ] as const).map(([key, label]) => (
                        <Button
                          key={key}
                          size="sm"
                          variant={filter === key ? 'primary' : 'outline'}
                          className="min-h-10 shrink-0"
                          onClick={() => setFilter(key)}
                        >
                          {label}
                        </Button>
                      ))}
                    </div>
                    {!workspace.can_review && (
                      <p className="text-xs text-neutral-600">Filing review access is required to record classifications.</p>
                    )}
                  </div>

                  {filteredEmployees.length === 0 ? (
                    <p className="text-sm text-neutral-600">No employees match this filter.</p>
                  ) : (
                    <ul className="space-y-3">
                      {filteredEmployees.map((employee) => {
                        const unresolved = isEmployeeActionNeeded(employee);
                        return (
                          <li key={employee.employee_id} className="rounded-2xl border border-neutral-200 bg-neutral-50/50 p-3.5 space-y-3 sm:p-4">
                            <div className="flex flex-wrap items-start justify-between gap-2">
                              <div className="min-w-0 space-y-1">
                                <h3 className="text-sm font-bold text-neutral-950 [overflow-wrap:anywhere]">{employee.employee_name}</h3>
                                <p className="text-xs text-neutral-700">
                                  Annual TP {formatCurrency(employee.box12_tp)}
                                  {employee.unresolved_tip_preview ? ' (includes unresolved fallback)' : ''}
                                  {' · '}Annual TT {formatCurrency(employee.box12_tt)}
                                  {employee.box14b_tipped_occupation_codes.length > 0
                                    ? ` · Box 14b: ${employee.box14b_tipped_occupation_codes.join(', ')}`
                                    : ''}
                                </p>
                              </div>
                              <div className="flex flex-wrap gap-1.5">
                                {employee.missing_tip_classification && <Badge variant="danger">Tips unreviewed</Badge>}
                                {employee.missing_qualified_overtime && <Badge variant="danger">OT unreviewed</Badge>}
                                {employee.tip_wage_misclassification && <Badge variant="danger">Wage vs tip correction needed</Badge>}
                                {employee.missing_box14b_occupation_code && <Badge variant="danger">Box 14b gap</Badge>}
                                {!unresolved && <Badge variant="success">Complete</Badge>}
                              </div>
                            </div>

                            <div className="space-y-2.5">
                              {employee.sources.map((source) => (
                                <div key={`${source.source_scope}:${source.source_id}`} className="space-y-2">
                                  <SourceRow
                                    employee={employee}
                                    source={source}
                                    canReview={workspace.can_review}
                                    disabledReason={
                                      source.source_scope === 'historical_balance' && source.has_paycheck_classifications
                                        ? 'Individual imported checks have recorded classifications below. Remove check-level reviews first to classify at the balance level.'
                                        : undefined
                                    }
                                    onSelect={(emp, src) => setSelected({ employee: emp, source: src })}
                                    onRemove={handleRemove}
                                    removingId={removingId}
                                  />

                                  {source.source_scope === 'historical_balance' &&
                                    (source.paychecks?.length ?? 0) > 0 &&
                                    !source.classification &&
                                    (!source.requires_balance_review || source.has_paycheck_classifications) && (
                                    <details
                                      className="rounded-xl border border-neutral-200 bg-white px-3 py-2"
                                      open={Boolean(source.requires_balance_review && source.has_paycheck_classifications)}
                                    >
                                      <summary className="min-h-10 cursor-pointer py-1.5 text-xs font-semibold text-primary-700 underline">
                                        {source.requires_balance_review
                                          ? `Invalidated check-level reviews (${source.paychecks!.filter((p) => p.classification).length}) — remove to review full bridge balance`
                                          : `Or classify individual imported checks (${source.paychecks!.length})`}
                                      </summary>
                                      <div className="mt-2 space-y-2 pb-1">
                                        {source.paychecks!
                                          .filter((check) => !source.requires_balance_review || check.classification)
                                          .map((check) => (
                                            <SourceRow
                                              key={`historical_paycheck:${check.source_id}`}
                                              employee={employee}
                                              source={check}
                                              canReview={workspace.can_review}
                                              allowEdit={!source.requires_balance_review}
                                              disabledReason={
                                                source.requires_balance_review
                                                  ? 'This check review is invalidated by the updated bridge balance. Remove it, then review the full historical YTD balance above.'
                                                  : undefined
                                              }
                                              onSelect={(emp, src) => setSelected({ employee: emp, source: src })}
                                              onRemove={handleRemove}
                                              removingId={removingId}
                                            />
                                          ))}
                                      </div>
                                    </details>
                                  )}
                                </div>
                              ))}
                            </div>
                          </li>
                        );
                      })}
                    </ul>
                  )}
                </>
              )}
            </>
          )}
        </CardContent>
      </Card>

      {selected && workspace && (
        <ClassificationDialog
          key={`${selected.source.source_scope}:${selected.source.source_id}`}
          employee={selected.employee}
          source={selected.source}
          year={year}
          methods={workspace.methods}
          onDismiss={() => setSelected(null)}
          onRefresh={reloadAll}
          onSave={async (input) => {
            await box12ClassificationsApi.upsert(companyId, input);
            setSelected(null);
            setRefreshTick((tick) => tick + 1);
            await onSaved(`Saved Box 12 classification for ${selected.employee.employee_name}.`);
          }}
        />
      )}
    </section>
  );
}
