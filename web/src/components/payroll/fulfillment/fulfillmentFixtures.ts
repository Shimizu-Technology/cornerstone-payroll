import type { FulfillmentProofDocument, FulfillmentStep, FulfillmentView } from '@/services/fulfillmentSteps';

// Synthetic test data only: no real clients or staff. Shapes match
// FulfillmentSteps::Presenter's JSON.
export function proofDocument(overrides: Partial<FulfillmentProofDocument> = {}): FulfillmentProofDocument {
  const id = overrides.id ?? 5;
  return {
    id,
    title: 'Treasurer receipt',
    file_name: 'receipt.pdf',
    archived: false,
    scan_status: 'clean',
    available: true,
    download_path: `/admin/pay_periods/41/fulfillment_steps/2/proof_documents/${id}`,
    ...overrides,
  };
}

export function step(overrides: Partial<FulfillmentStep> & Pick<FulfillmentStep, 'id' | 'step_key' | 'label' | 'position'>): FulfillmentStep {
  return {
    status: 'not_started',
    assigned_to: null,
    due_on: '2026-12-04',
    overdue: false,
    calendar_warning: null,
    proof_required: false,
    proof_note: null,
    proof_document: null,
    blocker_reason: null,
    started_at: null,
    completed_at: null,
    completed_by: null,
    lock_version: 0,
    editable: true,
    prerequisite: null,
    reopen_blocked_by: null,
    events: [{ id: overrides.id * 10, event_type: 'generated', from_status: null, to_status: 'not_started', note: null, occurred_at: '2026-12-04T01:00:00Z', actor: null, document: null }],
    ...overrides,
  };
}

export function fulfillmentView(overrides: Partial<FulfillmentView> = {}): FulfillmentView {
  return {
    pay_period_id: 41,
    company_id: 7,
    firm_ops_enabled: true,
    editable: true,
    can_initialize: false,
    run: { status: 'committed', voided: false, start_date: '2026-11-15', end_date: '2026-11-28', pay_date: '2026-12-04', committed_at: '2026-12-03T02:00:00Z' },
    progress: { done: 3, applicable: 5, label: '3 of 5', complete: false, open_step_count: 2, open_item_count: 0 },
    steps: [
      step({ id: 1, step_key: 'prep_tax_checks', label: 'Prepare FIT/GRT checks', position: 1, status: 'done', completed_at: '2026-12-04T02:00:00Z', completed_by: { id: 3, name: 'Sample Preparer' }, reopen_blocked_by: null }),
      step({ id: 2, step_key: 'drop_tax_checks', label: 'Drop FIT/GRT checks (Treasurer of Guam)', position: 2, proof_required: true, due_on: '2026-12-07',
        prerequisite: { step_key: 'prep_tax_checks', label: 'Prepare FIT/GRT checks', satisfied: true }, calendar_warning: 'Guam holidays for 2028 are not loaded yet.' }),
      step({ id: 3, step_key: 'prep_payroll_checks', label: 'Prepare payroll checks', position: 3, status: 'done', reopen_blocked_by: 'Deliver payroll checks to client' }),
      step({ id: 4, step_key: 'deliver_payroll_checks', label: 'Deliver payroll checks to client', position: 4, status: 'in_progress', proof_required: true,
        prerequisite: { step_key: 'prep_payroll_checks', label: 'Prepare payroll checks', satisfied: true }, assigned_to: { id: 9, name: null } }),
    ],
    custom_items: [
      { id: 51, item_key: 'federal_deposit', label: 'Federal deposit', category: 'tax_remittance', status: 'pending', assignee: null, due_on: null,
        proof_required: false, proof_notes: null, completed_at: null, completed_by_id: null, completed_by_name: null, auto_check_signal: 'eftps_recorded', editable: true,
        signal_status: 'met', signal_hint: 'An EFTPS payment to the United States Treasury is recorded for this pay run.' },
      { id: 52, item_key: 'guam_withholding', label: 'Guam withholding', category: 'tax_remittance', status: 'pending', assignee: null, due_on: null,
        proof_required: false, proof_notes: null, completed_at: null, completed_by_id: null, completed_by_name: null, auto_check_signal: 'guam_withholding_recorded', editable: true,
        signal_status: 'not_met', signal_hint: 'No Guam income tax withholding payment is recorded for this pay run yet.' },
    ],
    custom_items_editable: true,
    live_signals: {
      tax_checks: { count: 2, printed_count: 1, paid_count: 0, items: [], link: '/companies/7/pay-runs/41/checks' },
      form_500: { status: 'prepared', payment_date: null, receipt_attached: false, link: '/pay-periods/41/form-500' },
      payroll_checks: { paper_count: 3, printed_count: 3, delivered_count: 1, wage_delivery_attested_on: null, print_runs: [], link: '/companies/7/pay-runs/41/checks' },
      auto_checks: [
        { signal: 'eftps_recorded', label: 'EFTPS payment', signal_status: 'met', signal_hint: 'An EFTPS payment to the United States Treasury is recorded for this pay run.' },
        { signal: 'guam_withholding_recorded', label: 'Guam income tax withholding payment', signal_status: 'not_met', signal_hint: 'No Guam income tax withholding payment is recorded for this pay run yet.' },
      ],
    },
    eligible_assignees: [{ id: 3, name: 'Sample Preparer' }, { id: 4, name: 'Example Reviewer' }],
    ...overrides,
  };
}
