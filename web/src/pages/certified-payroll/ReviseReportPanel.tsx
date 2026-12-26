import { useMemo, useState, type FormEvent, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { ApiError } from '@/services/api';
import { COMPLETE_WORKER_ID, constrainWorkerId } from './labels';
import {
  certifiedPayrollApi,
  type CertifiedReportRecord,
  type CertifiedRevisionKind,
  type CertifiedRevisionLabels,
} from '@/services/certified-payroll';

const REASON_LIMIT = 500;

function problemMessage(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

function referenceKey(reference: { regime_key: string; wd_number: string; modification_number: string }): string {
  return `${reference.regime_key}|${reference.wd_number}|${reference.modification_number}`;
}

/**
 * CP-1.8b: a new revision of a signed or submitted report. "Pay was corrected" rebuilds it from committed payroll
 * (a voided payroll's replacement, or the original plus its supplemental corrections). "Labels or the statement"
 * keeps every amount and fixes a classification label, a WD modification number or a worker ID, or lets the
 * official answer the Statement of Compliance again. Either way the revision keeps the number and is signed again.
 */
export function ReviseReportPanel({ companyId, report, onRevised, onStale }: {
  companyId: number;
  report: CertifiedReportRecord;
  onRevised: (revision: CertifiedReportRecord) => void;
  onStale: (reason: string) => void;
}): ReactElement {
  const snapshot = report.snapshot;
  const [open, setOpen] = useState(false);
  const [kind, setKind] = useState<CertifiedRevisionKind>(report.correction_notice ? 'correction' : 'non_money');
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');

  const classifications = useMemo(() => {
    const seen = new Map<number, { classification_id: number; code: string; name: string }>();
    for (const row of snapshot?.rows ?? []) {
      if (!seen.has(row.classification_id)) seen.set(row.classification_id, { classification_id: row.classification_id, code: row.classification_code, name: row.classification_name });
    }
    return [...seen.values()];
  }, [snapshot]);
  const references = report.wd_references;
  const workers = snapshot?.workers ?? [];

  const [codes, setCodes] = useState<Record<number, { code: string; name: string }>>({});
  const [modifications, setModifications] = useState<Record<string, string>>({});
  const [identifiers, setIdentifiers] = useState<Record<number, string>>({});

  // Edits never outlive the form: closing or cancelling it clears them.
  function close(): void {
    setOpen(false);
    setError('');
    setReason('');
    setCodes({});
    setModifications({});
    setIdentifiers({});
  }

  // A bare number reads "Mod 3"; a number that already names itself ("Rev 27") is shown as it is.
  function modificationLabel(number: string): string {
    return /^\d+$/.test(number) ? `Mod ${number}` : number;
  }

  // Only the labels the operator changed are sent, trimmed.
  function labels(): CertifiedRevisionLabels {
    return {
      classifications: classifications.flatMap((row) => {
        const edit = codes[row.classification_id];
        if (!edit) return [];
        const code = edit.code.trim();
        const name = edit.name.trim();
        if (code === row.code && name === row.name) return [];
        return [{ classification_id: row.classification_id, code, name }];
      }),
      wd_modifications: references.flatMap((reference) => {
        const corrected = modifications[referenceKey(reference)];
        if (corrected === undefined || corrected.trim() === reference.modification_number) return [];
        return [{ ...reference, corrected_modification_number: corrected.trim() }];
      }),
      worker_identifiers: workers.flatMap((worker) => {
        const value = identifiers[worker.employee_id];
        if (value === undefined || value.trim().toUpperCase() === worker.worker_identifier) return [];
        return [{ employee_id: worker.employee_id, worker_identifier: value.trim() }];
      }),
    };
  }

  async function submit(event: FormEvent<HTMLFormElement>): Promise<void> {
    event.preventDefault();
    if (busy) return;
    if (!reason.trim()) {
      setError('Say why the report is being revised.');
      return;
    }
    if (kind === 'non_money' && Object.values(identifiers).some((value) => value !== '' && !COMPLETE_WORKER_ID.test(value))) {
      setError('Finish the worker ID: XXX-XX- and four digits, or W- and eight characters.');
      return;
    }
    setBusy(true);
    setError('');
    try {
      const result = await certifiedPayrollApi.reviseReport(companyId, report.id, {
        version: report.version, reason: reason.trim(), kind, ...(kind === 'non_money' ? { labels: labels() } : {}),
      });
      close();
      onRevised(result.report);
    } catch (problem) {
      const text = problemMessage(problem, 'The revision could not be built.');
      setError(text);
      if (problem instanceof ApiError && problem.status === 409 && /changed since you opened it/.test(text)) onStale(text);
    } finally {
      setBusy(false);
    }
  }

  if (!open) {
    return (
      <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap sm:items-center">
        <Button variant="secondary" className="min-h-11" onClick={() => setOpen(true)}>Revise this report</Button>
        <p className="text-sm text-neutral-600">A revision keeps number #{report.payroll_sequence_number}, replaces this one and is signed again.</p>
      </div>
    );
  }

  return (
    <form onSubmit={(event) => { void submit(event); }} className="space-y-4 rounded-xl border border-neutral-200 p-4" aria-label={`Revise report ${report.label}`}>
      <div className="space-y-1">
        <h3 className="text-base font-semibold text-neutral-950">Revise report {report.label}</h3>
        <p className="text-sm text-neutral-600">
          The revision keeps number #{report.payroll_sequence_number} and needs a new signature. This report stays readable,
          marked as replaced, and its signed original stays downloadable.
        </p>
      </div>
      {error && <Alert tone="error">{error}</Alert>}

      <fieldset className="space-y-2">
        <legend className="text-sm font-medium text-neutral-950">What changed?</legend>
        <label className="flex min-h-11 items-start gap-2 text-sm">
          <input type="radio" name={`revise-kind-${report.id}`} className="mt-1" checked={kind === 'correction'} onChange={() => setKind('correction')} />
          <span>
            <span className="font-medium text-neutral-950">Pay was corrected</span>
            <span className="block text-neutral-600">Rebuilds from committed payroll: the replacement for a voided payroll, or the original paycheck plus its supplemental corrections.</span>
          </span>
        </label>
        <label className="flex min-h-11 items-start gap-2 text-sm">
          <input type="radio" name={`revise-kind-${report.id}`} className="mt-1" checked={kind === 'non_money'} onChange={() => setKind('non_money')} />
          <span>
            <span className="font-medium text-neutral-950">Labels or the statement only</span>
            <span className="block text-neutral-600">Fix a classification label, a wage determination modification number or a worker ID, or answer the Statement of Compliance again. Amounts can't change.</span>
          </span>
        </label>
      </fieldset>

      {kind === 'non_money' && (
        <div className="space-y-4">
          {classifications.length > 0 && (
            <fieldset className="space-y-2">
              <legend className="text-sm font-medium text-neutral-950">Classifications</legend>
              {classifications.map((row) => {
                const edit = codes[row.classification_id] ?? { code: row.code, name: row.name };
                const change = (next: Partial<{ code: string; name: string }>) => setCodes((value) => ({ ...value, [row.classification_id]: { ...edit, ...next } }));
                return (
                  <div key={row.classification_id} className="grid gap-2 sm:grid-cols-[minmax(0,10rem)_minmax(0,1fr)]">
                    <Input label={`Code (now ${row.code})`} value={edit.code} maxLength={40} onChange={(event) => change({ code: event.target.value })} />
                    <Input label="Name" value={edit.name} maxLength={160} onChange={(event) => change({ name: event.target.value })} />
                  </div>
                );
              })}
            </fieldset>
          )}
          {references.length > 0 && (
            <fieldset className="space-y-2">
              <legend className="text-sm font-medium text-neutral-950">Wage determination modification numbers</legend>
              <div className="grid gap-2 sm:grid-cols-2">
                {references.map((reference) => (
                  <Input key={referenceKey(reference)} label={`${reference.wd_number} (now ${modificationLabel(reference.modification_number)})`}
                    value={modifications[referenceKey(reference)] ?? reference.modification_number} maxLength={40}
                    onChange={(event) => setModifications((value) => ({ ...value, [referenceKey(reference)]: event.target.value }))} />
                ))}
              </div>
            </fieldset>
          )}
          {workers.length > 0 && (
            <fieldset className="space-y-2">
              <legend className="text-sm font-medium text-neutral-950">Worker IDs</legend>
              <p className="text-sm text-neutral-600">XXX-XX- and the last four SSN digits, or the W- worker ID. A full SSN never goes on the report.</p>
              <div className="grid gap-2 sm:grid-cols-2">
                {workers.map((worker) => (
                  <Input key={worker.employee_id} label={worker.worker_name} value={identifiers[worker.employee_id] ?? worker.worker_identifier}
                    maxLength={11} autoComplete="off" inputMode="text" onChange={(event) => {
                      const constrained = constrainWorkerId(event.target.value);
                      setIdentifiers((value) => ({ ...value, [worker.employee_id]: constrained }));
                    }} />
                ))}
              </div>
            </fieldset>
          )}
          <p className="text-sm text-neutral-600">Leave everything as it is to answer the Statement of Compliance again: the certifying official confirms box 5 when signing.</p>
        </div>
      )}

      <div className="space-y-1">
        <label htmlFor={`revise-reason-${report.id}`} className="text-sm font-medium text-neutral-950">Reason (printed on the form)</label>
        <Textarea id={`revise-reason-${report.id}`} value={reason} maxLength={REASON_LIMIT} rows={3} onChange={(event) => {
          setReason(event.target.value);
          if (event.target.value.trim() && error === 'Say why the report is being revised.') setError('');
        }} />
      </div>

      <div className="flex flex-col gap-2 sm:flex-row">
        <Button type="submit" className="min-h-11" loading={busy} loadingLabel="Building revision…">Build revision</Button>
        <Button type="button" variant="secondary" className="min-h-11" disabled={busy} onClick={close}>Cancel</Button>
      </div>
    </form>
  );
}
