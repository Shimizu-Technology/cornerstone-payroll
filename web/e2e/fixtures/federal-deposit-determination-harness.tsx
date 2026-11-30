import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router';
import { PdfPreviewProvider } from '@/components/documents/PdfPreview';
import { AuthProvider } from '@/contexts/AuthContext';
import { CompanyProvider } from '@/contexts/CompanyContext';
import { QuarterlyCompliancePacketPanel } from '@/pages/Reports';

export function mountFederalDepositDeterminationHarness() {
  const container = document.createElement('div');
  Object.assign(container.style, { position: 'fixed', inset: 0, zIndex: 200, overflow: 'auto', background: 'white', padding: '16px' });
  document.body.appendChild(container);
  createRoot(container).render(
    <MemoryRouter initialEntries={['/reports?report=quarterly-compliance-packet&year=2026&quarter=4']}>
      <AuthProvider>
        <CompanyProvider>
          <PdfPreviewProvider>
            <QuarterlyCompliancePacketPanel />
          </PdfPreviewProvider>
        </CompanyProvider>
      </AuthProvider>
    </MemoryRouter>,
  );
}
