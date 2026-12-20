import { useId, type ReactElement } from 'react';
import { clientSharing } from '@/lib/client-document-sharing';
import { cn } from '@/lib/utils';

export function ClientVisibilityField({ label, category, sensitiveVisible, checked, onChange, className }: {
  label: string;
  category: string;
  sensitiveVisible?: boolean;
  checked: boolean;
  onChange: (checked: boolean) => void;
  className?: string;
}): ReactElement {
  const id = useId();
  const { canShare, reason } = clientSharing(category, sensitiveVisible);
  return (
    <div className={cn('min-w-0 self-start', className)}>
      <label className={cn('flex min-h-11 items-center gap-2 rounded-xl border border-neutral-200 px-3 py-2 text-sm',
        canShare ? 'bg-white text-neutral-700' : 'bg-neutral-50 text-neutral-500')}>
        <input
          type="checkbox"
          checked={canShare && checked}
          disabled={!canShare}
          aria-describedby={reason ? id : undefined}
          onChange={(event) => onChange(event.target.checked)}
          className="h-4 w-4 rounded border-neutral-300 text-primary-600 focus:ring-primary-500"
        />
        {label}
      </label>
      {reason && <p id={id} className="mt-1.5 text-xs leading-5 text-neutral-600">{reason}</p>}
    </div>
  );
}
