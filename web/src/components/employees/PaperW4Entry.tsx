import { FileText } from 'lucide-react';
import { Link } from 'react-router';
import { useFirmName } from '@/hooks/useFirmName';
import { paperW4EntryPath } from '@/lib/routes';

interface PaperW4EntryProps {
  companyId: number;
  employeeId: number;
  employeeName?: string;
  /** Whoever is looking can type a paper W-4 in: a writer, digital W-4s on, not a contractor. */
  canEnter: boolean;
  /** Where a client who can't type it in uploads a photo or scan instead. */
  uploadHref?: string;
  returnTo?: string;
  /** "row" is the smaller link used on each line of the W-4 list. */
  variant?: 'header' | 'row';
}

/**
 * "They gave me a paper W-4": the one way in to the existing paper W-4 entry
 * (Edit employee, W-4 card, entry already started). People who can't type it in
 * but can upload are told to send a photo or scan instead. Everyone else sees nothing.
 */
export function PaperW4Entry({ companyId, employeeId, employeeName, canEnter, uploadHref, returnTo, variant = 'header' }: PaperW4EntryProps) {
  const firm = useFirmName();
  const label = employeeName ? `They gave me a paper W-4 for ${employeeName}` : undefined;

  if (canEnter) {
    const className = variant === 'row'
      ? 'inline-flex min-h-11 items-center gap-1.5 font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-900'
      : 'inline-flex min-h-11 items-center gap-2 rounded-full border border-neutral-300 bg-white px-4 text-sm font-semibold text-neutral-700 transition hover:border-primary-300 hover:text-primary-800';
    return (
      <Link className={className} to={paperW4EntryPath(companyId, employeeId, { returnTo })} aria-label={label} data-testid="paper-w4-entry">
        <FileText className="h-4 w-4 shrink-0" aria-hidden="true" />
        They gave me a paper W-4
      </Link>
    );
  }

  if (!uploadHref) return null;

  return (
    <p className={variant === 'row' ? 'text-xs leading-5 text-neutral-600' : 'w-full text-sm leading-6 text-neutral-600 sm:w-auto sm:max-w-xs'} data-testid="paper-w4-upload-hint">
      Got a paper W-4? Take a photo or scan it and upload it; {firm} enters it.{' '}
      <Link className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-2 hover:text-primary-900" to={uploadHref}
        aria-label={employeeName ? `Upload a photo or scan of ${employeeName}’s paper W-4` : undefined}>
        Upload it
      </Link>
    </p>
  );
}
