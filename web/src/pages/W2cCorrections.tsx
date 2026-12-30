import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Link, useSearchParams } from 'react-router';
import { ArrowUpRight, Download, FileText, Link2, Pencil, Plus, RefreshCw, Trash2, Upload } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { DemoBadge } from '@/components/ui/demo-badge';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { W2cItemEditor } from '@/components/w2c/W2cItemEditor';
import { useCompany } from '@/contexts/CompanyContext';
import { formatGuamDate } from '@/lib/utils';
import {
  AGENCY_LABELS,
  DRT_SIBLING_CHANNEL_LABELS,
  DRT_SIBLING_STATUS_LABELS,
  FURNISHING_LABELS,
  MONEY_FIELDS,
  SSA_CHANNEL_LABELS,
  STATUS_LABELS,
  TARGET_OPTIONS,
  deltaRows,
  fieldLabel,
  formatMoney,
  redactSsnText,
  type W2cAgency,
  type W2cDrtSiblingStatus,
  type W2cFurnishingMethod,
  type W2cSsaChannel,
  type W2cStatus,
} from '@/lib/w2c-corrections';
import {
  w2cCorrectionsApi,
  type W2cAccessMeta,
  type W2cBatchDetail,
  type W2cBatchSummary,
  type W2cEmployeeOption,
  type W2cEvidenceEntry,
  type W2cExternalReference,
  type W2cFilingRecordSummary,
  type W2cItem,
} from '@/services/w2c-corrections';

function statusVariant(status: W2cStatus): 'default' | 'success' | 'warning' | 'danger' | 'info' | 'outline' {
  if (status === 'ready_to_file') return 'success';
  if (status === 'reviewed') return 'info';
  if (status === 'filed') return 'success';
  if (status === 'voided') return 'outline';
  return 'warning';
}

function errorMessage(failure: unknown, fallback: string): string {
  return failure instanceof Error ? failure.message : fallback;
}

function saveBlob(blob: Blob, filename: string) {
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement('a');
  anchor.href = url;
  anchor.download = filename;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  URL.revokeObjectURL(url);
}

// A calendar date (*_on, YYYY-MM-DD) shows as written; a timestamp (*_at) shows its Guam day.
function formatDate(value: string | null | undefined): string {
  if (!value) return '—';
  if (value.length !== 10) return formatGuamDate(value) || value;
  const date = new Date(`${value}T00:00:00Z`);
  if (Number.isNaN(date.getTime())) return value;
  return date.toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });
}

function parsePositiveIntParam(raw: string | null): number | null {
  if (!raw || !/^[1-9]\d{0,18}$/.test(raw)) return null;
  const parsed = Number(raw);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
}

interface FilingLink {
  id: number;
  year: number;
  agency: W2cAgency | 'legacy';
}

export function W2cCorrections() {
  const { activeCompanyId, activeCompany, companies, loading: companiesLoading, switchCompany } = useCompany();
  const [searchParams, setSearchParams] = useSearchParams();
  const hasCompanyParam = searchParams.has('company_id');
  const hasBatchParam = searchParams.has('batch_id');
  const requestedCompanyId = parsePositiveIntParam(searchParams.get('company_id'));
  const requestedBatchId = parsePositiveIntParam(searchParams.get('batch_id'));
  const filingId = parsePositiveIntParam(searchParams.get('filing_id'));
  const filingYear = parsePositiveIntParam(searchParams.get('tax_year'));
  const filingAgency = searchParams.get('agency');
  const linkedFiling = requestedCompanyId && filingId && filingYear && filingYear >= 1900 && filingYear <= 9999
    && (filingAgency === 'ssa' || filingAgency === 'drt' || (filingAgency === 'legacy' && filingYear < 2026))
    ? { id: filingId, year: filingYear, agency: filingAgency } satisfies FilingLink : null;
  const hasLinkedFiling = linkedFiling !== null;
  const clearDeepLinkParams = useCallback(() => {
    setSearchParams((current) => {
      const next = new URLSearchParams(current);
      next.delete('company_id');
      next.delete('batch_id');
      next.delete('filing_id');
      next.delete('tax_year');
      next.delete('agency');
      return next;
    }, { replace: true });
  }, [setSearchParams]);
  const [pendingDeepLink, setPendingDeepLink] = useState<{ companyId: number; batchId: number } | null>(null);
  const handledDeepLinkRef = useRef<string | null>(null);

  useEffect(() => {
    if (!hasCompanyParam && !hasBatchParam) {
      handledDeepLinkRef.current = null;
      return;
    }

    const deepLinkKey = searchParams.toString();
    if (handledDeepLinkRef.current === deepLinkKey) return;

    if (requestedCompanyId) {
      if (requestedCompanyId === activeCompanyId) {
        handledDeepLinkRef.current = deepLinkKey;
        if (!hasLinkedFiling) clearDeepLinkParams();
        return;
      }
      if (companiesLoading) return;
      handledDeepLinkRef.current = deepLinkKey;
      const canSwitchToLinkedCompany = companies?.some((company) => company.id === requestedCompanyId);
      if (canSwitchToLinkedCompany) {
        const switched = switchCompany?.(requestedCompanyId);
        if (switched !== false && requestedBatchId !== null) {
          setPendingDeepLink({ companyId: requestedCompanyId, batchId: requestedBatchId });
        }
      }
      if (!hasLinkedFiling || !canSwitchToLinkedCompany) clearDeepLinkParams();
      return;
    }

    if (hasCompanyParam || activeCompanyId !== null) {
      handledDeepLinkRef.current = deepLinkKey;
      clearDeepLinkParams();
    }
  }, [
    activeCompanyId,
    clearDeepLinkParams,
    companies,
    companiesLoading,
    hasBatchParam,
    hasCompanyParam,
    hasLinkedFiling,
    requestedBatchId,
    requestedCompanyId,
    searchParams,
    switchCompany,
  ]);

  useEffect(() => {
    if (pendingDeepLink && pendingDeepLink.companyId === activeCompanyId) {
      setPendingDeepLink(null);
    }
  }, [activeCompanyId, pendingDeepLink]);

  if (!activeCompanyId) {
    return (
      <>
        <Header contextLabel="Year-end filing" title="W-2c corrections" description="Prepare W-2c and W-3c corrections for a client." />
        <div className="p-4 sm:p-6 lg:p-8">
          <Alert tone="info">Choose a client to see its W-2c correction batches.</Alert>
        </div>
      </>
    );
  }
  const initialBatchId =
    (!requestedCompanyId || requestedCompanyId === activeCompanyId ? requestedBatchId : null) ??
    (pendingDeepLink && pendingDeepLink.companyId === activeCompanyId ? pendingDeepLink.batchId : null);
  return (
    <W2cWorkspace
      key={activeCompanyId}
      companyId={activeCompanyId}
      companyName={activeCompany?.name ?? 'this client'}
      initialBatchId={initialBatchId}
      filing={requestedCompanyId === activeCompanyId ? linkedFiling : null}
      onFilingLinkHandled={clearDeepLinkParams}
    />
  );
}

