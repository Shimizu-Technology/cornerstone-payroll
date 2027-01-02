import { payRunPath } from '@/lib/routes';
import { useEffect, useRef, useState } from 'react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Button, ButtonLink } from '@/components/ui/button';
import { ClientRaises } from '@/components/payroll-submissions/ClientRaises';
import { ImportModal } from '@/components/import/ImportModal';
import { TipsAlreadyPaidQuestion } from '@/components/import/TipsAlreadyPaidQuestion';
import { useOptionalWorkerStatusAccess } from '@/hooks/useSelectedCompanyCapability';
import { useReportUnsaved } from '@/hooks/useReportUnsaved';
import { ApiError, payPeriodsApi, type ImportPreviewResponse } from '@/services/api';
import { adminPayrollSubmissionsApi, type PeriodDetail } from '@/services/payrollSubmissions';
import { formatDate, formatDateRange } from '@/lib/utils';
import { formatGuam } from '@/lib/payrollSubmissionFormat';
import { formatGuamDateTime } from '@/lib/utils';
import type { PayPeriod, PayrollItem } from '@/types';

type ReplacementPackage = { package_id: string; package_revision?: number };

/** The client's files for one period, made into its payroll: start the run when there is none, then use the files without picking them again. */
// onApplied gets the run the import returned, when there is one, so the pay
// run can show the imported rows instead of what was on screen before.
export function PortalImportAction({ period, companyId, onApplied, onStarted, onRaisesDecided, onReviewClosed, onUnsavedChange, autoOpen = false }: { period: PeriodDetail; companyId: number; onApplied: (payPeriod?: PayPeriod & { payroll_items?: PayrollItem[] }) => void; onStarted?: (detail: PeriodDetail) => void; onRaisesDecided?: () => void; onReviewClosed?: () => void; onUnsavedChange?: (unsaved: boolean) => void; autoOpen?: boolean }) {
  const workerStatusAccess = useOptionalWorkerStatusAccess(companyId);
  const [selectedId, setSelectedId] = useState(period.submissions.find(row => row.current)?.id);
  const [supersededReason, setSupersededReason] = useState('');
  const [dispositionReason, setDispositionReason] = useState('');
  const [replace, setReplace] = useState(false);
  const [replaceReason, setReplaceReason] = useState('');
  const [replacement, setReplacement] = useState<ReplacementPackage | null>(null);
  const [preview, setPreview] = useState<ImportPreviewResponse | null>(null);
  const [busy, setBusy] = useState(false);
  const { notify } = useFeedback();
  const [resolve, setResolve] = useState(false);
  const [tipsPaid, setTipsPaid] = useState(period.intake_descriptor?.tips_default === 'already_paid_out');
  const [staffWorkbook, setStaffWorkbook] = useState<File | null>(null);
  const [savedImports, setSavedImports] = useState(0);
  const [appliedSelection, setAppliedSelection] = useState<number | null>(null);
  const [reviewFiles, setReviewFiles] = useState(false);
  const [startedRunId, setStartedRunId] = useState<number | null>(null);
  const [startError, setStartError] = useState<{ message: string; payDate: string | null } | null>(null);
  // Importing waits for every raise, so the review never opens by itself before then.
  const [raisesWaiting, setRaisesWaiting] = useState(period.raises_waiting ?? 0);
  const [declining, setDeclining] = useState(false);
  const selected = period.submissions.find(row => row.id === selectedId);
  const runId = period.pay_period_id || startedRunId;
  const applied = selected && (appliedSelection === selected.id
    || selected.imports?.some(record => record.pay_period_id === runId && record.status === 'applied'));
  // Typed reasons and a chosen workbook live only here; switching clients or leaving asks first.
  // Only what is on screen counts: a reason whose box was closed isn't being written.
  useReportUnsaved(Boolean(declining || staffWorkbook || (selected && !selected.current && supersededReason.trim())
    || (replace && replaceReason.trim()) || (resolve && dispositionReason.trim())), onUnsavedChange);
  // A workbook sent as a link has to be attached by staff before review.
  const needsWorkbook = Boolean(selected?.changes_link_url && !selected.documents.some(doc => doc.role === 'changes_workbook'));
  const resetReplacement = (offer: ReplacementPackage | null = null) => {
    setReplacement(offer);
    setReplace(false);
    setReplaceReason('');
  };
  const open = async (targetRunId: number | null = runId) => {
    if (!targetRunId || !selected) return;
    setBusy(true);
    try {
      const result = await payPeriodsApi.previewPortalSubmission(targetRunId, selected.id, {
        offer_replacement: replace ? undefined : true,
        superseded_reason: !selected.current ? supersededReason.trim() : undefined,
        supersedes_package_id: replace ? replacement?.package_id : undefined,
        supersession_reason: replace ? replaceReason.trim() : undefined,
        tips_paid_out_from_tips: tipsPaid,
        staff_workbook: staffWorkbook || undefined,
      });
      if ('replacement_required' in result) {
        resetReplacement(result.current_package);
      } else {
        resetReplacement();
        setPreview(result);
      }
    } catch (err) {
      // Keep review usable when the staff UI deploys ahead of the API.
      const details = (err as { details?: { replacement_required?: boolean; current_package?: ReplacementPackage } })?.details;
      if (details?.replacement_required && details.current_package?.package_id) {
        resetReplacement(details.current_package);
        if (!replace) return;
      }
      notify({ tone: 'error', message: err instanceof Error ? err.message : 'Could not open import review' });
    } finally { setBusy(false); }
  };
  // A confirmed payday sends back the exact date the person saw; the server
  // refuses, showing the new date, if the payday has since changed.
  const start = async (confirmedPayDate?: string) => {
    setBusy(true);
    setStartError(null);
    try {
      const result = await adminPayrollSubmissionsApi.startPayroll(period.id ? String(period.id) : period.ref, confirmedPayDate);
      setStartedRunId(result.pay_period_id);
      onStarted?.(result.data);
      if (selected?.current && !needsWorkbook && !raisesWaiting) await open(result.pay_period_id);
    } catch (err) {
      const data = err instanceof ApiError ? (err.data as { code?: string; pay_date?: string } | undefined) : undefined;
      setStartError({ message: err instanceof Error ? err.message : 'Could not start this payroll',
        payDate: data?.code === 'pay_date_confirmation_required' && data.pay_date ? data.pay_date : null });
    } finally { setBusy(false); }
  };
  // Opened from the pay run: go straight to the review when nothing else is needed first.
  const autoOpened = useRef(false);
  useEffect(() => {
    if (!autoOpen || autoOpened.current || !runId || !selected?.current || needsWorkbook || applied || raisesWaiting) return;
    autoOpened.current = true;
    void open();
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once, on mount
  }, []);
  const disposition = async () => {
    const current = period.submissions.find(row => row.current);
    if (!current || !runId) return;
    setBusy(true);
    try {
      await payPeriodsApi.resolvePortalSource(runId, current.id, dispositionReason.trim());
      setResolve(false); setDispositionReason('');
      notify({ tone: 'success', message: 'Reason recorded. This submission is marked as not used.' });
      // Saved on the server by now: the Inbox drops these files from waiting right away.
      window.dispatchEvent(new Event('portal-work-changed'));
      onApplied();
    }
    catch (err) { notify({ tone: 'error', message: err instanceof Error ? err.message : 'Could not record why this submission is not being used' }); }
    finally { setBusy(false); }
  };
  // A finished import saved the workbook and reasons; a failed one keeps them here to try again.
  const importSaved: typeof onApplied = payPeriod => {
    setStaffWorkbook(null);
    setSupersededReason('');
    setReplaceReason('');
    setSavedImports(count => count + 1);
    setAppliedSelection(selectedId ?? null);
    setReviewFiles(false);
    onApplied(payPeriod);
  };
  // Two sets sent in the same minute need the seconds to tell them apart.
  const sentLabel = (at: string) => period.submissions.filter(row => formatGuam(row.submitted_at) === formatGuam(at)).length > 1
    ? formatGuamDateTime(at, { year: undefined }) : formatGuam(at);
  if (!selected) return <p className="text-sm text-neutral-700">No files from the client yet.</p>;
  const raises = period.raises_waiting !== undefined && <ClientRaises periodRef={period.id ? String(period.id) : period.ref} companyId={companyId}
    onWaitingChange={setRaisesWaiting} onDecided={onRaisesDecided} onUnsavedChange={setDeclining} />;
  if (!runId) {
    const dates = period.start_date && period.end_date ? formatDateRange(period.start_date, period.end_date) : period.label;
    return <div className="space-y-4">{raises}<section aria-label="Start this payroll" className="space-y-3">
      {/* A voided or ambiguous link: starting here would add a run beside the right one. */}
      {period.pay_period_link_error ? <p role="alert" className="break-words text-sm text-warning-950">{period.pay_period_link_error}</p> : <>
        <p className="text-sm text-neutral-700">No payroll exists for these dates yet. Start it here, then the client’s files open for review. You won’t need to pick them again.</p>
        <Button disabled={busy} loading={busy} loadingLabel="Starting…" onClick={() => void start()}>Start the {dates} payroll</Button>
      </>}
      {startError && <div role="alert" className="space-y-2 rounded-lg border border-warning-200 bg-warning-50 p-3 text-sm text-warning-950">
        <p className="break-words">{startError.message}</p>
        {startError.payDate && <Button variant="outline" disabled={busy} onClick={() => void start(startError.payDate!)}>Use {formatDate(startError.payDate)} and start</Button>}
      </div>}
    </section></div>;
  }
  if (applied && !preview && !reviewFiles) return <div className="space-y-4">{raises}<section aria-label="Portal import" className="space-y-3">
    <h3 className="font-semibold">Client files added to payroll</h3>
    <div className="flex flex-wrap items-center gap-2">
      {autoOpen
        ? <Button onClick={onReviewClosed}>Back to payroll</Button>
        : <ButtonLink to={payRunPath(companyId, runId, 'work')}>Open payroll</ButtonLink>}
      <Button variant="ghost" onClick={() => setReviewFiles(true)}>Review the files</Button>
    </div>
  </section></div>;
  return <div className="space-y-4">{raises}<section aria-label="Portal import" className="space-y-3">
    <h3 className="font-semibold">Review the client’s payroll files</h3>
    {applied && <Button variant="ghost" onClick={() => setReviewFiles(false)}>Back to import summary</Button>}
    <p className="text-sm text-neutral-700">This opens the client’s files so you can check them. Nothing goes into the payroll until you apply it there.</p>
    {period.submissions.length > 1 && <label className="block text-sm">Files the client sent<select className="mt-1 block min-h-11 w-full rounded-md border border-neutral-300 bg-white px-3" value={selectedId} disabled={busy} onChange={e => { setSelectedId(Number(e.target.value)); setStaffWorkbook(null); setSupersededReason(''); resetReplacement(); }}>
      {period.submissions.map(row => <option key={row.id} value={row.id}>Sent {sentLabel(row.submitted_at)}{row.current ? ' (latest)' : ' (older, replaced by newer files)'}</option>)}
    </select></label>}
    {!selected.current && <label className="block text-sm">Why use older files instead of the latest?<textarea className="mt-1 block min-h-20 w-full rounded-md border border-neutral-300 p-2" maxLength={2000} value={supersededReason} onChange={e => setSupersededReason(e.target.value)} /></label>}
    {selected.changes_link_url && !selected.documents.some(doc => doc.role === 'changes_workbook') && <div className="space-y-2 rounded-lg border border-primary-200 bg-primary-50 p-3">
      <a className="break-all text-sm underline" href={selected.changes_link_url} target="_blank" rel="noopener noreferrer">Client’s tips &amp; loans workbook link</a>
      <p className="text-sm">Open it, download the workbook, and attach it here.</p>
      <label className="block text-sm font-medium">Downloaded workbook (Excel)<input key={`${selected.id}-${savedImports}`} className="mt-2 block w-full text-sm" type="file" accept=".xlsx" onChange={e => setStaffWorkbook(e.target.files?.[0] || null)} /></label>
      <p className="text-sm text-neutral-600">Saved as staff evidence with your name and the import. The client’s files stay as sent.</p>
    </div>}
    {resolve && <label className="block text-sm">Why aren’t the latest files being used?<textarea className="mt-1 block min-h-20 w-full rounded-md border border-neutral-300 p-2" maxLength={2000} value={dispositionReason} onChange={e => setDispositionReason(e.target.value)} /></label>}
    {period.intake_descriptor?.key === 'cornerstone_workbook'
      ? <p className="text-sm text-neutral-700">Tips: {tipsPaid ? 'staff already have them, so they’re taxed but not paid again on the check' : 'paid on the check'}. This is the client’s setting. Change it in How this client runs.</p>
      : <TipsAlreadyPaidQuestion name={`tips-paid-${selected.id}`} value={tipsPaid} onChange={setTipsPaid} disabled={busy} perPerson />}
    {replacement && <div className="space-y-2 rounded-lg border border-warning-200 p-3">
      <p className="text-sm">Other files for this period are already being reviewed. Choose “Use corrected files” to replace them with these files.</p>
      <label className="flex min-h-11 items-center gap-2 text-sm"><input type="checkbox" checked={replace} onChange={e => setReplace(e.target.checked)} />Use corrected files</label>
      {replace && <label className="block text-sm">What changed?<textarea className="mt-1 block w-full rounded-md border border-neutral-300 p-2" value={replaceReason} onChange={e => setReplaceReason(e.target.value)} /></label>}
    </div>}
    {raisesWaiting > 0 && <p className="text-sm text-neutral-700">You can look through the files now. The import itself waits until {raisesWaiting === 1 ? 'the raise above is' : `all ${raisesWaiting} raises above are`} approved or declined.</p>}
    <div className="flex flex-col gap-2 sm:flex-row">
      <Button variant={raisesWaiting > 0 || period.allowed_actions?.includes('acknowledge') ? 'outline' : 'primary'} disabled={busy || (!selected.current && !supersededReason.trim()) || (replace && !replaceReason.trim())} onClick={() => void open()}>{busy ? 'Opening…' : replace ? 'Use corrected files' : 'Use the client’s files'}</Button>
      <Button variant="outline" disabled={busy} onClick={() => setResolve(!resolve)}>Don’t use these files</Button>
    </div>
    {resolve && <Button variant="outline" disabled={busy || !dispositionReason.trim()} onClick={() => void disposition()}>Save: don’t use the latest files</Button>}
    {preview && <ImportModal key={`${preview.import_id}-${preview.portal_source?.selection_id}`} open initialPreview={preview} payPeriodId={runId} companyId={companyId} onOpenChange={open => { if (!open) { setPreview(null); onReviewClosed?.(); } }} onImportComplete={importSaved} canReactivateWorkers={workerStatusAccess.canReactivate} canRehireWorkers={workerStatusAccess.canRehire} />}
  </section></div>;
}
