import { useState, type ChangeEvent } from 'react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { formatDate } from '@/lib/display-date';
import { saveBlob } from '@/lib/save-blob';
import {
  certifiedPayrollApi,
  type CertifiedPayrollClassificationRecord,
  type WageDeterminationRecord,
  type WdRateInput,
  type WdRateRecord,
} from '@/services/certified-payroll';
import { WageDeterminationForm } from './WageDeterminationForm';
import { WdRateForm } from './WdRateForm';
import { WdRateImport } from './WdRateImport';
import { addRates, conformanceStatusLabels, dollars, fileSize, wdChangeReasonLabels, wdConstructionTypeLabels } from './labels';

interface Props {
  companyId: number;
  projectId: number;
  wageDetermination: WageDeterminationRecord;
  classifications: CertifiedPayrollClassificationRecord[];
  canManage: boolean;
  startOpen: boolean;
  onChanged: (done?: string) => void;
}

function message(problem: unknown, fallback: string): string {
  return problem instanceof Error && problem.message ? problem.message : fallback;
}

/** One revision of a wage determination: its dates, PDF and trade rates. */
export function WageDeterminationRevision({ companyId, projectId, wageDetermination: wd, classifications, canManage, startOpen, onChanged }: Props) {
  const [open, setOpen] = useState(startOpen);
  const [editing, setEditing] = useState(false);
  const [addingRate, setAddingRate] = useState(false);
  const [editingRateId, setEditingRateId] = useState<number | null>(null);
  const [importing, setImporting] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');

  const rated = new Set(wd.rates.map((rate) => rate.classification_id));
  const available = classifications.filter((classification) => !rated.has(classification.id));

  async function run(action: () => Promise<unknown>, done: string, failure: string) {
    if (busy) return;
    setBusy(true);
    setError('');
    try {
      await action();
      onChanged(done);
    } catch (problem) {
      setError(message(problem, failure));
    } finally {
      setBusy(false);
    }
  }

  async function download() {
    if (busy || !wd.document) return;
    setBusy(true);
    setError('');
    try {
      const { blob, filename } = await certifiedPayrollApi.downloadWageDeterminationDocument(companyId, projectId, wd.id);
      saveBlob(blob, filename || wd.document.filename);
    } catch (problem) {
      setError(message(problem, 'The document could not be downloaded.'));
    } finally {
      setBusy(false);
    }
  }

  async function upload(event: ChangeEvent<HTMLInputElement>) {
    const file = event.target.files?.[0];
    event.target.value = '';
    if (!file) return;
    await run(() => certifiedPayrollApi.uploadWageDeterminationDocument(companyId, projectId, wd.id, file),
      `Saved the PDF for ${wd.label}.`, 'The PDF could not be uploaded.');
  }

  async function removeRate(rate: WdRateRecord) {
    await run(() => certifiedPayrollApi.removeRate(companyId, projectId, wd.id, rate.id),
      `Removed the ${rate.classification_name} rate.`, 'The rate could not be removed.');
  }

  async function saveRate(rate: WdRateRecord | null, payload: WdRateInput) {
    // Busy while saving, so another editor can't be opened and then closed by this save finishing.
    setBusy(true);
    try {
      if (rate) await certifiedPayrollApi.updateRate(companyId, projectId, wd.id, rate.id, payload);
      else await certifiedPayrollApi.addRate(companyId, projectId, wd.id, payload);
      setAddingRate(false);
      setEditingRateId(null);
      onChanged(rate ? `Saved the ${rate.classification_name} rate.` : 'Added the rate.');
    } finally {
      setBusy(false);
    }
  }

  return (
    <li className="space-y-3 py-4">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <div className="min-w-0 max-w-full space-y-1 [overflow-wrap:anywhere]">
          <div className="flex flex-wrap items-center gap-2">
            <h4 className="font-medium text-neutral-950">{wd.label}</h4>
            <Badge variant="outline">{wdChangeReasonLabels[wd.change_reason]}</Badge>
          </div>
          <p className="text-sm text-neutral-600">
            From {formatDate(wd.effective_on)}{wd.ends_on ? ` to ${formatDate(wd.ends_on)}` : ', no end date'}
            {wd.construction_type ? ` · ${wdConstructionTypeLabels[wd.construction_type]} construction` : ''}
          </p>
          {wd.source_url && (
            <p className="text-sm">
              <a href={wd.source_url} target="_blank" rel="noopener noreferrer" className="text-primary-700 underline">Where it was published</a>
            </p>
          )}
        </div>
        <div className="flex flex-wrap gap-2">
          {canManage && !editing && (
            <Button type="button" variant="outline" className="min-h-11" onClick={() => setEditing(true)} aria-label={`Edit ${wd.label}`}>Edit</Button>
          )}
          <Button type="button" variant="outline" className="min-h-11" onClick={() => setOpen((value) => !value)} aria-expanded={open}
            aria-label={`${open ? 'Hide' : 'Show'} rates for ${wd.label}`}>
            {open ? 'Hide rates' : `Show rates (${wd.rates.length})`}
          </Button>
        </div>
      </div>

      {error && <Alert tone="error">{error}</Alert>}

      {editing && canManage && (
        <WageDeterminationForm wageDetermination={wd} submitLabel="Save revision" onCancel={() => setEditing(false)}
          onSubmit={async (payload) => {
            await certifiedPayrollApi.updateWageDetermination(companyId, projectId, wd.id, payload);
            setEditing(false);
            onChanged(`Saved ${wd.label}.`);
          }} />
      )}

      <div className="flex flex-wrap items-center gap-3 text-sm">
        {wd.document ? (
          <>
            <span className="min-w-0 [overflow-wrap:anywhere]">PDF on file: {wd.document.filename} ({fileSize(wd.document.byte_size)})</span>
            <Button type="button" variant="outline" className="min-h-11" onClick={() => void download()} disabled={busy}
              aria-label={`Download the PDF for ${wd.label}`}>Download PDF</Button>
          </>
        ) : (
          <span className="text-neutral-600">No PDF on file yet.</span>
        )}
        {canManage && (
          <label className="flex min-h-11 flex-wrap items-center gap-2">
            <span>{wd.document ? 'Replace the PDF' : 'Upload the PDF'}</span>
            <input type="file" accept="application/pdf,.pdf" disabled={busy} onChange={(event) => void upload(event)}
              aria-label={`${wd.document ? 'Replace' : 'Upload'} the PDF for ${wd.label}`} />
          </label>
        )}
      </div>

      {open && (
        <div className="space-y-3">
          {wd.rates.length === 0 ? (
            <p className="text-sm text-neutral-600">No rates yet. Add each trade’s rate, or import them from a file.</p>
          ) : (
            <div className="max-w-full overflow-x-auto">
              <table className="w-full text-left text-sm" aria-label={`Rates for ${wd.label}`}>
                <thead>
                  <tr className="border-b border-neutral-200 text-xs text-neutral-600">
                    <th scope="col" className="py-1 pr-3 font-medium">Trade</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Basic</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Fringe</th>
                    <th scope="col" className="py-1 pr-3 font-medium">Total</th>
                    {canManage && <th scope="col" className="py-1 font-medium"><span className="sr-only">Actions</span></th>}
                  </tr>
                </thead>
                <tbody>
                  {wd.rates.map((rate) => (
                    <tr key={rate.id} className="border-b border-neutral-100 align-top">
                      <td className="py-2 pr-3 [overflow-wrap:anywhere]">
                        {rate.classification_name}
                        {rate.classification_archived && <span className="block text-xs text-neutral-600">Classification archived</span>}
                        {rate.is_conformance && (
                          <span className="mt-1 block">
                            <Badge variant="warning" wrap>Conformed · {conformanceStatusLabels[rate.conformance_sf1444_status]}</Badge>
                            {rate.conformance_retroactive_from && (
                              <span className="block text-xs text-neutral-600">Retroactive from {formatDate(rate.conformance_retroactive_from)}</span>
                            )}
                          </span>
                        )}
                      </td>
                      <td className="py-2 pr-3">{dollars(rate.basic_hourly_rate)}</td>
                      <td className="py-2 pr-3">{dollars(rate.fringe_hourly_rate)}</td>
                      <td className="py-2 pr-3">{dollars(addRates(rate.basic_hourly_rate, rate.fringe_hourly_rate))}</td>
                      {canManage && (
                        <td className="py-2">
                          <div className="flex flex-wrap gap-2">
                            <Button type="button" variant="outline" className="min-h-11" onClick={() => setEditingRateId(rate.id)} disabled={busy}
                              aria-label={`Edit the ${rate.classification_name} rate on ${wd.label}`}>Edit</Button>
                            <Button type="button" variant="outline" className="min-h-11" onClick={() => void removeRate(rate)} disabled={busy}
                              aria-label={`Remove the ${rate.classification_name} rate from ${wd.label}`}>Remove</Button>
                          </div>
                        </td>
                      )}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}

          {canManage && editingRateId !== null && (() => {
            const rate = wd.rates.find((candidate) => candidate.id === editingRateId);
            return rate ? (
              <WdRateForm key={rate.id} rate={rate} revisionLabel={wd.label} onCancel={() => setEditingRateId(null)} onSubmit={(payload) => saveRate(rate, payload)} />
            ) : null;
          })()}
          {canManage && addingRate && (
            <WdRateForm classifications={available} revisionLabel={wd.label} onCancel={() => setAddingRate(false)} onSubmit={(payload) => saveRate(null, payload)} />
          )}
          {canManage && importing && (
            <WdRateImport companyId={companyId} projectId={projectId} wageDetermination={wd}
              onImported={(summary) => { setImporting(false); onChanged(summary); }} onCancel={() => setImporting(false)} />
          )}
          {canManage && !addingRate && !importing && editingRateId === null && (
            <div className="flex flex-wrap gap-2">
              <Button type="button" className="min-h-11" onClick={() => setAddingRate(true)} disabled={available.length === 0}
                aria-label={`Add a rate to ${wd.label}`}>Add rate</Button>
              <Button type="button" variant="outline" className="min-h-11" onClick={() => setImporting(true)}
                aria-label={`Import rates for ${wd.label}`}>Import rates</Button>
              {available.length === 0 && <p className="self-center text-sm text-neutral-600">Every active classification has a rate. Add a classification to rate another trade.</p>}
            </div>
          )}
        </div>
      )}
    </li>
  );
}
