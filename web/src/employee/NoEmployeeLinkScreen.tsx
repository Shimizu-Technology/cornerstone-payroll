import { useEffect, useState, type ReactElement } from 'react';
import { Navigate } from 'react-router';
import { useEmployeeSession } from './contexts';
import { BootScreen, UnavailableScreen } from './StateScreens';
import type { WorkspaceDestinations } from './time-only-contracts';
import { TIME_ONLY_PATH } from './time-only';

interface NoEmployeeLinkScreenProps {
  onRetry: () => void;
  onSignOut: () => void;
  /** What a login with no time entry sees; it gets the staff console link, if any. */
  fallback?: (staffConsoleUrl: string | null) => ReactElement;
}

/**
 * The login has no employee link it can open here. A time-only contributor
 * goes to time entry, and a staff login is offered its console. Anyone else,
 * or a failed lookup, sees the fallback (the usual unavailable screen).
 */
export function NoEmployeeLinkScreen({ onRetry, onSignOut, fallback }: NoEmployeeLinkScreenProps): ReactElement {
  const { api } = useEmployeeSession();
  const [destinations, setDestinations] = useState<WorkspaceDestinations | 'loading' | 'failed'>('loading');

  useEffect(() => {
    const controller = new AbortController();
    api.workspaces(controller.signal).then((value) => {
      if (!controller.signal.aborted) setDestinations(value);
    }, () => {
      if (!controller.signal.aborted) setDestinations('failed');
    });
    return () => controller.abort();
  }, [api]);

  if (destinations === 'loading') return <BootScreen />;
  if (destinations !== 'failed' && destinations.timeOnlyGrants.length > 0) return <Navigate to={TIME_ONLY_PATH} replace />;
  const staffConsoleUrl = destinations === 'failed' ? null : destinations.staffConsoleUrl;
  if (fallback) return fallback(staffConsoleUrl);
  return <UnavailableScreen onRetry={onRetry} onSignOut={onSignOut} staffConsoleUrl={staffConsoleUrl} />;
}
