import { createRoot } from 'react-dom/client';
import { FederalDepositDeterminationEditor } from '@/components/reports/FederalDepositDeterminationEditor';

export function mountFederalDepositDeterminationHarness() {
  const container = document.createElement('div');
  Object.assign(container.style, { position: 'fixed', inset: 0, zIndex: 200, overflow: 'auto', background: 'white', padding: '16px' });
  document.body.appendChild(container);
  createRoot(container).render(<FederalDepositDeterminationEditor year={2026} companyId={103} onSaved={() => {}} />);
}
