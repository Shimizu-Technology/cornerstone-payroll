import { StagingContext } from './components/StagingContext';
import { AppErrorFallback } from './components/AppErrorFallback';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App.tsx';
import { supportToken } from './support/grant';
import { practicePass } from './support/practice';
import { isAssistedW4Path } from './lib/analytics';
import { isPublicFormLinkPath, isPublicWebsitePath } from './lib/public-routes';
import { ErrorBoundary } from './components/ErrorBoundary';
import { initSentry } from './lib/sentry';
import { clientSubdomainHost } from './lib/tenant-subdomain';
import { taxPortalHost } from './lib/tax-portal-host';
import { TenantComingSoon } from './pages/tenant/TenantComingSoon';
import './index.css';

initSentry();

const tenantHost = clientSubdomainHost(window.location, import.meta.env.DEV);
const assistedW4Route = isAssistedW4Path(window.location.pathname);
// A client's public website never installs the staff app's service worker.
const publicWebsiteRoute = isPublicWebsitePath(window.location.pathname);
// A contractor's W-9 link page installs nothing: the contractor has no account here.
const publicFormLinkRoute = isPublicFormLinkPath(window.location.pathname);
// A Tax Client Portal host keeps no offline cache of taxpayer pages.
const portalHost = taxPortalHost(window.location, import.meta.env.DEV);

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <ErrorBoundary fallback={({ error }) => <AppErrorFallback error={error} />}>
      <StagingContext />
      {tenantHost ? <TenantComingSoon host={tenantHost} /> : <App />}
    </ErrorBoundary>
  </StrictMode>
);

if (!tenantHost && !portalHost && !supportToken && !practicePass && !assistedW4Route && !publicWebsiteRoute && !publicFormLinkRoute && 'serviceWorker' in navigator && !import.meta.env.DEV) {
  window.addEventListener('load', () => {
    navigator.serviceWorker
      .register('/sw.js')
      .catch((err) => console.warn('SW registration failed:', err));
  });
}
