import { StrictMode } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { MemoryRouter } from 'react-router';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { UnifiedCheckPrintDialog } from '@/components/checks/UnifiedCheckPrintDialog';

// Print checks for the first time, with no printer set up yet, against
// made-up records. window.__printerSetupCalls lists the writes sent. Nothing
// here is a real person, company or bank.

let root: Root | null = null;

declare global {
  interface Window {
    __printerSetupCalls?: Array<{ method: string; url: string; body: unknown }>;
    __finishPrinterSetup?: () => void;
  }
}

const item = { source_type: 'payroll_item', kind: 'employee', kind_label: 'Employee check', status: 'unprinted', print_count: 0,
  printed_at: null, prepared_at: null, eligible: true, disabled_reason: null };
const items = [
  { ...item, key: 'payroll_item:41', source_id: 41, check_number: '8101', payee: 'Avery Sample', amount: 960.25 },
  { ...item, key: 'payroll_item:42', source_id: 42, check_number: '8102', payee: 'Blake Example', amount: 812.4 },
  { ...item, key: 'payroll_item:43', source_id: 43, check_number: '8103', payee: 'Casey Demo', amount: 640 },
];

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
}

function installFetch(changeDuringSetup: boolean): void {
  const calls: NonNullable<Window['__printerSetupCalls']> = [];
  window.__printerSetupCalls = calls;
  let profile: Record<string, unknown> | null = null;
  let selected = false;
  window.fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
    const method = (init?.method || 'GET').toUpperCase();
    const body = init?.body ? JSON.parse(String(init.body)) : null;
    if (method !== 'GET') calls.push({ method, url, body });
    if (url.includes('/check_print_queue')) {
      const currentItems = selected && changeDuringSetup ? items.map(item => item.source_id === 42 ? { ...item, amount: 820 } : item) : items;
      return json({ items: currentItems, meta: { total: 3, eligible: 3, unprinted: 3, prepared: 0, printed: 0, voided: 0, check_stock_type: 'bottom_check',
        next_check_number: 8104, slot_count: 1,
        printer_profile: selected && profile ? { id: profile.id, name: profile.name, check_stock_type: 'bottom_check', lock_version: 0, updated_at: '2026-12-28T00:00:00Z' } : null } });
    }
    if (url.includes('/check_print_runs')) return json({ check_print_runs: [] });
    if (url.includes('/check_print_generations/active')) return json({ check_print_generation: null });
    if (url.includes('/check_print_generations') && method === 'POST') return json({ check_print_generation: {
      id: 1, phase: 'queued', status: 'queued', created_at: new Date().toISOString(), selected_count: 1,
    } });
    if (url.includes('/printer_profile_selections/')) { selected = true; return json({ selection: { id: 1 } }); }
    if (url.includes('/printer_profiles') && method === 'POST') {
      if (changeDuringSetup) await new Promise<void>(resolve => { window.__finishPrinterSetup = resolve; });
      profile = { id: 61, organization_id: 2, description: null, notes: null, is_default: false, created_by_id: 1, created_by_name: 'Payroll Staff',
        updated_by_id: 1, updated_by_name: 'Payroll Staff', selection_count: 0, selected_for_current_user: false, owned_by_current_user: true,
        can_edit: true, can_update_calibration: true, can_archive: true, calibration_locked: false, source_profile_id: null, revision_number: 1,
        lock_version: 0, created_at: '2026-12-28T00:00:00Z', updated_at: '2026-12-28T00:00:00Z', ...body.printer_profile };
      return json({ printer_profile: profile }, 201);
    }
    if (url.includes('/printer_profiles')) return json({ printer_profiles: profile ? [profile] : [], selections: [], active_printer_profile_id: selected && profile ? profile.id : null });
    return json({ error: `No harness answer for ${url}` }, 404);
  };
}

export function mountPrinterSetupHarness(changeDuringSetup = false): void {
  installFetch(changeDuringSetup);
  const app = document.getElementById('root');
  if (app) app.style.display = 'none';
  let container = document.querySelector<HTMLDivElement>('[data-testid="printer-setup-harness-root"]');
  if (!container) {
    container = document.createElement('div');
    container.dataset.testid = 'printer-setup-harness-root';
    document.body.appendChild(container);
  }
  root ||= createRoot(container);
  root.render(
    <StrictMode><MemoryRouter initialEntries={['/companies/7/pay-runs/8/checks']}>
      <FeedbackProvider>
        <UnifiedCheckPrintDialog open payPeriodId={8} onOpenChange={() => undefined} onPackageGenerated={() => undefined} />
      </FeedbackProvider>
    </MemoryRouter></StrictMode>,
  );
}
