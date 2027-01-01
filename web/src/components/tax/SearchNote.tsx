import type { ReactElement } from 'react';
import { NO_TAX_NUMBERS } from '@/hooks/useTaxFind';
import { cn } from '@/lib/utils';

/** Under a list's search box: why a tax number wasn't searched for. Always on the page, so a screen reader hears it. */
export function SearchNote({ show, className }: { show: boolean; className?: string }): ReactElement {
  return <p role="status" className={show ? cn('text-sm text-neutral-700', className) : 'sr-only'}>{show && NO_TAX_NUMBERS}</p>;
}
