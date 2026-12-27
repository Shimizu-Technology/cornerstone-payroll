import { Eye } from 'lucide-react';
import { useCompany } from '@/contexts/CompanyContext';

/**
 * Shown where a Client viewer would otherwise see a button that changes
 * something. The banner at the top of every page already says their login
 * can only look, so this says who can do it instead of repeating that.
 */
export function ViewOnlyNotice({ className = '', message, does = 'can do this' }: { className?: string; message?: string; does?: string }) {
  const { activeCompany } = useCompany();
  return (
    <p role="note" className={`flex items-start gap-2 text-sm text-neutral-700 ${className}`}>
      <Eye className="mt-0.5 h-4 w-4 shrink-0 text-neutral-500" aria-hidden="true" />
      <span>{message ?? `A manager at ${activeCompany?.name || 'your company'} ${does}.`}</span>
    </p>
  );
}
