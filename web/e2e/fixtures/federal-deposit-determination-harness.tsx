import { createRoot } from 'react-dom/client';
import { createMemoryRouter, Link, RouterProvider, useSearchParams } from 'react-router';
import { PdfPreviewProvider } from '@/components/documents/PdfPreview';
import { AuthProvider } from '@/contexts/AuthContext';
import { CompanyProvider } from '@/contexts/CompanyContext';
import { QuarterlyCompliancePacketPanel } from '@/pages/Reports';

export function mountFederalDepositDeterminationHarness() {
  const container = document.createElement('div');
  Object.assign(container.style, { position: 'fixed', inset: 0, zIndex: 200, overflow: 'auto', background: 'white', padding: '16px' });
  document.body.appendChild(container);
  const router = createMemoryRouter([{
    path: '/reports',
    Component: function ReportRoute() {
      const [params] = useSearchParams();
      if (!params.get('report')) return <h1>Report list</h1>;

      return (
        <AuthProvider>
          <CompanyProvider>
            <PdfPreviewProvider>
              <Link to="/reports">Back to reports</Link>
              <QuarterlyCompliancePacketPanel />
            </PdfPreviewProvider>
          </CompanyProvider>
        </AuthProvider>
      );
    },
  }], {
    initialEntries: ['/reports?report=quarterly-compliance-packet&year=2026&quarter=4'],
  });
  createRoot(container).render(<RouterProvider router={router} />);
}