function W2cWorkspace({ companyId, companyName, initialBatchId, filing, onFilingLinkHandled }: {
  companyId: number;
  companyName: string;
  initialBatchId: number | null;
  filing: FilingLink | null;
  onFilingLinkHandled: () => void;
}) {
  const [batches, setBatches] = useState<W2cBatchSummary[]>([]);
  const [meta, setMeta] = useState<W2cAccessMeta | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [selectedId, setSelectedId] = useState<number | null>(initialBatchId);
  const [creating, setCreating] = useState(false);
  const matchingBatch = filing && batches.find((batch) => batch.status !== 'voided' && batch.tax_year === filing.year && (
    (filing.agency !== 'drt' && batch.ssa_original_filing_record_id === filing.id) ||
    (filing.agency !== 'ssa' && batch.drt_original_filing_record_id === filing.id)
  ));
  const matchingBatchId = matchingBatch ? matchingBatch.id : null;
  const showLinkedDialog = filing && !loading && !error && meta?.writable && matchingBatchId === null && !creating;

  useEffect(() => {
    if (!filing || loading || error || !meta) return;
    if (matchingBatchId !== null) {
      setSelectedId(matchingBatchId);
      onFilingLinkHandled();
    } else if (!meta.writable) {
      onFilingLinkHandled();
    }
  }, [filing, loading, error, matchingBatchId, meta, onFilingLinkHandled]);

  function closeNewBatch() {
    setCreating(false);
    if (filing) onFilingLinkHandled();
  }

  useEffect(() => {
    if (initialBatchId !== null) {
      setSelectedId(initialBatchId);
    }
  }, [initialBatchId]);

  const load = useCallback(async (signal?: AbortSignal) => {
    setLoading(true);
    setError(null);
    try {
      const response = await w2cCorrectionsApi.list(companyId, signal);
      setBatches(response.data);
      setMeta(response.meta);
    } catch (failure) {
      if ((failure as Error)?.name !== 'AbortError') setError(errorMessage(failure, 'Could not load W-2c batches.'));
    } finally {
      setLoading(false);
    }
  }, [companyId]);

  useEffect(() => {
    const controller = new AbortController();
    void load(controller.signal);
    return () => controller.abort();
  }, [load]);

  return (
    <>
      <Header
        contextLabel="Year-end filing"
        contextValue={companyName}
        title="W-2c corrections"
        description="Record W-2c / W-3c corrections with verified Previously Reported values, SSA and Guam DRT originals, and employee copy tracking."
        actions={meta?.writable ? (
          <Button onClick={() => {
            if (filing) onFilingLinkHandled();
            setCreating(true);
          }}>
            <Plus className="mr-2 h-4 w-4" aria-hidden="true" />
            New W-2c batch
          </Button>
        ) : undefined}
      />

      <div className="space-y-5 p-4 sm:p-6 lg:p-8" aria-busy={loading}>
        {meta && !meta.switch_on && (
          <Alert tone="warning" data-testid="w2c-read-only-banner">
            Corrected filings, notices &amp; commit receipts is turned off for this client. Recorded W-2c batches, proof files, and summary PDFs stay available read-only.
          </Alert>
        )}
        {meta?.practice_copy && (
          <Alert tone="warning">Test workspaces cannot prepare W-2c corrections.</Alert>
        )}
        {error && <Alert tone="error">{error}</Alert>}

        <section aria-labelledby="w2c-batches-heading" className="rounded-xl border border-neutral-200 bg-white shadow-2xs">
          <div className="flex items-center justify-between gap-3 border-b border-neutral-200 px-4 py-3">
            <h2 id="w2c-batches-heading" className="text-sm font-semibold text-neutral-900">Batches</h2>
            <Button variant="ghost" size="sm" className="min-h-11 sm:min-h-9" onClick={() => void load()} disabled={loading}>
              <RefreshCw className="mr-1 h-4 w-4" aria-hidden="true" />
              Refresh
            </Button>
          </div>
          {loading && batches.length === 0 ? (
            <p role="status" className="px-4 py-6 text-sm text-neutral-600">Loading W-2c batches…</p>
          ) : batches.length === 0 ? (
            <div className="px-4 py-10 text-center">
              <FileText className="mx-auto h-8 w-8 text-neutral-400" aria-hidden="true" />
              <p className="mt-2 text-sm font-medium text-neutral-900">No W-2c batches yet</p>
              <p className="mt-1 text-sm text-neutral-600">
                {meta?.writable ? 'Start a batch when a filed W-2GU needs correcting.' : 'Corrections appear here once the corrected filings switch is on and a batch is started.'}
              </p>
            </div>
          ) : (
            <ul className="divide-y divide-neutral-100">
              {batches.map((batch) => (
                <li key={batch.id}>
                  <button
                    type="button"
                    onClick={() => setSelectedId(batch.id)}
                    aria-current={selectedId === batch.id ? 'true' : undefined}
                    className="flex w-full flex-wrap items-center justify-between gap-2 px-4 py-3 text-left hover:bg-neutral-50 aria-[current=true]:bg-primary-50/60"
                  >
                    <span className="min-w-0">
                      <span className="block text-sm font-semibold text-neutral-900">{batch.display_name}</span>
                      <span className="block text-xs text-neutral-600">
                        {batch.target_agencies.map((agency) => AGENCY_LABELS[agency]).join(' + ')} · {batch.item_count} employee{batch.item_count === 1 ? '' : 's'} · {batch.furnished_count} {batch.furnished_count === 1 ? 'copy' : 'copies'} furnished
                      </span>
                    </span>
                    <Badge variant={statusVariant(batch.status)}>{STATUS_LABELS[batch.status]}</Badge>
                  </button>
                </li>
              ))}
            </ul>
          )}
        </section>

        {selectedId && (
          <BatchDetail
            key={selectedId}
            companyId={companyId}
            batchId={selectedId}
            onListChanged={() => void load()}
          />
        )}
      </div>

      {meta?.writable && (creating || showLinkedDialog) && (
        <NewBatchDialog
          key={showLinkedDialog ? filing.id : 'new'}
          companyId={companyId}
          defaultYear={showLinkedDialog ? filing.year : Number(meta.guam_today.slice(0, 4)) - 1}
          filing={showLinkedDialog ? filing : null}
          onClose={closeNewBatch}
          onCreated={(batch) => {
            closeNewBatch();
            setSelectedId(batch.id);
            void load();
          }}
        />
      )}
    </>
  );
}

