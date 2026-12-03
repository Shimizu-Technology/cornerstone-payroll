import { useId, useState, type ReactElement } from 'react';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatCurrency, formatDate, formatGuamDateTimeShort } from '@/lib/utils';
import type { BridgeOverlap, BridgeOverlapDecision, BridgeOverlapDisposition, YearEndChecklist } from '@/lib/year-end';
import { ApiError, yearEndApi } from '@/services/api';
import { StaleReviewNotice } from './StaleReview';
import { useStaleReview } from './useStaleReview';
import { useStillMounted } from './useStillMounted';

const DISPOSITION_LABELS: Record<BridgeOverlapDisposition, string> = {
  distinct: 'Its own payment',
  duplicate: 'Same payment as imported check',
  pending: 'Needs more evidence',
};

type ImportedPaycheck = BridgeOverlap['imported_paychecks'][number];

function importedLabel(check: ImportedPaycheck) {
  if (check.check_number) return `check #${check.check_number}`;
  return check.source_row_number == null ? `paycheck ID ${check.id}` : `paycheck (source row ${check.source_row_number})`;
}

function Evidence({ overlap }: { overlap: BridgeOverlap }): ReactElement {
  const native = overlap.payroll_item;
  const checks = overlap.imported_paychecks;
  return (
    <div className="space-y-3 text-sm">
      <div className="rounded-lg bg-neutral-50 p-3">
        <p className="font-semibold">Cornerstone paycheck #{native.id}</p>
        <p className="mt-1 [overflow-wrap:anywhere]">
          {formatDate(native.paid_on)} · {native.check_number ? `Check #${native.check_number}` : 'No check number'} · {formatCurrency(native.gross_pay)} gross · {formatCurrency(native.net_pay)} net
        </p>
        {native.paid_on !== native.period_pay_date && <p className="mt-1 text-neutral-600">Pay run date {formatDate(native.period_pay_date)}</p>}
      </div>
      <div>
        <h4 className="font-semibold">Imported paychecks</h4>
        {checks.length === 0 ? <p className="mt-1 text-neutral-600">This import has no paychecks for this employee.</p> : (
          <ul className="mt-1 divide-y divide-neutral-200">
            {checks.map((check) => {
              const diffs = [
                check.pay_date !== native.paid_on && 'pay date',
                check.check_number !== native.check_number && 'check number',
                Number(check.gross_pay) !== Number(native.gross_pay) && 'gross pay',
                Number(check.net_pay) !== Number(native.net_pay) && 'net pay',
              ].filter(Boolean);
              return (
                <li key={check.id} className="py-2 [overflow-wrap:anywhere]">
                  <p><span className="font-medium capitalize">{importedLabel(check)}</span>{check.source_row_number != null && check.check_number && ` · Source row ${check.source_row_number}`}</p>
                  <p>{formatDate(check.pay_date)} · {formatCurrency(check.gross_pay)} gross · {formatCurrency(check.net_pay)} net</p>
                  <p className="text-neutral-600">
                    {diffs.length > 0 ? `Differs in ${diffs.join(', ')}.` : 'The displayed payment details match.'}
                    {check.already_claimed && ' Already matched to another Cornerstone paycheck.'}
                    {!check.eligible_target && " This imported paycheck can't be selected for a match."}
                  </p>
                </li>
              );
            })}
          </ul>
        )}
      </div>
    </div>
  );
}

function historyLabel(decision: BridgeOverlapDecision, checks: ImportedPaycheck[]) {
  if (decision.disposition !== 'duplicate') return DISPOSITION_LABELS[decision.disposition];
  const target = checks.find((check) => check.id === decision.historical_paycheck_id);
  return target ? `Same payment as imported ${importedLabel(target)}` : `Same payment as imported paycheck ID ${decision.historical_paycheck_id}`;
}

