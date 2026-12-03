import { StagingContext } from './components/StagingContext'
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App.tsx';
import { supportToken } from './support/grant';
import { isAssistedW4Path } from './lib/analytics';
import { clientSubdomainHost } from './lib/tenant-subdomain';
import { TenantComingSoon } from './pages/tenant/TenantComingSoon';
import './index.css';

const tenantHost = clientSubdomainHost(window.location, import.meta.env.DEV);
const assistedW4Route = isAssistedW4Path(window.location.pathname);

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <StagingContext />
    {tenantHost ? <TenantComingSoon host={tenantHost} /> : <App />}
  </StrictMode>
);

if (!tenantHost && !supportToken && !assistedW4Route && 'serviceWorker' in navigator && !import.meta.env.DEV) {
  window.addEventListener('load', () => {
    navigator.serviceWorker
      .register('/sw.js')
      .catch((err) => console.warn('SW registration failed:', err));
  });
}
