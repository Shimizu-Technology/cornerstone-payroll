import type { ReactElement } from 'react';
import { ListRowsSkeleton, LoadingRegion, Skeleton } from '@/components/ui/skeleton';

interface WorkspaceLoaderProps {
  label: string;
  minHeightClassName?: string;
}

/** A section while it loads: a heading bar and list rows in the space the section will take. */
export function WorkspaceLoader({ label, minHeightClassName = 'min-h-[420px]' }: WorkspaceLoaderProps): ReactElement {
  return (
    <LoadingRegion label={label} className={`${minHeightClassName} px-4 py-6 sm:px-6`}>
      <Skeleton className="h-6 w-48 max-w-full" />
      <ListRowsSkeleton rows={4} className="mt-2" />
    </LoadingRegion>
  );
}
