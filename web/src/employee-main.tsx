import { StagingContext } from './components/StagingContext';
import { AppErrorFallback } from './components/AppErrorFallback';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { PostHogProvider } from './providers/PostHogProvider';
import { captureInitialInviteToken } from './employee/signupState';
import { initSentry, Sentry } from './lib/sentry';
import { captureInitialStatementLinkToken, STATEMENT_LINK_PATH } from './employee/statementLinkToken';
import { supportToken } from './support/grant';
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
createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <Sentry.ErrorBoundary fallback={<AppErrorFallback />}>
      <StagingContext />
      {supportToken ? <App /> : (
        <PostHogProvider surface="employee">
          <App />
        </PostHogProvider>
      )}
    </Sentry.ErrorBoundary>
  </StrictMode>
);
