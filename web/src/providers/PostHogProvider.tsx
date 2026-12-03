/* eslint-disable react-refresh/only-export-components */
import { useEffect, type ReactElement, type ReactNode } from 'react';
import posthog from 'posthog-js';
import { PostHogProvider as PHProvider, usePostHog } from 'posthog-js/react';
import { useLocation } from 'react-router';
import {
  capturePageView,
  currentSurface,
  initAnalytics,
  isAssistedW4Path,
  isPostHogEnabled,
  type AnalyticsSurface,
} from '@/lib/analytics';

interface PostHogPageViewProps {
  surface?: AnalyticsSurface;
}

export function PostHogPageView({ surface = currentSurface() }: PostHogPageViewProps): null {
  const location = useLocation();
  const ph = usePostHog();

  useEffect(() => {
    if (ph && isPostHogEnabled && !isAssistedW4Path(location.pathname)) {
      capturePageView(ph, location.pathname, surface);
    }
  }, [location.pathname, ph, surface]);

  return null;
}

interface PostHogProviderProps {
  children: ReactNode;
  surface?: AnalyticsSurface;
}

export function PostHogProvider({ children, surface = currentSurface() }: PostHogProviderProps): ReactElement {
  const pathname = typeof window !== 'undefined' ? window.location?.pathname ?? '' : '';
  if (!isPostHogEnabled || isAssistedW4Path(pathname)) {
    if (import.meta.env.DEV && !isPostHogEnabled) {
      console.info('PostHog not configured — analytics disabled');
    }
    return <>{children}</>;
  }

  initAnalytics({ surface, pathname });

  return <PHProvider client={posthog}>{children}</PHProvider>;
}

export { usePostHog, isPostHogEnabled };
