import { useId } from 'react';
import { formatGuamDateTimeShort } from '@/lib/utils';
import { historyAction, historyTime } from '@/components/checks/print-history-text';
import type { CheckNumberReleaseReview } from '@/types';

export const CHECK_NUMBER_RELEASE_CONFIRMATION = 'This check was never printed or handed out';
export const CHECK_NUMBER_RELEASE_FILE_WARNING = 'Throw away any old saved files before reusing a number. Choose “Printed, or not sure” if a sheet was printed, even if it was destroyed.';

interface Props {
  number: string;
  review: CheckNumberReleaseReview;
  confirmed: boolean;
  onChange: (confirmed: boolean) => void;
  disabled?: boolean;
}

export function CheckNumberReleaseOptions({ number, review, confirmed, onChange, disabled }: Props) {
  const group = useId();
  if ('unavailable_reason' in review) return <p className="mt-2 text-sm text-slate-600">This check keeps its number: {review.unavailable_reason}.</p>;

  return (
    <fieldset disabled={disabled} className="mt-2 space-y-2 rounded-md border border-slate-200 px-3 pb-3 text-sm">
      <legend className="px-1 font-medium">Reuse check number #{number}?</legend>
      {review.saved_files.length > 0 && (
        <ul className="list-disc space-y-1 pl-4">
          {review.saved_files.map(file => <li key={file.id}>Check file saved {formatGuamDateTimeShort(file.at)}</li>)}
        </ul>
      )}
      {review.print_history.length > 0 ? (
        <ul aria-label="Recorded check file activity" tabIndex={0} className="max-h-40 list-disc space-y-1 overflow-y-auto pl-4">
          {review.print_history.map(entry => <li key={entry.id}>{historyAction(entry)} by {entry.who} · <time dateTime={entry.at}>{historyTime(entry.at)}</time></li>)}
        </ul>
      ) : <p>There’s no print history for this check. This doesn’t prove it wasn’t printed.</p>}
      <p>Older print activity may be missing.</p>
      <label className="flex min-h-11 items-center gap-2">
        <input type="radio" name={group} checked={!confirmed} onChange={() => onChange(false)} />
        Printed, or not sure
      </label>
      <label className="flex min-h-11 items-center gap-2">
        <input type="radio" name={group} checked={confirmed} onChange={() => onChange(true)} />
        Never printed or handed out
      </label>
      {confirmed && <p className="font-medium">You confirm: “{CHECK_NUMBER_RELEASE_CONFIRMATION}”.</p>}
    </fieldset>
  );
}
