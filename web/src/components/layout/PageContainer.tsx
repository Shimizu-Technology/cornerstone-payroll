import type { ReactElement, ReactNode } from 'react';
import { cn } from '@/lib/utils';

interface PageContainerProps {
  children: ReactNode;
  className?: string;
}

/**
 * Standard horizontal and vertical gutter for staff pages rendered inside
 * `Layout`'s zero-padded `<main>` (or for the content body below `<Header />`).
 */
export function PageContainer({ children, className }: PageContainerProps): ReactElement {
  return (
    <div className={cn('min-w-0 p-4 sm:p-6 lg:p-8', className)}>
      {children}
    </div>
  );
}
