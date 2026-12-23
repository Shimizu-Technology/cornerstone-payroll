import { useEffect, useState, type ReactElement } from 'react';
import { FileSignature } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { PdfPreviewProvider, useMountedPdfPreview } from '@/components/documents/PdfPreview';
import { formatDate } from '@/lib/display-date';
import { formatGuamDateTime } from '@/lib/utils';
import { ApiError } from '@/services/api';
import { employeeSignedFormsApi, type EmployeeSignedForm } from '@/services/employee-signed-forms';
import { w4ReviewsApi } from '@/services/w4-reviews';
import { w9ReviewsApi } from '@/services/w9-digital';

const FORM_LABEL = { w4: 'Form W-4', w9: 'Form W-9' } as const;

function statusLabel(row: EmployeeSignedForm): { text: string; variant: 'success' | 'info' | 'warning' | 'default' } {
  if (row.status === 'applied') return { text: 'Applied', variant: 'success' };
  if (row.status === 'applied_for_pending_tin') return { text: 'Applied, TIN applied for', variant: 'success' };
  if (row.status === 'pending') return { text: 'Signed, waiting for review', variant: 'info' };
  if (row.status === 'rejected') return { text: 'Returned', variant: 'warning' };
  return { text: row.status.replace(/_/g, ' ').replace(/^\w/, (letter) => letter.toUpperCase()), variant: 'default' };
}

/**
 * The forms this worker signed online, on their Documents tab: when each was signed and applied, and its signed PDF
 * (the masked copy, which the server logs). Staff only; nothing shows for someone who can't open the reviews.
 */
export function EmployeeSignedFormsCard({ companyId, employeeId }: { companyId: number; employeeId: number }): ReactElement | null {
  return (
    <PdfPreviewProvider>
      <SignedForms companyId={companyId} employeeId={employeeId} />
    </PdfPreviewProvider>
  );
}

function SignedForms({ companyId, employeeId }: { companyId: number; employeeId: number }): ReactElement | null {
  const preview = useMountedPdfPreview();
  const [rows, setRows] = useState<EmployeeSignedForm[] | null>(null);
  const [hidden, setHidden] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [opening, setOpening] = useState<string | null>(null);

  useEffect(() => {
    const controller = new AbortController();
    setRows(null);
    setHidden(false);
    setError(null);
    employeeSignedFormsApi.list(companyId, employeeId, controller.signal)
      .then((response) => { if (!controller.signal.aborted) setRows(response.data); })
      .catch((caught: unknown) => {
        if (controller.signal.aborted) return;
        // No access to signed forms: leave the tab to the uploaded files.
        if (caught instanceof ApiError && (caught.status === 403 || caught.status === 404)) setHidden(true);
        else setError(caught instanceof Error ? caught.message : 'Could not load the signed forms.');
      });
    return () => controller.abort();
  }, [companyId, employeeId]);

  async function open(row: EmployeeSignedForm) {
    const key = `${row.form}:${row.review_id}`;
    setOpening(key);
    setError(null);
    try {
      const result = row.form === 'w4'
        ? await w4ReviewsApi.maskedCopy(companyId, row.review_id)
        : await w9ReviewsApi.maskedCopy(companyId, row.review_id);
      preview({ blob: result.blob, filename: result.filename || `form-${row.form}-masked.pdf`, title: `Masked ${FORM_LABEL[row.form]}` });
    } catch (caught) {
      setError(caught instanceof Error ? caught.message : 'Could not open the signed form.');
    } finally {
      setOpening(null);
    }
  }

  if (hidden || (rows && rows.length === 0 && !error)) return null;

  return (
    <Card>
      <CardHeader>
        <CardTitle className="flex items-center gap-2">
          <FileSignature className="h-5 w-5 shrink-0 text-primary-700" aria-hidden="true" />
          Signed forms
        </CardTitle>
        <CardDescription>Tax forms this worker signed, with when each was signed and applied. The PDF shows a masked copy.</CardDescription>
      </CardHeader>
      <CardContent className="space-y-3">
        {error && <Alert tone="error">{error}</Alert>}
        {!rows && !error && <p className="text-sm text-neutral-600" role="status">Loading signed forms…</p>}
        {rows && rows.length > 0 && (
          <ul className="divide-y divide-neutral-200" aria-label="Signed forms">
            {rows.map((row) => {
              const status = statusLabel(row);
              const key = `${row.form}:${row.review_id}`;
              return (
                <li key={key} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-start sm:justify-between" data-testid="signed-form-row">
                  <div className="min-w-0 space-y-1">
                    <div className="flex flex-wrap items-center gap-2">
                      <span className="font-semibold text-neutral-950">{FORM_LABEL[row.form]}</span>
                      <Badge variant={status.variant} wrap>{status.text}</Badge>
                    </div>
                    <p className="text-sm text-neutral-700">{row.channel} · Signed {formatGuamDateTime(row.signed_at)}</p>
                    {row.applied_at && (
                      <p className="text-sm text-neutral-700">
                        Applied {formatGuamDateTime(row.applied_at)}{row.effective_on ? ` · effective ${formatDate(row.effective_on)}` : ''}
                      </p>
                    )}
                  </div>
                  {row.pdf && (
                    <Button type="button" size="sm" variant="outline" className="shrink-0 self-start" disabled={opening !== null}
                      aria-label={`View signed ${FORM_LABEL[row.form]} PDF`} onClick={() => { void open(row); }}>
                      {opening === key ? 'Opening…' : 'View PDF'}
                    </Button>
                  )}
                </li>
              );
            })}
          </ul>
        )}
      </CardContent>
    </Card>
  );
}
