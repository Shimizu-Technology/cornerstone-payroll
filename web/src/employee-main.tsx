import { StagingContext } from './components/StagingContext';
import { AppErrorFallback } from './components/AppErrorFallback';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { PostHogProvider } from './providers/PostHogProvider';
import { isKioskPath, loadKioskScreen } from './employee/kioskLoader';
import { captureInitialInviteToken } from './employee/signupState';
import { captureInitialStatementLinkToken, STATEMENT_LINK_PATH } from './employee/statementLinkToken';
import { ErrorBoundary } from './components/ErrorBoundary';
import { initSentry } from './lib/sentry';
import { supportToken } from './support/grant';
import { practicePass } from './support/practice';
import App from './App';

// Strip #token= from window.location before telemetry initializes so an invite
// fragment is never captured into initial URL persistence or error reports.
captureInitialInviteToken();
// The same for an emailed pay stub link's #link= fragment (#880).
if (window.location.pathname.replace(/\/+$/, '') === STATEMENT_LINK_PATH) captureInitialStatementLinkToken();
initSentry();

// No service worker here: nothing about an employee's pay is cached on the
// device (M4-8). Analytics uses the shared privacy-scrubbed PostHog module,
// gated by VITE_PUBLIC_POSTHOG_ENABLED, and stays off in staging and support sessions.
function render(): void {
  createRoot(document.getElementById('root')!).render(
    <StrictMode>
      <ErrorBoundary fallback={({ error }) => <AppErrorFallback error={error} />}>
        <StagingContext />
        {supportToken ? <App /> : (
          <PostHogProvider surface="employee">
            <App />
          </PostHogProvider>
        )}
      </ErrorBoundary>
    </StrictMode>
  );
}

// A kiosk loads the time clock first, then renders it ready to use. A failed
// load renders anyway: the app loads it again and shows its error screen.
if (!supportToken && !practicePass && isKioskPath(window.location.pathname)) void loadKioskScreen().then(render, render);
else render();
