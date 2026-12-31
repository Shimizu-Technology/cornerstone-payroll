import { useState, type ReactElement } from 'react';
import { Download } from 'lucide-react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Button } from '@/components/ui/button';
import { blankSheetFileName, sheetName, templateFormatsForSlot } from '@/lib/importSources';
import { clientPayrollSubmissionsApi } from '@/services/payrollSubmissions';
import type { PayrollIntakeFileSlot } from '@/services/api';

/**
 * A blank copy of the sheet this file slot takes, under the slot's own name:
 * beside the slot on the form, and on the page once files are sent. Nothing
 * for a slot that has no sheet of its own.
 */
export function BlankSheetLinks({ slot, periodRef, payday, excelOnly }: {
  slot: PayrollIntakeFileSlot; periodRef: string; payday?: string | null;
  /** The slot takes only the Excel copy back. */
  excelOnly?: boolean;
}): ReactElement | null {
  const { notify } = useFeedback();
  const [downloading, setDownloading] = useState<'xlsx' | 'csv' | null>(null);
  const formats = templateFormatsForSlot(slot).filter(format => !excelOnly || format === 'xlsx');
  if (!formats.length) return null;
  const name = sheetName(slot).replace(/^[A-Z](?=[a-z])/, letter => letter.toLowerCase());
  const download = async (format: 'xlsx' | 'csv'): Promise<void> => {
    setDownloading(format);
    try {
      const file = await clientPayrollSubmissionsApi.downloadTemplate(periodRef, format);
      const url = URL.createObjectURL(file.blob);
      const anchor = window.document.createElement('a');
      anchor.href = url;
      anchor.download = blankSheetFileName(slot, payday, format);
      window.document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      URL.revokeObjectURL(url);
    } catch (err) {
      notify({ tone: 'error', message: err instanceof Error ? err.message : `The blank ${name} did not download. Try again.` });
    } finally { setDownloading(null); }
  };
  // A sheet for hours says so itself; one without them is where people look for a place to type them.
  const hoursHere = !slot.provides?.some(field => field.endsWith('_hours'));
  return <div className="flex flex-wrap items-center gap-x-4 gap-y-2 py-1">
    {formats.map(format => <Button key={format} type="button" size="sm" variant="outline" wrap className="text-left" disabled={downloading !== null} loading={downloading === format} loadingLabel="Downloading…" onClick={() => void download(format)}>
      <Download className="mr-1.5 h-4 w-4 shrink-0" aria-hidden="true" />Download a blank {name}{formats.length > 1 ? ` (${format === 'xlsx' ? '.xlsx' : 'CSV'})` : ''}
    </Button>)}
    {hoursHere && <p className="text-sm text-neutral-600">Hours, vacation and raises go on this page, not in the sheet.</p>}
  </div>;
}