function NewBatchDialog({ companyId, defaultYear, filing, onClose, onCreated }: {
  companyId: number;
  defaultYear: number;
  filing: FilingLink | null;
  onClose: () => void;
  onCreated: (batch: W2cBatchDetail) => void;
}) {
  const [taxYear, setTaxYear] = useState(String(defaultYear));
  const [target, setTarget] = useState(filing ? (filing.agency === 'legacy' ? '' : filing.agency) : 'ssa,drt');
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const submit = async (event: React.FormEvent) => {
    event.preventDefault();
    setBusy(true);
    setError(null);
    try {
      const agencies = TARGET_OPTIONS.find((option) => option.value === target)?.agencies ?? ['ssa', 'drt'];
      const response = await w2cCorrectionsApi.create(companyId, {
        tax_year: Number(taxYear),
        target_agencies: agencies,
        reason_summary: reason,
        ...(filing && (target === 'ssa' || target === 'drt') ? { [`${target}_original_filing_record_id`]: filing.id } : {}),
      });
      onCreated(response.data);
    } catch (failure) {
      setError(errorMessage(failure, 'Could not start the batch.'));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Dialog open onOpenChange={(next) => { if (!next) onClose(); }}>
      <DialogContent className="w-full max-w-lg">
        <DialogHeader>
          <DialogTitle>New W-2c batch</DialogTitle>
          <DialogDescription>{filing ? 'This batch will use the original wage filing you opened.' : 'Use separate SSA-only and Guam DRT-only batches when the two agencies hold different Previously Reported values.'}</DialogDescription>
        </DialogHeader>
        <form onSubmit={(event) => void submit(event)} className="mt-4 space-y-4">
          {error && <Alert tone="error">{error}</Alert>}
          <div>
            <Label htmlFor="w2c-tax-year">Tax year</Label>
            <Input id="w2c-tax-year" inputMode="numeric" value={taxYear} readOnly={!!filing} onChange={(event) => setTaxYear(event.target.value)} />
          </div>
          <div>
            <Label htmlFor="w2c-target">Agencies</Label>
            <Select id="w2c-target" required value={target} disabled={!!filing && filing.agency !== 'legacy'} onChange={(event) => setTarget(event.target.value)}>
              {filing?.agency === 'legacy' && <option value="">Choose the agency that accepted the original</option>}
              {TARGET_OPTIONS.filter((option) => !filing || (filing.agency === 'legacy' ? option.agencies.length === 1 : option.value === filing.agency))
                .map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
            </Select>
          </div>
          <div>
            <Label htmlFor="w2c-new-reason">Reason for the corrections</Label>
            <Textarea id="w2c-new-reason" rows={3} value={reason} onChange={(event) => setReason(event.target.value)} />
          </div>
          <DialogFooter>
            <Button type="button" variant="secondary" onClick={onClose} disabled={busy}>Cancel</Button>
            <Button type="submit" loading={busy}>Start batch</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}

function BatchDetail({ companyId, batchId, onListChanged }: { companyId: number; batchId: number; onListChanged: () => void }) {
  const [batch, setBatch] = useState<W2cBatchDetail | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [employees, setEmployees] = useState<W2cEmployeeOption[]>([]);
  const [editing, setEditing] = useState<W2cItem | 'new' | null>(null);
  const [voiding, setVoiding] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    w2cCorrectionsApi.show(companyId, batchId, controller.signal)
      .then((response) => setBatch(response.data))
      .catch((failure) => { if ((failure as Error)?.name !== 'AbortError') setError(errorMessage(failure, 'Could not load this batch.')); });
    return () => controller.abort();
  }, [companyId, batchId]);

  useEffect(() => {
    if (!batch?.permissions.editable) return;
    const controller = new AbortController();
    w2cCorrectionsApi.employeeOptions(companyId, controller.signal)
      .then((response) => setEmployees(response.data.filter((option) => option.employment_type !== 'contractor')))
      .catch(() => undefined);
    return () => controller.abort();
  }, [companyId, batch?.permissions.editable]);

  const run = async (key: string, action: () => Promise<{ data: W2cBatchDetail }>, fallback: string) => {
    setBusy(key);
    setError(null);
    try {
      const response = await action();
      setBatch(response.data);
      onListChanged();
    } catch (failure) {
      setError(errorMessage(failure, fallback));
    } finally {
      setBusy(null);
    }
  };

  const reloadDetail = useCallback(async () => {
    const response = await w2cCorrectionsApi.show(companyId, batchId);
    setBatch(response.data);
    onListChanged();
  }, [companyId, batchId, onListChanged]);

  const download = async (
    key: string,
    action: () => Promise<{ blob: Blob; filename?: string }>,
    fallbackName: string,
    refreshAfter = false,
  ) => {
    setBusy(key);
    setError(null);
    try {
      const { blob, filename } = await action();
      saveBlob(blob, redactSsnText(filename) || fallbackName);
      if (refreshAfter) await reloadDetail();
    } catch (failure) {
      setError(errorMessage(failure, 'Could not download the file.'));
    } finally {
      setBusy(null);
    }
  };

  if (!batch) {
    return error ? <Alert tone="error">{error}</Alert> : <p role="status" className="text-sm text-neutral-600">Loading batch…</p>;
  }

  const writable = batch.permissions.writable;
  const editable = batch.permissions.editable;
  const blockers = batch.status === 'draft' ? batch.readiness.review_blockers : batch.readiness.ready_blockers;

  return (
    <section aria-labelledby="w2c-detail-heading" className="space-y-5 rounded-xl border border-neutral-200 bg-white p-4 shadow-2xs sm:p-6">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 id="w2c-detail-heading" className="text-lg font-semibold text-neutral-950">{batch.display_name}</h2>
          <div className="mt-1 flex flex-wrap items-center gap-2">
            <Badge variant={statusVariant(batch.status)}>{STATUS_LABELS[batch.status]}</Badge>
            {batch.target_agencies.map((agency) => <Badge key={agency} variant="outline">{AGENCY_LABELS[agency]}</Badge>)}
            {batch.demo && <DemoBadge />}
          </div>
          {batch.linked_agency_notices && batch.linked_agency_notices.length > 0 && (
            <div className="mt-2 flex flex-wrap items-center gap-2" data-testid="w2c-linked-agency-notices">
              <span className="text-xs font-medium text-neutral-600">Linked agency notices:</span>
              {batch.linked_agency_notices.map((notice) => (
                <Link
                  key={notice.id}
                  to={`/app/agency-notices?notice_id=${notice.id}`}
                  className="inline-flex items-center gap-1 rounded-full border border-primary-200 bg-primary-50 px-2.5 py-0.5 text-xs font-medium text-primary-800 hover:bg-primary-100"
                >
                  <Link2 className="h-3 w-3 shrink-0" aria-hidden="true" />
                  {notice.agency_label ?? notice.agency.toUpperCase()} {notice.notice_code} — {notice.title}
                  <ArrowUpRight className="h-3 w-3 shrink-0" aria-hidden="true" />
                </Link>
              ))}
            </div>
          )}
        </div>
        <div className="flex flex-wrap gap-2">
          <Button
            variant="outline"
            onClick={() => void download('pdf', () => w2cCorrectionsApi.summaryPdf(companyId, batch.id), `w2c_summary_${batch.tax_year}_${batch.sequence_number}.pdf`)}
            loading={busy === 'pdf'}
            disabled={busy !== null}
          >
            <Download className="mr-2 h-4 w-4" aria-hidden="true" />
            Summary PDF
          </Button>
          {writable && batch.status === 'draft' && (
            <>
              <Button variant="outline" onClick={() => void run('verify', () => w2cCorrectionsApi.step(companyId, batch.id, 'verify_baseline', batch.lock_version), 'Could not verify Previously Reported values.')} loading={busy === 'verify'} disabled={busy !== null}>
                Verify Previously Reported
              </Button>
              <Button onClick={() => void run('review', () => w2cCorrectionsApi.step(companyId, batch.id, 'review', batch.lock_version), 'Could not mark the batch reviewed.')} loading={busy === 'review'} disabled={busy !== null || blockers.length > 0}>
                Mark reviewed
              </Button>
            </>
          )}
          {writable && batch.status === 'reviewed' && batch.permissions.can_mark_ready && (
            <Button onClick={() => void run('ready', () => w2cCorrectionsApi.step(companyId, batch.id, 'ready', batch.lock_version), 'Could not mark the batch ready to file.')} loading={busy === 'ready'} disabled={busy !== null || blockers.length > 0}>
              Mark ready to file
            </Button>
          )}
          {writable && ['draft', 'reviewed', 'ready_to_file'].includes(batch.status) && (
            <Button variant="ghost" onClick={() => setVoiding(true)} disabled={busy !== null}>Void</Button>
          )}
        </div>
      </div>

      {error && <Alert tone="error">{error}</Alert>}
      {!writable && <Alert tone="warning">This batch is read-only right now.</Alert>}
      {writable && batch.status === 'reviewed' && !batch.permissions.can_mark_ready && (
        <p className="text-sm text-neutral-700" data-testid="w2c-ready-permission-note">
          A manager or admin, or staff with client management for this client, marks the batch ready to file.
        </p>
      )}
      {blockers.length > 0 && writable && (
        <Alert tone="info">
          <p className="font-semibold text-neutral-950">Before the next step</p>
          <ul className="mt-1 list-disc pl-5">
            {blockers.map((blocker) => <li key={blocker}>{blocker}</li>)}
          </ul>
        </Alert>
      )}
      {batch.baseline.verified_at && (
        <p className="text-sm text-neutral-700">
          Previously Reported verified {formatDate(batch.baseline.verified_at)}{batch.baseline.verified_by_name ? ` by ${batch.baseline.verified_by_name}` : ''}.
        </p>
      )}

      <ReasonEditor batch={batch} editable={editable} busy={busy} onSave={(reason) => void run('reason', () => w2cCorrectionsApi.update(companyId, batch.id, { lock_version: batch.lock_version, reason_summary: reason }), 'Could not save the reason.')} />

      <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
        {batch.target_agencies.map((agency) => (
          <OriginalPanel
            key={agency}
            agency={agency}
            batch={batch}
            companyId={companyId}
            editable={editable}
            busy={busy}
            onUpdated={setBatch}
            onError={setError}
            run={run}
            download={download}
          />
        ))}
      </div>

      {batch.target_agencies.length === 2 && (batch.shared_baseline.required || batch.shared_baseline.attested || (editable && batch.items.length === 0)) && (
        <SharedBaselinePanel batch={batch} editable={editable} busy={busy}
          onConfirm={(input) => void run('shared', () => w2cCorrectionsApi.attestSharedBaseline(companyId, batch.id, { lock_version: batch.lock_version, ...input }), 'Could not confirm the SSA and Guam DRT originals.')} />
      )}
      {batch.target_agencies.includes('ssa') && (
        <SsaCompletePanel batch={batch} writable={writable} busy={busy}
          onConfirm={(verifiedOn, note) => void run('ssa', () => w2cCorrectionsApi.confirmSsaComplete(companyId, batch.id, { lock_version: batch.lock_version, verified_on: verifiedOn, reference_or_note: note }), 'Could not confirm SSA Complete.')} />
      )}
      {batch.target_agencies.includes('ssa') && batch.channel_eligibility && (
        <SsaChannelPanel
          batch={batch}
          companyId={companyId}
          editable={editable}
          writable={writable}
          busy={busy}
          onSaveChannel={(channel) => void run('channel', () => w2cCorrectionsApi.update(companyId, batch.id, { lock_version: batch.lock_version, ssa_submission_channel: channel }), 'Could not save the SSA submission channel.')}
          onSaveWaiver={(input) => void run('waiver', () => w2cCorrectionsApi.recordForm8508Waiver(companyId, batch.id, { lock_version: batch.lock_version, ...input }), 'Could not save the Form 8508 waiver.')}
          onAttestManualReview={(input) => void run('manual_review', () => w2cCorrectionsApi.attestManualSsaReview(companyId, batch.id, { lock_version: batch.lock_version, ...input }), 'Could not save manual SSA review sign-off.')}
          onDownloadEfw2c={() => void download('efw2c', () => w2cCorrectionsApi.efw2cDownload(companyId, batch.id), `w2c_${batch.tax_year}_${batch.sequence_number}_efw2c.txt`, true)}
        />
      )}
      {(batch.status === 'ready_to_file' || batch.status === 'filed') && (
        <FilingBindingPanel
          batch={batch}
          companyId={companyId}
          writable={writable}
          busy={busy}
          setBusy={setBusy}
          onError={setError}
          onRecorded={() => void reloadDetail()}
          download={download}
        />
      )}
      {batch.drt_sibling_tracking && (
        <DrtSiblingPanel batch={batch} writable={writable && batch.status !== 'voided'} busy={busy}
          onSave={(input) => void run('drt', () => w2cCorrectionsApi.updateDrtSibling(companyId, batch.id, input), 'Could not save the Guam DRT W-2cGU status.')} />
      )}

      <section aria-labelledby="w2c-items-heading" className="space-y-3">
        <div className="flex items-center justify-between gap-3">
          <h3 id="w2c-items-heading" className="text-sm font-semibold text-neutral-900">Employee corrections</h3>
          {editable && (
            <Button variant="outline" size="sm" className="min-h-11 sm:min-h-9" onClick={() => setEditing('new')}>
              <Plus className="mr-1 h-4 w-4" aria-hidden="true" />
              Add employee
            </Button>
          )}
        </div>
        {batch.items.length === 0 ? (
          <p className="text-sm text-neutral-600">No employee corrections yet.</p>
        ) : (
          batch.items.map((item) => (
            <ItemCard
              key={item.id}
              item={item}
              editable={editable}
              canFurnish={writable && batch.status !== 'voided'}
              busy={busy}
              onEdit={() => setEditing(item)}
              onRemove={() => void run(`remove:${item.id}`, () => w2cCorrectionsApi.removeItem(companyId, batch.id, item.id, batch.lock_version), 'Could not remove this correction.')}
              onFurnish={(method, furnishedOn) => void run(`furnish:${item.id}`, () => w2cCorrectionsApi.updateFurnishing(companyId, batch.id, item.id, method, furnishedOn), 'Could not save furnishing.')}
            />
          ))
        )}
      </section>

      <W3cTotals batch={batch} />

      {editing && (
        <W2cItemEditor
          companyId={companyId}
          batch={batch}
          item={editing === 'new' ? null : editing}
          employees={employees}
          onClose={() => setEditing(null)}
          onSaved={(updated) => {
            setBatch(updated);
            setEditing(null);
            onListChanged();
          }}
        />
      )}
      {voiding && (
        <VoidDialog
          busy={busy === 'void'}
          onClose={() => setVoiding(false)}
          onConfirm={(reason) => {
            setVoiding(false);
            void run('void', () => w2cCorrectionsApi.void(companyId, batch.id, batch.lock_version, reason), 'Could not void the batch.');
          }}
        />
      )}
    </section>
  );
}

function ReasonEditor({ batch, editable, busy, onSave }: { batch: W2cBatchDetail; editable: boolean; busy: string | null; onSave: (reason: string) => void }) {
  const [reason, setReason] = useState(batch.reason_summary ?? '');
  if (!editable) {
    return <p className="text-sm text-neutral-800"><span className="font-semibold">Reason:</span> {batch.reason_summary || 'Not entered'}</p>;
  }
  return (
    <div className="space-y-2">
      <Label htmlFor="w2c-reason-summary">Reason for the corrections</Label>
      <Textarea id="w2c-reason-summary" rows={2} value={reason} onChange={(event) => setReason(event.target.value)} />
      <Button variant="secondary" size="sm" className="min-h-11 sm:min-h-9" onClick={() => onSave(reason)} disabled={busy !== null || reason === (batch.reason_summary ?? '')} loading={busy === 'reason'}>Save reason</Button>
    </div>
  );
}

function OriginalPanel({ agency, batch, companyId, editable, busy, onUpdated, onError, run, download }: {
  agency: W2cAgency;
  batch: W2cBatchDetail;
  companyId: number;
  editable: boolean;
  busy: string | null;
  onUpdated: (batch: W2cBatchDetail) => void;
  onError: (message: string | null) => void;
  run: (key: string, action: () => Promise<{ data: W2cBatchDetail }>, fallback: string) => Promise<void>;
  download: (key: string, action: () => Promise<{ blob: Blob; filename?: string }>, fallbackName: string) => Promise<void>;
}) {
  const original = batch.originals[agency];
  const originalRefKey = JSON.stringify(original?.external_reference ?? null);
  const [mode, setMode] = useState<'in_app' | 'external'>(original?.source === 'in_app' ? 'in_app' : 'external');
  const [records, setRecords] = useState<W2cFilingRecordSummary[]>([]);
  const [recordId, setRecordId] = useState(original?.filing_record ? String(original.filing_record.id) : '');
  const [reference, setReference] = useState<W2cExternalReference>(original?.external_reference ?? {});
  const [linkDocumentId, setLinkDocumentId] = useState('');
  const [documents, setDocuments] = useState<{ id: number; title: string; file_name: string }[]>([]);
  const fileInput = useRef<HTMLInputElement | null>(null);
  const label = AGENCY_LABELS[agency];

  useEffect(() => {
    if (original?.source === 'in_app') {
      setMode('in_app');
      setRecordId(original.filing_record ? String(original.filing_record.id) : '');
    } else if (original?.source === 'external') {
      setMode('external');
      setReference(original.external_reference ?? {});
    }
    // Sync when server-saved original values update.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [original?.source, original?.filing_record?.id, originalRefKey]);

  useEffect(() => {
    if (!editable) return;
    const controller = new AbortController();
    w2cCorrectionsApi.originalFilingRecords(companyId, batch.tax_year, controller.signal)
      .then((response) => setRecords(response.data.filter((record) => record.agency === agency || record.agency === 'legacy')))
      .catch(() => undefined);
    w2cCorrectionsApi.linkableDocuments(companyId, undefined, controller.signal)
      .then((response) => setDocuments(response.data))
      .catch(() => undefined);
    return () => controller.abort();
  }, [agency, batch.tax_year, companyId, editable]);

  const saveOriginal = () => {
    const input = mode === 'in_app'
      ? { [`${agency}_original_filing_record_id`]: recordId ? Number(recordId) : null, [`${agency}_external_original_reference`]: null }
      : { [`${agency}_original_filing_record_id`]: null, [`${agency}_external_original_reference`]: reference };
    void run(`original:${agency}`, () => w2cCorrectionsApi.update(companyId, batch.id, { lock_version: batch.lock_version, ...input }), `Could not save the ${label} original.`);
  };

  const upload = async (file: File | undefined) => {
    if (!file) return;
    onError(null);
    try {
      const response = await w2cCorrectionsApi.uploadEvidence(companyId, batch.id, agency, file, batch.lock_version);
      onUpdated(response.data);
    } catch (failure) {
      onError(errorMessage(failure, 'Could not upload the proof file.'));
    } finally {
      if (fileInput.current) fileInput.current.value = '';
    }
  };

  const history: W2cEvidenceEntry[] = original?.evidence_history ?? [];

  return (
    <div className="space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/60 p-4">
      <h3 className="text-sm font-semibold text-neutral-900">{label} original W-2GU / W-3SS</h3>
      {original?.filing_record && (
        <p className="text-sm text-neutral-800">
          In-app filing · confirmation {redactSsnText(original.filing_record.confirmation_number)} · {original.filing_record.status.replace(/_/g, ' ')}
        </p>
      )}
      {original?.source === 'external' && original.external_reference && (
        <p className="text-sm text-neutral-800">
          External original · {original.external_reference.provider_label || 'provider not entered'} · confirmation {original.external_reference.confirmation_number || '—'} · filed {formatDate(original.external_reference.original_filed_on)}
          {original.external_reference.original_medium ? ` · ${original.external_reference.original_medium === 'electronic' ? 'Electronic' : 'Paper'}` : ''}
          {agency === 'ssa' && typeof original.external_reference.efile_required_for_original === 'boolean'
            ? ` · ${original.external_reference.efile_required_for_original ? 'e-filing required' : 'e-filing not required'}`
            : ''}
        </p>
      )}
      {!original?.source && <p className="text-sm text-neutral-600">Not linked yet.</p>}

      {editable && (
        <div className="space-y-3">
          <div className="flex flex-wrap gap-4 text-sm">
            <label className="inline-flex items-center gap-2">
              <input type="radio" name={`original-${agency}`} checked={mode === 'in_app'} onChange={() => setMode('in_app')} />
              Filed in this app
            </label>
            <label className="inline-flex items-center gap-2">
              <input type="radio" name={`original-${agency}`} checked={mode === 'external'} onChange={() => setMode('external')} />
              Filed elsewhere
            </label>
          </div>
          {mode === 'in_app' ? (
            <div>
              <Label htmlFor={`original-record-${agency}`}>Original filing</Label>
              <Select id={`original-record-${agency}`} value={recordId} onChange={(event) => setRecordId(event.target.value)}>
                <option value="">Choose the original filing</option>
                {records.map((record) => (
                  <option key={record.id} value={record.id}>
                    {record.tax_year} · {record.agency.toUpperCase()} · {redactSsnText(record.confirmation_number)} ({record.status.replace(/_/g, ' ')})
                  </option>
                ))}
              </Select>
            </div>
          ) : (
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
              <div>
                <Label htmlFor={`ext-provider-${agency}`}>Filed by</Label>
                <Input id={`ext-provider-${agency}`} value={reference.provider_label ?? ''} onChange={(event) => setReference({ ...reference, provider_label: event.target.value })} />
              </div>
              <div>
                <Label htmlFor={`ext-confirmation-${agency}`}>Confirmation number</Label>
                <Input id={`ext-confirmation-${agency}`} value={reference.confirmation_number ?? ''} onChange={(event) => setReference({ ...reference, confirmation_number: event.target.value })} />
              </div>
              <div>
                <Label htmlFor={`ext-filed-${agency}`}>Original filed on</Label>
                <Input id={`ext-filed-${agency}`} type="date" value={reference.original_filed_on ?? ''} onChange={(event) => setReference({ ...reference, original_filed_on: event.target.value })} />
              </div>
              <div>
                <Label htmlFor={`ext-medium-${agency}`}>Filed as</Label>
                <Select id={`ext-medium-${agency}`} value={reference.original_medium ?? ''} onChange={(event) => setReference({ ...reference, original_medium: (event.target.value || undefined) as W2cExternalReference['original_medium'] })}>
                  <option value="">Choose</option>
                  <option value="electronic">Electronic</option>
                  <option value="paper">Paper</option>
                </Select>
              </div>
              {agency === 'ssa' && (
                <div>
                  <Label htmlFor={`ext-efile-${agency}`}>E-filing required for the original?</Label>
                  <Select
                    id={`ext-efile-${agency}`}
                    value={reference.efile_required_for_original === undefined ? '' : String(reference.efile_required_for_original)}
                    onChange={(event) => setReference({ ...reference, efile_required_for_original: event.target.value === '' ? undefined : event.target.value === 'true' })}
                  >
                    <option value="">Choose</option>
                    <option value="true">Yes</option>
                    <option value="false">No</option>
                  </Select>
                </div>
              )}
            </div>
          )}
          <Button variant="secondary" size="sm" className="min-h-11 sm:min-h-9" onClick={saveOriginal} disabled={busy !== null} loading={busy === `original:${agency}`}>Save {label} original</Button>
        </div>
      )}

      {/* Replaced proof stays listed and downloadable even after switching to the in-app original. */}
      {(mode === 'external' || original?.source === 'external' || history.length > 0) && (
        <div className="space-y-2 border-t border-neutral-200 pt-3">
          <p className="text-sm font-medium text-neutral-900">Proof of the original</p>
          {original?.external_document ? (
            <p className="text-sm text-neutral-800">Current: {redactSsnText(original.external_document.file_name)}</p>
          ) : (
            <p className="text-sm text-neutral-600">{history.length > 0 ? 'No current proof file. Earlier proof stays on record.' : 'No proof file yet.'}</p>
          )}
          {editable && original?.source === 'external' && (
            <div className="flex flex-wrap items-end gap-2">
              <input ref={fileInput} type="file" className="sr-only" id={`proof-file-${agency}`} onChange={(event) => void upload(event.target.files?.[0])} />
              <Button variant="outline" size="sm" className="min-h-11 sm:min-h-9" onClick={() => fileInput.current?.click()} disabled={busy !== null}>
                <Upload className="mr-1 h-4 w-4" aria-hidden="true" />
                {original.external_document ? 'Replace with upload' : 'Upload proof'}
              </Button>
              <div className="min-w-[12rem] flex-1">
                <Label htmlFor={`proof-link-${agency}`}>Or link an existing client file</Label>
                <Select id={`proof-link-${agency}`} value={linkDocumentId} onChange={(event) => setLinkDocumentId(event.target.value)}>
                  <option value="">Choose a file</option>
                  {documents.map((document) => <option key={document.id} value={document.id}>{redactSsnText(document.title)}</option>)}
                </Select>
              </div>
              <Button variant="outline" size="sm" className="min-h-11 sm:min-h-9" disabled={!linkDocumentId || busy !== null} loading={busy === `link:${agency}`}
                onClick={() => void run(`link:${agency}`, () => w2cCorrectionsApi.linkEvidence(companyId, batch.id, agency, Number(linkDocumentId), batch.lock_version), 'Could not link the proof file.')}>
                <Link2 className="mr-1 h-4 w-4" aria-hidden="true" />
                Link file
              </Button>
            </div>
          )}
          {history.length > 0 && (
            <ul className="space-y-1" aria-label={`${label} proof history`}>
              {history.map((entry) => (
                <li key={`${entry.document_id}-${entry.linked_at}`} className="flex flex-wrap items-center justify-between gap-2 text-sm">
                  <span className="min-w-0 text-neutral-800">
                    {redactSsnText(entry.file_name)} · {entry.active ? 'current' : 'replaced'} · linked {formatDate(entry.linked_at)}{entry.linked_by_name ? ` by ${entry.linked_by_name}` : ''}
                  </span>
                  <Button variant="ghost" size="sm" className="min-h-11 sm:min-h-9" disabled={busy !== null}
                    onClick={() => void download(`proof:${entry.document_id}`, () => w2cCorrectionsApi.downloadEvidence(companyId, batch.id, entry.document_id), redactSsnText(entry.file_name))}>
                    <Download className="mr-1 h-4 w-4" aria-hidden="true" />
                    Download
                  </Button>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}
    </div>
  );
}

function SharedBaselinePanel({ batch, editable, busy, onConfirm }: {
  batch: W2cBatchDetail;
  editable: boolean;
  busy: string | null;
  onConfirm: (input: { ssa_baseline_verified: boolean; drt_baseline_verified: boolean; verified_on: string; reference_or_note: string }) => void;
}) {
  const [ssaChecked, setSsaChecked] = useState(false);
  const [drtChecked, setDrtChecked] = useState(false);
  const [verifiedOn, setVerifiedOn] = useState('');
  const [note, setNote] = useState('');
  const shared = batch.shared_baseline;
  const awaitingEmployees = batch.items.length === 0 && !shared.attested;
  return (
    <div className="space-y-3 rounded-xl border border-neutral-200 p-4">
      <h3 className="text-sm font-semibold text-neutral-900">SSA and Guam DRT originals</h3>
      <p className="text-sm text-neutral-700">
        {awaitingEmployees
          ? "Combined SSA and Guam DRT batches require confirming that both agencies' filed originals match unless accepted W-2c history already aligns them. Add at least one employee correction below first — adding or editing employees resets baseline checks — then confirm both originals."
          : shared.required
            ? "No accepted W-2c history shows that SSA and Guam DRT hold the same names, SSN, and Boxes 3-14. Check each agency's filed original before one combined batch corrects both."
            : shared.attested
              ? "Both agencies' filed originals were confirmed for this combined batch."
              : "Combined SSA and Guam DRT batches require checking each agency's filed original before verifying Previously Reported values unless accepted W-2c history already aligns both agencies."}
      </p>
      {shared.attested ? (
        <Alert tone="success" role="status" data-testid="shared-baseline-confirmed">
          Both originals confirmed {formatDate(shared.verified_on)}{shared.verified_by_name ? ` by ${shared.verified_by_name}` : ''}: {shared.reference_or_note}
          {!batch.baseline.verified_at ? ' You can now verify Previously Reported values.' : ''}
        </Alert>
      ) : awaitingEmployees ? null : editable ? (
        <div className="space-y-3">
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" checked={ssaChecked} onChange={() => setSsaChecked((value) => !value)} />
            I checked the SSA original, and its Previously Reported values match this batch.
          </label>
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" checked={drtChecked} onChange={() => setDrtChecked((value) => !value)} />
            I checked the Guam DRT original, and its Previously Reported values match this batch.
          </label>
          <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
            <div>
              <Label htmlFor="shared-baseline-date">Checked on</Label>
              <Input id="shared-baseline-date" type="date" value={verifiedOn} onChange={(event) => setVerifiedOn(event.target.value)} />
            </div>
            <div className="sm:col-span-2">
              <Label htmlFor="shared-baseline-note">How each original was checked</Label>
              <Input id="shared-baseline-note" value={note} onChange={(event) => setNote(event.target.value)} />
            </div>
          </div>
          <Button size="sm" className="min-h-11 sm:min-h-9" disabled={!ssaChecked || !drtChecked || !verifiedOn || !note.trim() || busy !== null} loading={busy === 'shared'}
            onClick={() => onConfirm({ ssa_baseline_verified: ssaChecked, drt_baseline_verified: drtChecked, verified_on: verifiedOn, reference_or_note: note })}>
            Confirm both originals
          </Button>
        </div>
      ) : shared.required ? (
        <p className="text-sm text-neutral-600">Not confirmed.</p>
      ) : null}
    </div>
  );
}

function SsaCompletePanel({ batch, writable, busy, onConfirm }: { batch: W2cBatchDetail; writable: boolean; busy: string | null; onConfirm: (verifiedOn: string, note: string) => void }) {
  const [verifiedOn, setVerifiedOn] = useState('');
  const [note, setNote] = useState('');
  const canConfirm = writable && ['draft', 'reviewed'].includes(batch.status);
  return (
    <div className="space-y-3 rounded-xl border border-neutral-200 p-4">
      <h3 className="text-sm font-semibold text-neutral-900">SSA Complete confirmation</h3>
      <p className="text-sm text-neutral-700">
        SSA accepts a W-2c only after the original shows SSA Complete in Business Services Online. An accepted-with-errors status or a confirmation number alone is not enough.
      </p>
      {batch.ssa_complete.verified ? (
        <Alert tone="success">
          Confirmed {formatDate(batch.ssa_complete.verified_on)}{batch.ssa_complete.verified_by_name ? ` by ${batch.ssa_complete.verified_by_name}` : ''}: {batch.ssa_complete.reference_or_note}
        </Alert>
      ) : canConfirm ? (
        <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
          <div>
            <Label htmlFor="ssa-complete-date">Verified on</Label>
            <Input id="ssa-complete-date" type="date" value={verifiedOn} onChange={(event) => setVerifiedOn(event.target.value)} />
          </div>
          <div className="sm:col-span-2">
            <Label htmlFor="ssa-complete-note">BSO reference or note</Label>
            <Input id="ssa-complete-note" value={note} onChange={(event) => setNote(event.target.value)} />
          </div>
          <div>
            <Button size="sm" className="min-h-11 sm:min-h-9" onClick={() => onConfirm(verifiedOn, note)} disabled={!verifiedOn || !note.trim() || busy !== null} loading={busy === 'ssa'}>Confirm SSA Complete</Button>
          </div>
        </div>
      ) : (
        <p className="text-sm text-neutral-600">Not confirmed.</p>
      )}
    </div>
  );
}

function SsaChannelPanel({
  batch,
  editable,
  writable,
  busy,
  onSaveChannel,
  onSaveWaiver,
  onAttestManualReview,
  onDownloadEfw2c,
}: {
  batch: W2cBatchDetail;
  companyId: number;
  editable: boolean;
  writable: boolean;
  busy: string | null;
  onSaveChannel: (channel: W2cSsaChannel) => void;
  onSaveWaiver: (input: { reference?: string; approved_on?: string; notes?: string; select_paper_ssa?: boolean; clear?: boolean }) => void;
  onAttestManualReview: (input: { reviewed_on: string; exception_proof_reference: string; notes?: string }) => void;
  onDownloadEfw2c: () => void;
}) {
  const eligibility = batch.channel_eligibility!;
  const [channel, setChannel] = useState<W2cSsaChannel>(
    eligibility.effective_channel ?? eligibility.recommended_channel ?? 'efw2c_upload',
  );
  const [waiverRef, setWaiverRef] = useState(eligibility.form_8508_waiver?.reference ?? '');
  const [waiverDate, setWaiverDate] = useState(eligibility.form_8508_waiver?.approved_on ?? '');
  const [waiverNotes, setWaiverNotes] = useState(eligibility.form_8508_waiver?.notes ?? '');
  const [selectPaper, setSelectPaper] = useState(true);
  const [reviewDate, setReviewDate] = useState('');
  const [reviewProof, setReviewProof] = useState('');
  const [reviewNotes, setReviewNotes] = useState('');

  useEffect(() => {
    const next = eligibility.effective_channel ?? eligibility.recommended_channel;
    if (next) setChannel(next);
  }, [eligibility.effective_channel, eligibility.recommended_channel]);

  const canEditWaiver = writable && ['draft', 'reviewed'].includes(batch.status);
  const canAttestManual = Boolean(batch.permissions.can_attest_manual_ssa_review) && ['draft', 'reviewed'].includes(batch.status);
  const activeBlockers = batch.status === 'draft' ? batch.readiness.review_blockers : batch.readiness.ready_blockers;
  const efw2cProblems = batch.readiness.efw2c_problems ?? [];
  const visibleEfw2cProblems = efw2cProblems.filter((problem) => !activeBlockers.includes(problem));
  const efw2cReady =
    ['ready_to_file', 'filed'].includes(batch.status) &&
    eligibility.effective_channel === 'efw2c_upload' &&
    eligibility.eligible &&
    batch.ssa_complete.verified &&
    efw2cProblems.length === 0;
  const blockedEntries = Object.entries(eligibility.blocked_channels) as [W2cSsaChannel, string][];

  return (
    <div className="space-y-4 rounded-xl border border-neutral-200 p-4" data-testid="ssa-channel-panel">
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div>
          <h3 className="text-sm font-semibold text-neutral-900">SSA submission channel &amp; IRS eligibility</h3>
          <p className="text-xs text-neutral-600">
            Required filing year {eligibility.required_filing_year} · IRS threshold {eligibility.threshold_applied}{' '}
            ({eligibility.required_filing_year >= 2024 ? 'aggregate returns, T.D. 9972' : 'per return type, pre-2024'}) ·{' '}
            {eligibility.ssa_reportable_count} SSA-reportable employee{eligibility.ssa_reportable_count === 1 ? '' : 's'}
            {eligibility.guam_only_excluded_count > 0
              ? ` · ${eligibility.guam_only_excluded_count} Guam-only Box 1-2 employee${eligibility.guam_only_excluded_count === 1 ? '' : 's'} excluded from all SSA channels`
              : ''}
          </p>
        </div>
        {eligibility.effective_channel && (
          <Badge variant="info">{SSA_CHANNEL_LABELS[eligibility.effective_channel]}</Badge>
        )}
      </div>

      <p className="text-xs text-neutral-600">
        Guam territorial income-tax Boxes 1 and 2 are excluded from all SSA W-2c channels (EFW2C upload, BSO Direct Entry, and Paper SSA) and tracked on Guam DRT W-2cGU.
      </p>

      {editable && (
        <div className="flex flex-wrap items-end gap-3">
          <div className="min-w-[16rem] flex-1">
            <Label htmlFor="w2c-ssa-channel">SSA filing channel</Label>
            <Select
              id="w2c-ssa-channel"
              value={channel}
              onChange={(event) => setChannel(event.target.value as W2cSsaChannel)}
            >
              {(['efw2c_upload', 'bso_direct_entry', 'paper_ssa'] as W2cSsaChannel[]).map((option) => (
                <option
                  key={option}
                  value={option}
                  disabled={!eligibility.allowed_channels.includes(option)}
                >
                  {SSA_CHANNEL_LABELS[option]}
                  {!eligibility.allowed_channels.includes(option) ? ' (Blocked)' : ''}
                </option>
              ))}
            </Select>
          </div>
          <Button
            variant="secondary"
            size="sm"
            className="min-h-11 sm:min-h-9"
            disabled={busy !== null || !eligibility.allowed_channels.includes(channel)}
            loading={busy === 'channel'}
            onClick={() => onSaveChannel(channel)}
          >
            Save SSA channel
          </Button>
        </div>
      )}

      {blockedEntries.length > 0 && (
        <div className="space-y-1 rounded-lg bg-neutral-50 p-3 text-xs text-neutral-700" data-testid="ssa-blocked-channels">
          <p className="font-semibold text-neutral-900">Channel restrictions</p>
          <ul className="list-disc space-y-1 pl-4">
            {blockedEntries.map(([key, reason]) => (
              <li key={key}>
                <span className="font-medium">{SSA_CHANNEL_LABELS[key]}:</span> {reason}
              </li>
            ))}
          </ul>
        </div>
      )}

      {eligibility.wage_reduction_outside_window && (
        <Alert tone="warning" data-testid="ssa-wage-reduction-warning">
          SSA wage reduction is past SSA&apos;s 3-year, 3-month, 15-day statutory correction cutoff ({formatDate(eligibility.wage_reduction_cutoff_date)}). Manual SSA/CPA review sign-off with documented exception proof is required before marking ready to file.
        </Alert>
      )}

      <div className="space-y-2 border-t border-neutral-100 pt-3">
        <p className="text-sm font-medium text-neutral-900">IRS Form 8508 corrections-only waiver</p>
        {eligibility.form_8508_waiver ? (
          <div className="flex flex-wrap items-center justify-between gap-2 text-sm text-neutral-800">
            <span>
              Waiver {eligibility.form_8508_waiver.reference} approved {formatDate(eligibility.form_8508_waiver.approved_on)}
              {eligibility.form_8508_waiver.notes ? ` — ${eligibility.form_8508_waiver.notes}` : ''}
            </span>
            {canEditWaiver && (
              <Button variant="ghost" size="sm" className="min-h-11 sm:min-h-9" disabled={busy !== null} onClick={() => onSaveWaiver({ clear: true })}>
                Remove waiver
              </Button>
            )}
          </div>
        ) : canEditWaiver ? (
          <div className="space-y-2">
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
              <div>
                <Label htmlFor="w2c-waiver-ref">Form 8508 reference</Label>
                <Input id="w2c-waiver-ref" value={waiverRef} onChange={(event) => setWaiverRef(event.target.value)} />
              </div>
              <div>
                <Label htmlFor="w2c-waiver-date">Approved on</Label>
                <Input id="w2c-waiver-date" type="date" value={waiverDate} onChange={(event) => setWaiverDate(event.target.value)} />
              </div>
              <div>
                <Label htmlFor="w2c-waiver-notes">Notes</Label>
                <Input id="w2c-waiver-notes" value={waiverNotes} onChange={(event) => setWaiverNotes(event.target.value)} />
              </div>
            </div>
            <div className="flex flex-wrap items-center gap-3">
              <label className="inline-flex items-center gap-2 text-xs text-neutral-700">
                <input type="checkbox" checked={selectPaper} onChange={() => setSelectPaper((value) => !value)} />
                Switch channel to Paper SSA
              </label>
              <Button
                variant="secondary"
                size="sm"
                className="min-h-11 sm:min-h-9"
                disabled={!waiverRef.trim() || !waiverDate || busy !== null}
                loading={busy === 'waiver'}
                onClick={() => onSaveWaiver({ reference: waiverRef, approved_on: waiverDate, notes: waiverNotes || undefined, select_paper_ssa: selectPaper })}
              >
                Save Form 8508 waiver
              </Button>
            </div>
          </div>
        ) : (
          <p className="text-xs text-neutral-600">No Form 8508 waiver recorded.</p>
        )}
      </div>

      {eligibility.manual_ssa_review_required && (
        <div className="space-y-2 border-t border-neutral-100 pt-3" data-testid="manual-ssa-review-section">
          <p className="text-sm font-semibold text-neutral-900">Manual SSA / CPA review sign-off</p>
          <ul className="list-disc pl-5 text-xs text-neutral-700">
            {eligibility.manual_ssa_review_reasons.map((reason) => <li key={reason}>{reason}</li>)}
          </ul>
          {eligibility.manual_ssa_review_attested && eligibility.manual_ssa_review ? (
            <Alert tone="success">
              Manual SSA review attested {formatDate(eligibility.manual_ssa_review.reviewed_on)}
              {eligibility.manual_ssa_review.reviewed_by_name ? ` by ${eligibility.manual_ssa_review.reviewed_by_name}` : ''}:{' '}
              {eligibility.manual_ssa_review.exception_proof_reference}
            </Alert>
          ) : canAttestManual ? (
            <div className="grid grid-cols-1 gap-3 sm:grid-cols-3">
              <div>
                <Label htmlFor="w2c-manual-review-date">Reviewed on</Label>
                <Input id="w2c-manual-review-date" type="date" value={reviewDate} onChange={(event) => setReviewDate(event.target.value)} />
              </div>
              <div>
                <Label htmlFor="w2c-manual-review-proof">Exception proof reference</Label>
                <Input id="w2c-manual-review-proof" value={reviewProof} onChange={(event) => setReviewProof(event.target.value)} />
              </div>
              <div>
                <Label htmlFor="w2c-manual-review-notes">Notes</Label>
                <Input id="w2c-manual-review-notes" value={reviewNotes} onChange={(event) => setReviewNotes(event.target.value)} />
              </div>
              <div>
                <Button
                  size="sm"
                  className="min-h-11 sm:min-h-9"
                  disabled={!reviewDate || !reviewProof.trim() || busy !== null}
                  loading={busy === 'manual_review'}
                  onClick={() => onAttestManualReview({ reviewed_on: reviewDate, exception_proof_reference: reviewProof, notes: reviewNotes || undefined })}
                >
                  Record manual SSA review sign-off
                </Button>
              </div>
            </div>
          ) : (
            <p className="text-xs text-neutral-600">A client administrator must record manual SSA/CPA review sign-off before this batch can be marked ready to file.</p>
          )}
        </div>
      )}

      <div className="space-y-2 border-t border-neutral-100 pt-3">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div>
            <p className="text-sm font-medium text-neutral-900">SSA EFW2C file (1,024-byte CRLF)</p>
            {batch.efw2c_download?.recorded ? (
              <p className="text-xs text-neutral-700" data-testid="efw2c-download-recorded">
                Downloaded {formatDate(batch.efw2c_download.downloaded_at)}
                {batch.efw2c_download.downloaded_by_name ? ` by ${batch.efw2c_download.downloaded_by_name}` : ''} · SHA-256{' '}
                <code className="font-mono">{batch.efw2c_download.latest_digest?.slice(0, 12)}…</code>
              </p>
            ) : (
              <p className="text-xs text-neutral-600">
                {eligibility.effective_channel === 'efw2c_upload'
                  ? 'Download the EFW2C file on the current ready batch before recording an EFW2C upload filing.'
                  : 'EFW2C file download applies only when the SSA channel is EFW2C Upload.'}
              </p>
            )}
          </div>
          {batch.permissions.can_download_efw2c ? (
            <Button
              variant="outline"
              size="sm"
              className="min-h-11 sm:min-h-9"
              disabled={busy !== null || !efw2cReady}
              loading={busy === 'efw2c'}
              onClick={onDownloadEfw2c}
            >
              <Download className="mr-2 h-4 w-4" aria-hidden="true" />
              Download SSA EFW2C (1,024-byte)
            </Button>
          ) : batch.permissions.demo_efw2c_blocked ? (
            <span className="text-xs text-neutral-600" data-testid="efw2c-demo-blocked">
              EFW2C download is disabled for demo companies outside local environments.
            </span>
          ) : (
            <span className="text-xs text-neutral-600" data-testid="efw2c-admin-only">
              Client administration access is required to download SSA EFW2C files.
            </span>
          )}
        </div>
        {eligibility.effective_channel === 'efw2c_upload' && !batch.permissions.demo_efw2c_blocked && visibleEfw2cProblems.length > 0 && (
          <Alert tone="warning" data-testid="efw2c-preflight-problems">
            <p className="font-semibold text-neutral-950">Fix before exporting SSA EFW2C</p>
            <ul className="mt-1 list-disc pl-5 text-xs">
              {visibleEfw2cProblems.map((problem) => <li key={problem}>{problem}</li>)}
            </ul>
          </Alert>
        )}
      </div>
    </div>
  );
}

function FilingBindingPanel({
  batch,
  companyId,
  writable,
  busy,
  setBusy,
  onError,
  onRecorded,
  download,
}: {
  batch: W2cBatchDetail;
  companyId: number;
  writable: boolean;
  busy: string | null;
  setBusy: (key: string | null) => void;
  onError: (message: string | null) => void;
  onRecorded: () => void;
  download: (key: string, action: () => Promise<{ blob: Blob; filename?: string }>, fallbackName: string) => Promise<void>;
}) {
  return (
    <div className="space-y-4 rounded-xl border border-neutral-200 p-4" data-testid="w2c-filing-binding-panel">
      <div>
        <h3 className="text-sm font-semibold text-neutral-900">W-2c agency filing evidence</h3>
        <p className="text-xs text-neutral-600">
          Record SSA W-2c and Guam DRT W-2cGU submission receipts directly against this batch.
        </p>
      </div>
      <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
        {batch.target_agencies.map((agency) => (
          <AgencyFilingForm
            key={agency}
            agency={agency}
            batch={batch}
            companyId={companyId}
            writable={writable}
            busy={busy}
            setBusy={setBusy}
            onError={onError}
            onRecorded={onRecorded}
            download={download}
          />
        ))}
      </div>
    </div>
  );
}

function AgencyFilingForm({
  agency,
  batch,
  companyId,
  writable,
  busy,
  setBusy,
  onError,
  onRecorded,
  download,
}: {
  agency: W2cAgency;
  batch: W2cBatchDetail;
  companyId: number;
  writable: boolean;
  busy: string | null;
  setBusy: (key: string | null) => void;
  onError: (message: string | null) => void;
  onRecorded: () => void;
  download: (key: string, action: () => Promise<{ blob: Blob; filename?: string }>, fallbackName: string) => Promise<void>;
}) {
  const linked = batch.filing_records?.[agency] ?? null;
  const chain = batch.amendment_chains?.[agency];
  const original = batch.originals[agency];
  const label = agency === 'ssa' ? 'SSA W-2c' : 'Guam DRT W-2cGU';
  const receiptLabel = agency === 'ssa' ? 'SSA receipt' : 'Guam DRT receipt';
  const [referenceNumber, setReferenceNumber] = useState('');
  const [preparerName, setPreparerName] = useState(batch.prepared_by_name ?? '');
  const [occurredAt, setOccurredAt] = useState('');
  const [notes, setNotes] = useState(batch.reason_summary ?? '');
  const [file, setFile] = useState<File | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const canSubmit = writable && (chain ? chain.can_record_submission : !linked || linked.status === 'rejected');
  const eventType = chain?.event_type ?? (linked?.status === 'rejected' ? 'resubmitted' : 'submitted');

  const submit = async (event: React.FormEvent) => {
    event.preventDefault();
    if (!file) return;
    setBusy(`filing:${agency}`);
    onError(null);
    try {
      const idempotencyKey =
        typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
          ? crypto.randomUUID()
          : `w2c-${batch.id}-${agency}-${Date.now()}`;
      const needsExternalOrigin = !chain?.chain_head_id && original?.source === 'external' && original.external_reference;
      await w2cCorrectionsApi.recordAmendmentFiling(companyId, {
        tax_year: batch.tax_year,
        agency,
        correction_record_id: batch.id,
        event_type: eventType,
        expected_head_id: chain?.chain_head_id ?? null,
        expected_effective_baseline_id: chain?.effective_baseline_id ?? null,
        external_original_reference: needsExternalOrigin ? original.external_reference : null,
        external_original_document_id: needsExternalOrigin ? (original.external_document?.id ?? null) : null,
        reference_number: referenceNumber.trim(),
        preparer_name: preparerName.trim(),
        occurred_at: occurredAt,
        notes: notes.trim(),
        idempotency_key: idempotencyKey,
        file,
      });
      setReferenceNumber('');
      setFile(null);
      if (fileInputRef.current) fileInputRef.current.value = '';
      onRecorded();
    } catch (failure) {
      onError(errorMessage(failure, `Could not record ${label} filing evidence.`));
    } finally {
      setBusy(null);
    }
  };

  return (
    <div className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/50 p-3" data-testid={`w2c-filing-${agency}`}>
      <div className="flex flex-wrap items-center justify-between gap-2">
        <p className="text-sm font-semibold text-neutral-900">{label} filing</p>
        {linked ? (
          <Badge variant={linked.status === 'rejected' ? 'danger' : 'success'}>
            {linked.status.replace(/_/g, ' ')}
          </Badge>
        ) : (
          <Badge variant="outline">Not recorded</Badge>
        )}
      </div>
      {linked && (
        <div className="flex flex-wrap items-center justify-between gap-2">
          <p className="text-xs text-neutral-700">
            {receiptLabel} · confirmation {redactSsnText(linked.confirmation_number)} · submitted {formatDate(linked.submitted_at)}
          </p>
          {linked.proof_document_id && (
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="min-h-11 sm:min-h-9"
              disabled={busy !== null}
              loading={busy === `filing-proof:${linked.proof_document_id}`}
              onClick={() => void download(
                `filing-proof:${linked.proof_document_id}`,
                () => w2cCorrectionsApi.downloadEvidence(companyId, batch.id, linked.proof_document_id!),
                redactSsnText(linked.proof_filename) || `w2c_${agency}_proof.pdf`,
              )}
            >
              <Download className="mr-1 h-4 w-4" aria-hidden="true" />
              Download proof
            </Button>
          )}
        </div>
      )}
      {canSubmit && (
        <form onSubmit={(event) => void submit(event)} className="space-y-2">
          <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
            <div>
              <Label htmlFor={`filing-ref-${agency}`}>Confirmation / receipt number</Label>
              <Input
                id={`filing-ref-${agency}`}
                value={referenceNumber}
                onChange={(event) => setReferenceNumber(event.target.value)}
              />
            </div>
            <div>
              <Label htmlFor={`filing-date-${agency}`}>Filing date</Label>
              <Input
                id={`filing-date-${agency}`}
                type="date"
                value={occurredAt}
                onChange={(event) => setOccurredAt(event.target.value)}
              />
            </div>
            <div>
              <Label htmlFor={`filing-preparer-${agency}`}>Preparer name</Label>
              <Input
                id={`filing-preparer-${agency}`}
                value={preparerName}
                onChange={(event) => setPreparerName(event.target.value)}
              />
            </div>
            <div>
              <Label htmlFor={`filing-file-${agency}`}>Receipt / filing PDF</Label>
              <input
                ref={fileInputRef}
                id={`filing-file-${agency}`}
                type="file"
                className="block w-full text-xs text-neutral-700"
                onChange={(event) => setFile(event.target.files?.[0] ?? null)}
              />
            </div>
          </div>
          <div>
            <Label htmlFor={`filing-notes-${agency}`}>Filing notes</Label>
            <Input
              id={`filing-notes-${agency}`}
              value={notes}
              onChange={(event) => setNotes(event.target.value)}
            />
          </div>
          <Button
            type="submit"
            size="sm"
            className="min-h-11 sm:min-h-9"
            loading={busy === `filing:${agency}`}
            disabled={busy !== null || !referenceNumber.trim() || !preparerName.trim() || !occurredAt || !notes.trim() || !file}
          >
            {eventType === 'resubmitted' ? `Retry ${label} filing` : `Record ${label} filing`}
          </Button>
        </form>
      )}
    </div>
  );
}

type DrtSiblingInput = { status: W2cDrtSiblingStatus; channel?: string; reference?: string; submitted_on?: string; notes?: string };

function DrtSiblingPanel({ batch, writable, busy, onSave }: {
  batch: W2cBatchDetail;
  writable: boolean;
  busy: string | null;
  onSave: (input: DrtSiblingInput & { lock_version: number }) => void;
}) {
  const tracking = batch.drt_sibling_tracking!;
  const snapshot = JSON.stringify(tracking);
  const [status, setStatus] = useState<W2cDrtSiblingStatus>(tracking.status);
  const [channel, setChannel] = useState(tracking.channel ?? '');
  const [reference, setReference] = useState(tracking.reference ?? '');
  const [submittedOn, setSubmittedOn] = useState(tracking.submitted_on ?? '');
  const [notes, setNotes] = useState(tracking.notes ?? '');
  const [reloaded, setReloaded] = useState(false);
  // The draft is paired with the tracking it was loaded from and that load's
  // lock_version. Another action that changes the recorded W-2cGU status
  // reloads the draft instead of letting a stale form overwrite it, and only
  // announces a conflict when the user had unsaved edits in this form.
  const [draftBase, setDraftBase] = useState({
    snapshot,
    lockVersion: batch.lock_version,
    status: tracking.status,
    channel: tracking.channel ?? '',
    reference: tracking.reference ?? '',
    submittedOn: tracking.submitted_on ?? '',
    notes: tracking.notes ?? '',
  });

  useEffect(() => {
    if (snapshot === draftBase.snapshot) {
      if (batch.lock_version !== draftBase.lockVersion) {
        setDraftBase((current) => ({ ...current, lockVersion: batch.lock_version }));
      }
      return;
    }
    const hasLocalEdits =
      status !== draftBase.status ||
      channel !== draftBase.channel ||
      reference !== draftBase.reference ||
      submittedOn !== draftBase.submittedOn ||
      notes !== draftBase.notes;
    const incomingDiffersFromLocal =
      status !== tracking.status ||
      channel !== (tracking.channel ?? '') ||
      reference !== (tracking.reference ?? '') ||
      submittedOn !== (tracking.submitted_on ?? '') ||
      notes !== (tracking.notes ?? '');
    setStatus(tracking.status);
    setChannel(tracking.channel ?? '');
    setReference(tracking.reference ?? '');
    setSubmittedOn(tracking.submitted_on ?? '');
    setNotes(tracking.notes ?? '');
    setDraftBase({
      snapshot,
      lockVersion: batch.lock_version,
      status: tracking.status,
      channel: tracking.channel ?? '',
      reference: tracking.reference ?? '',
      submittedOn: tracking.submitted_on ?? '',
      notes: tracking.notes ?? '',
    });
    setReloaded(hasLocalEdits && incomingDiffersFromLocal);
  }, [snapshot, batch.lock_version, draftBase, tracking, status, channel, reference, submittedOn, notes]);

  return (
    <div className="space-y-3 rounded-xl border border-neutral-200 p-4">
      <h3 className="text-sm font-semibold text-neutral-900">Guam DRT W-2cGU</h3>
      <p className="text-sm text-neutral-700">Track the Guam DRT W-2cGU submission for this batch separately from SSA.</p>
      {reloaded && (
        <Alert tone="info" data-testid="drt-sibling-reloaded">The Guam DRT W-2cGU status changed while you were editing. The form now shows the latest saved status.</Alert>
      )}
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <div>
          <Label htmlFor="drt-status">Status</Label>
          <Select id="drt-status" value={status} onChange={(event) => setStatus(event.target.value as W2cDrtSiblingStatus)} disabled={!writable}>
            {Object.entries(DRT_SIBLING_STATUS_LABELS).map(([value, text]) => <option key={value} value={value}>{text}</option>)}
          </Select>
        </div>
        <div>
          <Label htmlFor="drt-channel">Filed through</Label>
          <Select id="drt-channel" value={channel} onChange={(event) => setChannel(event.target.value)} disabled={!writable}>
            <option value="">Choose</option>
            {Object.entries(DRT_SIBLING_CHANNEL_LABELS).map(([value, text]) => <option key={value} value={value}>{text}</option>)}
          </Select>
        </div>
        <div>
          <Label htmlFor="drt-reference">Reference</Label>
          <Input id="drt-reference" value={reference} onChange={(event) => setReference(event.target.value)} disabled={!writable} />
        </div>
        <div>
          <Label htmlFor="drt-submitted">Submitted on</Label>
          <Input id="drt-submitted" type="date" value={submittedOn} onChange={(event) => setSubmittedOn(event.target.value)} disabled={!writable} />
        </div>
      </div>
      <div>
        <Label htmlFor="drt-notes">Notes</Label>
        <Textarea id="drt-notes" rows={2} value={notes} onChange={(event) => setNotes(event.target.value)} disabled={!writable} />
      </div>
      {writable && (
        <Button variant="secondary" size="sm" className="min-h-11 sm:min-h-9" disabled={busy !== null} loading={busy === 'drt'}
          onClick={() => {
            setReloaded(false);
            onSave({ lock_version: draftBase.lockVersion, status, channel: channel || undefined, reference: reference || undefined, submitted_on: submittedOn || undefined, notes: notes || undefined });
          }}>
          Save W-2cGU status
        </Button>
      )}
      {tracking.updated_at && (
        <p className="text-xs text-neutral-600">Last updated {formatDate(tracking.updated_at)}{tracking.updated_by_name ? ` by ${tracking.updated_by_name}` : ''}.</p>
      )}
    </div>
  );
}

function ItemCard({ item, editable, canFurnish, busy, onEdit, onRemove, onFurnish }: {
  item: W2cItem;
  editable: boolean;
  canFurnish: boolean;
  busy: string | null;
  onEdit: () => void;
  onRemove: () => void;
  onFurnish: (method: W2cFurnishingMethod, furnishedOn?: string) => void;
}) {
  const rows = useMemo(() => deltaRows(item.before_values, item.after_values), [item]);
  const [method, setMethod] = useState<W2cFurnishingMethod>(item.furnishing_method);
  const [furnishedOn, setFurnishedOn] = useState('');
  const mismatches = Object.entries(item.cumulative_baselines).filter(([, baseline]) => baseline && baseline.mismatched_fields.length > 0);

  return (
    <article className="space-y-3 rounded-xl border border-neutral-200 p-4" aria-label={`Correction for ${item.employee_name ?? 'employee'}`}>
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div>
          <p className="text-sm font-semibold text-neutral-950">{item.employee_name}</p>
          <p className="text-xs text-neutral-600" data-testid={`item-ssn-${item.id}`}>
            SSN previously reported {item.before_ssn_masked ?? '—'}{item.ssn_changed ? ` · Correct SSN ${item.after_ssn_masked}` : ''}
          </p>
          <div className="mt-1 flex flex-wrap gap-1">
            {item.touches_federal_fica && <Badge variant="info">Federal / FICA</Badge>}
            {item.touches_guam_withholding && <Badge variant="warning">Guam withholding</Badge>}
          </div>
        </div>
        {editable && (
          <div className="flex gap-1">
            <Button variant="ghost" size="sm" className="min-h-11 sm:min-h-9" onClick={onEdit} disabled={busy !== null}>
              <Pencil className="mr-1 h-4 w-4" aria-hidden="true" />
              Edit
            </Button>
            <Button variant="ghost" size="sm" className="min-h-11 sm:min-h-9" onClick={onRemove} disabled={busy !== null} aria-label={`Remove correction for ${item.employee_name ?? 'employee'}`}>
              <Trash2 className="h-4 w-4" aria-hidden="true" />
            </Button>
          </div>
        )}
      </div>

      {(item.divergent_shared_fields.length > 0 || mismatches.length > 0) && (
        <Alert tone="warning">
          {item.divergent_shared_fields.length > 0 && (
            <p>SSA and Guam DRT disagree on {item.divergent_shared_fields.map(fieldLabel).join(', ')}. Use separate single-agency batches.</p>
          )}
          {mismatches.map(([agency, baseline]) => (
            <p key={agency}>
              Previously Reported differs from accepted {AGENCY_LABELS[agency as W2cAgency]} history: {baseline!.mismatched_fields.map(fieldLabel).join(', ')}.
            </p>
          ))}
        </Alert>
      )}

      <div className="overflow-x-auto">
        <table className="w-full min-w-[520px] text-sm">
          <thead>
            <tr className="text-left text-xs font-semibold uppercase tracking-wide text-neutral-600">
              <th scope="col" className="pb-1">Item</th>
              <th scope="col" className="pb-1 text-right">Previously Reported</th>
              <th scope="col" className="pb-1 text-right">Correct Information</th>
              <th scope="col" className="pb-1 text-right">Difference</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.key} className="border-t border-neutral-100">
                <th scope="row" className="py-1.5 pr-2 text-left font-medium text-neutral-800">{row.label}</th>
                <td className="py-1.5 text-right tabular-nums">{row.before}</td>
                <td className="py-1.5 text-right tabular-nums">{row.after}</td>
                <td className="py-1.5 text-right tabular-nums">{row.difference ?? ''}</td>
              </tr>
            ))}
            {item.ssn_changed && (
              <tr className="border-t border-neutral-100">
                <th scope="row" className="py-1.5 pr-2 text-left font-medium text-neutral-800">SSN</th>
                <td className="py-1.5 text-right">{item.before_ssn_masked}</td>
                <td className="py-1.5 text-right">{item.after_ssn_masked}</td>
                <td />
              </tr>
            )}
          </tbody>
        </table>
      </div>

      <div className="flex flex-wrap items-end gap-2 border-t border-neutral-100 pt-3">
        <div className="min-w-[14rem]">
          <Label htmlFor={`furnish-${item.id}`}>Employee copy</Label>
          <Select id={`furnish-${item.id}`} value={method} onChange={(event) => setMethod(event.target.value as W2cFurnishingMethod)} disabled={!canFurnish}>
            {Object.entries(FURNISHING_LABELS).map(([value, text]) => <option key={value} value={value}>{text}</option>)}
          </Select>
        </div>
        {canFurnish && method !== 'pending' && (
          <div>
            <Label htmlFor={`furnish-date-${item.id}`}>Furnished on</Label>
            <Input id={`furnish-date-${item.id}`} type="date" value={furnishedOn} onChange={(event) => setFurnishedOn(event.target.value)} />
          </div>
        )}
        {canFurnish && (
          <Button variant="secondary" size="sm" className="min-h-11 sm:min-h-9" disabled={busy !== null || (method === item.furnishing_method && !furnishedOn)} loading={busy === `furnish:${item.id}`} onClick={() => onFurnish(method, furnishedOn || undefined)}>
            Save copy status
          </Button>
        )}
        {item.furnished_at && (
          <p className="text-xs text-neutral-600">Recorded {formatDate(item.furnished_at)}{item.furnished_by_name ? ` by ${item.furnished_by_name}` : ''}.</p>
        )}
      </div>
    </article>
  );
}

function W3cTotals({ batch }: { batch: W2cBatchDetail }) {
  const totals = batch.w3c_totals;
  if (totals.employee_count === 0) return null;
  return (
    <section aria-labelledby="w3c-heading" className="space-y-2">
      <h3 id="w3c-heading" className="text-sm font-semibold text-neutral-900">Company W-3c totals</h3>
      <p className="text-sm text-neutral-700">
        {totals.employee_count} employee{totals.employee_count === 1 ? '' : 's'} corrected · {totals.federal_fica_count} federal / FICA · {totals.guam_withholding_count} Guam withholding
      </p>
      <div className="overflow-x-auto">
        <table className="w-full min-w-[520px] text-sm">
          <thead>
            <tr className="text-left text-xs font-semibold uppercase tracking-wide text-neutral-600">
              <th scope="col" className="pb-1">Box</th>
              <th scope="col" className="pb-1 text-right">Previously Reported</th>
              <th scope="col" className="pb-1 text-right">Correct Information</th>
              <th scope="col" className="pb-1 text-right">Difference</th>
            </tr>
          </thead>
          <tbody>
            {MONEY_FIELDS.map((field) => {
              const row = totals.boxes[field];
              if (!row) return null;
              return (
                <tr key={field} className="border-t border-neutral-100">
                  <th scope="row" className="py-1.5 pr-2 text-left font-medium text-neutral-800">{fieldLabel(field)}</th>
                  <td className="py-1.5 text-right tabular-nums">{formatMoney(row.before)}</td>
                  <td className="py-1.5 text-right tabular-nums">{formatMoney(row.after)}</td>
                  <td className="py-1.5 text-right tabular-nums">{formatMoney(row.difference, { signed: true })}</td>
                </tr>
              );
            })}
            {Object.entries(totals.box12).map(([code, row]) => (
              <tr key={code} className="border-t border-neutral-100">
                <th scope="row" className="py-1.5 pr-2 text-left font-medium text-neutral-800">Box 12 code {code}</th>
                <td className="py-1.5 text-right tabular-nums">{formatMoney(row.before)}</td>
                <td className="py-1.5 text-right tabular-nums">{formatMoney(row.after)}</td>
                <td className="py-1.5 text-right tabular-nums">{formatMoney(row.difference, { signed: true })}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}

function VoidDialog({ busy, onClose, onConfirm }: { busy: boolean; onClose: () => void; onConfirm: (reason: string) => void }) {
  const [reason, setReason] = useState('');
  return (
    <Dialog open onOpenChange={(next) => { if (!next) onClose(); }}>
      <DialogContent className="w-full max-w-md">
        <DialogHeader>
          <DialogTitle>Void this batch?</DialogTitle>
          <DialogDescription>A voided batch stays in the record and can't be edited. Start a new batch for any corrections still needed.</DialogDescription>
        </DialogHeader>
        <div className="mt-4">
          <Label htmlFor="w2c-void-reason">Reason</Label>
          <Textarea id="w2c-void-reason" rows={2} value={reason} onChange={(event) => setReason(event.target.value)} />
        </div>
        <DialogFooter>
          <Button variant="secondary" onClick={onClose}>Keep batch</Button>
          <Button variant="danger" onClick={() => onConfirm(reason)} disabled={!reason.trim()} loading={busy}>Void batch</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
