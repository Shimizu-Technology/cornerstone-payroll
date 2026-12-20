// Mounts the shared button primitives on a page the Vite dev server already serves, so the E2E
// specs measure them with the app's real CSS (Tailwind for the staff app, employee.css for the
// employee app). Loaded in the browser with `import('/e2e/helpers/shared-buttons-harness.tsx')`.
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router';
import { ActionGroup, Button, ButtonLink } from '../../src/components/ui/button';
import { EmpButton, EmpButtonLink } from '../../src/employee/ui';

function host(): HTMLElement {
  const el = document.createElement('div');
  el.id = 'shared-buttons-harness';
  el.setAttribute('style', 'position:fixed;inset:0;z-index:2147483647;overflow:auto;background:#fff;padding:16px;');
  document.body.appendChild(el);
  return el;
}

export function mountAdminButtons(): void {
  createRoot(host()).render(
    <MemoryRouter>
      <div style={{ maxWidth: 358 }} className="space-y-4">
        <ActionGroup aria-label="Row actions" size="sm">
          <Button variant="success">Approve</Button>
          {/* The group's size wins, so this lg button still matches its neighbours. */}
          <Button variant="outline" size="lg">Review</Button>
          <ButtonLink to="/history" variant="ghost">History</ButtonLink>
        </ActionGroup>
        <ActionGroup aria-label="Equal actions" equal>
          <Button variant="warning">Review</Button>
          <Button variant="secondary" wrap>Send back for a fix with a note</Button>
        </ActionGroup>
      </div>
    </MemoryRouter>,
  );
}

export function mountEmployeeButtons(): void {
  createRoot(host()).render(
    <MemoryRouter>
      <div className="employee-app" style={{ maxWidth: 358, display: 'grid', gap: 12 }}>
        <EmpButton>Clock in</EmpButton>
        <EmpButton variant="secondary" size="sm">Try again</EmpButton>
        <EmpButton variant="secondary" className="emp-btn-small">Older small button</EmpButton>
        <EmpButtonLink to="/pay" variant="secondary" size="sm">View pay stubs</EmpButtonLink>
        <div data-testid="long-label-row" style={{ display: 'flex', flexWrap: 'wrap', gap: 8 }}>
          <EmpButton variant="secondary">View withholding and W-4 copies for every job you have held</EmpButton>
        </div>
        <EmpButton variant="secondary" detail className="emp-btn-small">
          <span>
            <span style={{ display: 'block' }}>Short break · paid</span>
            <span style={{ display: 'block', fontWeight: 500 }}>10 minutes on the clock</span>
          </span>
        </EmpButton>
        <EmpButton variant="secondary" detail block>
          <span>
            <span style={{ display: 'block' }}>Lunch · unpaid</span>
            <span style={{ display: 'block', fontWeight: 500 }}>30 minutes, off the clock, back when you tap End</span>
          </span>
        </EmpButton>
      </div>
    </MemoryRouter>,
  );
}
