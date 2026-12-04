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
  stopAnalyticsForAssistedW4,
  type AnalyticsSurface,
} from '@/lib/analytics';

interface PostHogPageViewProps {
  surface?: AnalyticsSurface;
}

export function PostHogPageView({ surface = currentSurface() }: PostHogPageViewProps): null {
  const location = useLocation();
  const ph = usePostHog();
  const isAssisted = isAssistedW4Path(location.pathname);

  if (isAssisted) {
    stopAnalyticsForAssistedW4();
  }

  useEffect(() => {
    if (isAssisted) {
      stopAnalyticsForAssistedW4();
      return;
    }
    if (ph && isPostHogEnabled) {
      capturePageView(ph, location.pathname, surface);
    }
  }, [isAssisted, location.pathname, ph, surface]);

  return null;
}

interface PostHogProviderProps {
  children: ReactNode;
  surface?: AnalyticsSurface;
}

export function PostHogProvider({ children, surface = currentSurface() }: PostHogProviderProps): ReactElement {
  const pathname = typeof window !== 'undefined' ? window.location?.pathname ?? '' : '';
  if (isAssistedW4Path(pathname)) {
    stopAnalyticsForAssistedW4();
    return <>{children}</>;
  }
  if (!isPostHogEnabled) {
    if (import.meta.env.DEV) {
      console.info('PostHog not configured — analytics disabled');
    }
    return <>{children}</>;
  }

  initAnalytics({ surface, pathname });

  return <PHProvider client={posthog}>{children}</PHProvider>;
}

export { usePostHog, isPostHogEnabled };
