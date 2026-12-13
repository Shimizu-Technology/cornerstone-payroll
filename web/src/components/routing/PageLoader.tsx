/* eslint-disable react-refresh/only-export-components -- lazyPage builds route components */
import { lazy, Suspense, type ComponentProps, type ComponentType, type ReactElement } from 'react';
import { PageSkeleton, Skeleton } from '@/components/ui/skeleton';

export function PageLoader(): ReactElement {
  return <PageSkeleton label="Loading workspace" />;
}

/** The signed-in frame while sign-in is checked: the sidebar column from `lg` and the page shell. */
export function AppShellLoader(): ReactElement {
  return (
    <div className="flex min-h-screen bg-neutral-50">
      <div aria-hidden="true" className="hidden w-72 shrink-0 space-y-4 border-r border-neutral-200 bg-white p-4 lg:block">
        <Skeleton className="h-10 w-40" />
        <Skeleton className="h-10 w-full" />
        {Array.from({ length: 7 }, (_, row) => <Skeleton key={row} className="h-5 w-3/4" />)}
      </div>
      <div className="min-w-0 flex-1"><PageLoader /></div>
    </div>
  );
}

/**
 * `lazy()` for a route page, with the page's own Suspense boundary. A route
 * change runs in a transition, which keeps an already-shown boundary on screen
 * until the new page's code arrives, so a shared boundary would leave the old
 * page up with no sign the click worked. A boundary per page is new on each
 * route change, so the page shell shows at once inside the app frame.
 */
// eslint-disable-next-line @typescript-eslint/no-explicit-any -- matches React's own lazy() signature
export function lazyPage<T extends ComponentType<any>>(load: () => Promise<{ default: T }>): ComponentType<ComponentProps<T>> {
  const Page = lazy(load);
  function LazyPage(props: ComponentProps<T>): ReactElement {
    return <Suspense fallback={<PageLoader />}><Page {...props} /></Suspense>;
  }
  return LazyPage;
}