function DecisionForm({ overlap, checklist, onSaved, onRefresh }: {
  overlap: BridgeOverlap;
  checklist: YearEndChecklist;
  onSaved: (message: string) => Promise<void>;
  onRefresh: () => Promise<void>;
}): ReactElement {
  const id = useId();
  const latest = overlap.history[0];
  const checks = overlap.imported_paychecks;
  const candidates = checks.filter((check) => check.eligible_target && !check.already_claimed);
  const [choice, setChoice] = useState(() => {
    if (latest) return '';
    if (overlap.suggestion === 'distinct') return 'distinct';
    if (candidates.some((check) => check.id === overlap.suggested_historical_paycheck_id)) return String(overlap.suggested_historical_paycheck_id);
    return '';
  });
  const [reason, setReason] = useState('');
  const [reviewedEvidence, setReviewedEvidence] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const stillMounted = useStillMounted();
  const reviewedVersion = [overlap.historical_ytd_bridge_id, overlap.evidence_digest, latest?.id, candidates.map(({ id }) => id)].join(':');
  const stale = useStaleReview(reviewedVersion, onRefresh);
  const reviewed = reviewedEvidence === reviewedVersion;
  const hasChoice = choice === 'distinct' || choice === 'pending' || candidates.some((check) => String(check.id) === choice);
  const canSubmit = hasChoice && !!reason.trim() && stale.canSubmit && (choice !== 'distinct' || checks.length === 0 || reviewed);

  return (
    <form className="space-y-2 border-t border-neutral-200 pt-3"
      onSubmit={async (event) => {
        event.preventDefault();
        if (!canSubmit || saving) return;
        setSaving(true);
        setError(null);
        const disposition = choice === 'distinct' || choice === 'pending' ? choice : 'duplicate';
        try {
          await yearEndApi.recordBridgeOverlapDecision({
            tax_year: checklist.tax_year,
            payroll_item_id: overlap.payroll_item.id,
            historical_import_batch_id: overlap.historical_import_batch_id,
            historical_ytd_bridge_id: overlap.historical_ytd_bridge_id,
            bridge_revision: overlap.bridge_revision,
            evidence_digest: overlap.evidence_digest,
            supersedes_id: latest?.id ?? null,
            disposition,
            ...(disposition === 'duplicate' ? { historical_paycheck_id: Number(choice) } : {}),
            reviewed_paycheck_ids: disposition === 'distinct' ? checks.map(({ id }) => id) : [],
            reason: reason.trim(),
          }, checklist.company.id);
          if (!stillMounted()) return;
          setChoice('');
          setReason('');
          setReviewedEvidence(null);
          stale.clear();
          await onSaved('Recorded paycheck decision.');
        } catch (err) {
          if (!stillMounted()) return;
          if (err instanceof ApiError && (err.data as { code?: string } | undefined)?.code === 'stale_bridge_overlap') {
            stale.markRefused();
          } else {
            setError(err instanceof Error ? err.message : 'Could not record the decision.');
          }
        } finally {
          if (stillMounted()) setSaving(false);
        }
      }}
    >
      <Select id={`${id}-decision`} label={latest ? 'New decision' : 'Decision'} className="min-h-11 min-w-0"
        value={hasChoice ? choice : ''} onChange={(event) => setChoice(event.target.value)} required disabled={saving}>
        <option value="">Choose a decision</option>
        <option value="distinct">{DISPOSITION_LABELS.distinct}</option>
        {candidates.map((check) => <option key={check.id} value={check.id}>Same payment as imported {importedLabel(check)}</option>)}
        <option value="pending">{DISPOSITION_LABELS.pending}</option>
      </Select>
      {choice === 'distinct' && checks.length > 0 && (
        <label className="flex min-h-11 items-center gap-2 text-sm">
          <input type="checkbox" className="h-4 w-4 shrink-0 accent-primary-700" checked={reviewed}
            onChange={(event) => setReviewedEvidence(event.target.checked ? reviewedVersion : null)} disabled={saving} />
          I reviewed the listed imported paychecks and ruled each one out.
        </label>
      )}
      <label htmlFor={`${id}-reason`} className="block text-sm font-semibold">Reason</label>
      <Textarea id={`${id}-reason`} value={reason} onChange={(event) => setReason(event.target.value)}
        maxLength={2000} rows={2} required disabled={saving} />
      <StaleReviewNotice stale={stale} idPrefix={id} what="paycheck details" />
      {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
      <Button type="submit" size="sm" className="min-h-11 w-full sm:w-auto" disabled={!canSubmit}
        loading={saving} loadingLabel="Saving…">{latest ? 'Save new decision' : 'Save decision'}</Button>
    </form>
  );
}

export function BridgeOverlapReview({ overlaps, pending, checklist, onSaved, onRefresh }: {
  overlaps: BridgeOverlap[];
  pending: number;
  checklist: YearEndChecklist;
  onSaved: (message: string) => Promise<void>;
  onRefresh: () => Promise<void>;
}): ReactElement {
  return (
    <div className="space-y-3">
      <h3 className="font-display text-base font-bold">Paychecks inside an opening balance</h3>
      {pending > 0 && <p role="status" className="text-sm text-warning-900">W-2GU filing is blocked until {pending === 1 ? 'this paycheck is' : `these ${pending} paychecks are`} resolved.</p>}
      <ul className="space-y-3">
        {overlaps.map((overlap) => {
          const current = overlap.history.find(({ id }) => id === overlap.current_decision_id);
          const earlierDecision = overlap.history.length > 0 && !current;
          return (
            <li key={`${overlap.payroll_item.id}:${overlap.historical_import_batch_id}`} className="min-w-0 space-y-3 rounded-xl border border-neutral-200 p-3 sm:p-4">
              <div className="flex flex-wrap items-center gap-2">
                <h4 className="font-semibold [overflow-wrap:anywhere]">{overlap.employee_name}</h4>
                <Badge variant={current && current.disposition !== 'pending' ? 'success' : 'warning'}>
                  {current ? DISPOSITION_LABELS[current.disposition] : earlierDecision ? 'Review again' : 'Needs review'}
                </Badge>
              </div>
              <p className="text-sm text-neutral-600">Import #{overlap.historical_import_batch_id} · Revision {overlap.bridge_revision} · Balance through {formatDate(overlap.through_pay_date)}</p>
              {earlierDecision && <p className="text-sm text-warning-900">The opening balance or paycheck evidence changed. Review the current details before saving another decision.</p>}
              <Evidence overlap={overlap} />
              {checklist.permissions.can_record_decision && <DecisionForm overlap={overlap} checklist={checklist} onSaved={onSaved} onRefresh={onRefresh} />}
              {overlap.history.length > 0 && (
                <details className="border-t border-neutral-200 pt-1 text-sm">
                  <summary className="min-h-11 cursor-pointer py-3 font-semibold focus-visible:outline-primary-700">Decision history ({overlap.history.length})</summary>
                  <ol className="space-y-2">
                    {overlap.history.map((decision) => (
                      <li key={decision.id} className="rounded-lg bg-neutral-50 p-3 [overflow-wrap:anywhere]">
                        <p className="font-semibold">#{decision.id} · {historyLabel(decision, overlap.imported_paychecks)}</p>
                        <p className="text-neutral-600">{decision.recorded_by_name} · {formatGuamDateTimeShort(decision.created_at)} · Revision {decision.bridge_revision}</p>
                        {decision.supersedes_id && <p>Replaces decision #{decision.supersedes_id}</p>}
                        {decision.reviewed_paycheck_ids.length > 0 && <p>Reviewed imported paycheck IDs {decision.reviewed_paycheck_ids.join(', ')}</p>}
                        <p className="mt-1">{decision.reason}</p>
                      </li>
                    ))}
                  </ol>
                </details>
              )}
            </li>
          );
        })}
      </ul>
    </div>
  );
}
