import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatForm941xMoney } from '@/lib/form-941x-money';
import type {
  Form941xCawrCertification,
  Form941xCawrComparison,
  Form941xCawrW2Status,
  Form941xDetail,
  Form941xDiscrepancySnapshot,
  Form941xPart2Certifications,
  Form941xProcessType,
  Form941xW2cBatchOption,
} from '@/services/form-941x';

const CAWR_STATUS_OPTIONS: Array<{ value: Exclude<Form941xCawrW2Status, 'w2c_linked'>; label: string }> = [
  { value: 'w2_not_yet_filed', label: 'Forms W-2 not yet filed for this tax year' },
  { value: 'w2_already_accurate', label: 'Already-filed Forms W-2 accurately reported wages and taxes' },
  { value: 'w2c_filed_outside_app', label: 'Forms W-2c filed or prepared outside this app' },
  { value: 'w2c_pending_preparation', label: 'Forms W-2c required and pending preparation' },
];

const CAWR_STATUS_LABELS: Record<Form941xCawrW2Status, string> = {
  w2_not_yet_filed: 'Forms W-2 not yet filed for this tax year',
  w2_already_accurate: 'Already-filed Forms W-2 accurately reported wages and taxes',
  w2c_filed_outside_app: 'Forms W-2c filed or prepared outside this app',
  w2c_pending_preparation: 'Forms W-2c required and pending preparation',
  w2c_linked: 'Linked to W-2c correction batch',
};

const PART2_LABELS: Record<string, string> = {
  line_4a_repaid_or_reimbursed: 'Line 4a — Repaid or reimbursed each affected employee (with prior-year written statements)',
  line_4b_employer_share_only: 'Line 4b — Overreported amounts are for the employer share only',
  line_4c_not_withheld: 'Line 4c — Overreported tax was not withheld from employee wages (administrative reporting error only)',
  line_5a_repaid_or_reimbursed: 'Line 5a — Repaid or reimbursed each affected employee (with prior-year written statements)',
  line_5b_employee_consent_obtained: 'Line 5b — Obtained written consent from each affected employee to claim refund of employee share (with prior-year written statements)',
  line_5c_employer_share_only: 'Line 5c — Overreported amounts are for the employer share only',
  line_5d_not_withheld: 'Line 5d — Overreported tax was not withheld from employee wages (administrative reporting error only)',
  near_expiration_protective_claim: 'Near-expiration protective Claim — Filed pending employee consent or repayment (Part 4 / Line 43)',
};

function snapshotsEqual(
  left: Form941xDiscrepancySnapshot | undefined,
  right: Form941xDiscrepancySnapshot | undefined,
): boolean {
  if (!left || !right) return false;
  const leftKeys = Object.keys(left).sort();
  const rightKeys = Object.keys(right).sort();
  if (leftKeys.length !== rightKeys.length) return false;
  return leftKeys.every((key, index) => {
    if (key !== rightKeys[index]) return false;
    const a = left[key];
    const b = right[key];
    return a.form_941x_delta === b.form_941x_delta && a.w2c_delta === b.w2c_delta && a.difference === b.difference;
  });
}

interface Part2EditorProps {
  processType: Form941xProcessType;
  value: Form941xPart2Certifications;
  includesEmployeeShare?: boolean;
  withinProtectiveClaimWindow?: boolean;
  onChange: (next: Form941xPart2Certifications) => void;
}

export function Part2CertificationsEditor({
  processType,
  value,
  includesEmployeeShare,
  withinProtectiveClaimWindow,
  onChange,
}: Part2EditorProps) {
  const toggle = (key: keyof Form941xPart2Certifications, checked: boolean) => {
    if (key === 'near_expiration_protective_claim' && !checked) {
      const next: Form941xPart2Certifications = { ...value, near_expiration_protective_claim: false };
      delete next.line_43_protective_claim_explanation;
      onChange(next);
      return;
    }
    onChange({ ...value, [key]: checked });
  };

  const protectiveChecked = value.near_expiration_protective_claim === true;
  const protectiveDisabled = !withinProtectiveClaimWindow && !protectiveChecked;

  return (
    <fieldset className="space-y-3 rounded-lg border border-neutral-200 p-3" data-testid="part2-certifications-editor">
      <legend className="px-1 text-sm font-semibold text-neutral-950">Part 2 — Process Certifications (Lines 4–5)</legend>

      {processType === 'underreported' && (
        <p className="text-xs text-neutral-600">
          Part 2 Lines 4–5 apply only to overreported tax corrections. Complete Part 2 Line 3 CAWR certification below.
        </p>
      )}

      {processType === 'overreported_adjustment' && (
        <div className="space-y-2.5">
          {includesEmployeeShare && (
            <p className="text-xs text-neutral-700">
              This Adjustment includes the employee tax share; certify Line 4a (repaid or reimbursed employees — employee written consent applies only to a Claim), or restrict affected lines to employer share only.
            </p>
          )}
          {(['line_4a_repaid_or_reimbursed', 'line_4b_employer_share_only', 'line_4c_not_withheld'] as const).map(key => (
            <label key={key} className="flex items-start gap-2 text-sm">
              <input
                type="checkbox"
                className="mt-0.5"
                checked={value[key] === true}
                onChange={event => toggle(key, event.target.checked)}
              />
              <span>{PART2_LABELS[key]}</span>
            </label>
          ))}
        </div>
      )}

      {processType === 'overreported_claim' && (
        <div className="space-y-2.5">
          {includesEmployeeShare && (
            <p className="text-xs text-neutral-700">
              This Claim includes the employee tax share; certify Line 5a (repaid/reimbursed), Line 5b (written employee consent), or a near-expiration protective Claim inside the 90-day window.
            </p>
          )}
          {(
            [
              'line_5a_repaid_or_reimbursed',
              'line_5b_employee_consent_obtained',
              'line_5c_employer_share_only',
              'line_5d_not_withheld',
            ] as const
          ).map(key => (
            <label key={key} className="flex items-start gap-2 text-sm">
              <input
                type="checkbox"
                className="mt-0.5"
                checked={value[key] === true}
                onChange={event => toggle(key, event.target.checked)}
              />
              <span>{PART2_LABELS[key]}</span>
            </label>
          ))}

          <div className="space-y-2 rounded-md border border-neutral-200 bg-neutral-50/70 p-3">
            <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
              <span className="font-semibold text-neutral-900">Near-Expiration Protective Claim (Part 4 / Line 43)</span>
              <Badge variant={withinProtectiveClaimWindow ? 'info' : 'outline'}>
                {withinProtectiveClaimWindow ? 'Inside 90-day near-expiration window' : 'Outside 90-day window'}
              </Badge>
            </div>
            <label className={`flex items-start gap-2 text-sm ${protectiveDisabled ? 'text-neutral-500' : ''}`}>
              <input
                type="checkbox"
                className="mt-0.5"
                checked={protectiveChecked}
                disabled={protectiveDisabled}
                onChange={event => toggle('near_expiration_protective_claim', event.target.checked)}
              />
              <span>{PART2_LABELS.near_expiration_protective_claim}</span>
            </label>
            {!withinProtectiveClaimWindow && (
              <p className="text-xs text-neutral-600">
                Available only within 90 days of the controlling refund statute expiration while the refund statute is still open.
              </p>
            )}
            {protectiveChecked && (
              <div className="space-y-1.5 pt-1">
                <Label htmlFor="line-43-protective-claim-explanation">
                  Part 4 / Line 43 protective Claim explanation (required)
                </Label>
                <Textarea
                  id="line-43-protective-claim-explanation"
                  rows={2}
                  value={value.line_43_protective_claim_explanation ?? ''}
                  onChange={event => onChange({ ...value, line_43_protective_claim_explanation: event.target.value })}
                  placeholder="Explain why employee consent or repayment is pending before refund statute expiration."
                />
              </div>
            )}
          </div>
        </div>
      )}
    </fieldset>
  );
}

interface CawrEditorProps {
  taxYear: number;
  linkedW2cBatchId: number | null;
  w2cBatches: Form941xW2cBatchOption[];
  value: Form941xCawrCertification;
  comparison?: Form941xCawrComparison | null;
  onLinkedBatchChange: (batchId: number | null) => void;
  onChange: (next: Form941xCawrCertification) => void;
}

export function CawrAndW2cEditor({
  taxYear,
  linkedW2cBatchId,
  w2cBatches,
  value,
  comparison,
  onLinkedBatchChange,
  onChange,
}: CawrEditorProps) {
  const yearBatches = w2cBatches.filter(batch => batch.tax_year === taxYear);
  const liveSnapshot = comparison && !comparison.aligned ? comparison.discrepancy_snapshot : undefined;
  const discrepancyDrifted = Boolean(
    linkedW2cBatchId
    && comparison
    && !comparison.aligned
    && value.discrepancy_explanation?.trim()
    && !snapshotsEqual(value.reviewed_discrepancy_snapshot, liveSnapshot),
  );

  const handleBatchSelect = (raw: string) => {
    const id = raw ? Number(raw) : null;
    const changed = id !== linkedW2cBatchId;
    onLinkedBatchChange(id);
    if (id) {
      const next: Form941xCawrCertification = { ...value, w2_status: 'w2c_linked', w2c_required: true };
      if (changed) {
        delete next.reviewed_discrepancy_snapshot;
        delete next.discrepancy_explanation;
      }
      onChange(next);
    } else {
      const next: Form941xCawrCertification = { ...value };
      if (next.w2_status === 'w2c_linked') next.w2_status = '';
      if (changed) {
        delete next.reviewed_discrepancy_snapshot;
        delete next.discrepancy_explanation;
      }
      onChange(next);
    }
  };

  const handleStatusChange = (status: Form941xCawrW2Status | '') => {
    let w2cRequired = value.w2c_required;
    if (status === 'w2_not_yet_filed' || status === 'w2_already_accurate') {
      w2cRequired = false;
    } else if (status === 'w2c_pending_preparation' || status === 'w2c_filed_outside_app') {
      w2cRequired = true;
    }
    onChange({ ...value, w2_status: status, w2c_required: w2cRequired });
  };

  const handleDiscrepancyExplanationChange = (text: string) => {
    const next: Form941xCawrCertification = { ...value, discrepancy_explanation: text };
    if (text.trim() && liveSnapshot && Object.keys(liveSnapshot).length > 0) {
      next.reviewed_discrepancy_snapshot = liveSnapshot;
    } else if (!text.trim()) {
      delete next.reviewed_discrepancy_snapshot;
    }
    onChange(next);
  };

  return (
    <fieldset className="space-y-3 rounded-lg border border-neutral-200 p-3" data-testid="cawr-w2c-editor">
      <legend className="px-1 text-sm font-semibold text-neutral-950">Part 2 Line 3 — CAWR Certification &amp; W-2c Linkage</legend>

      <label className="flex items-start gap-2 text-sm">
        <input
          type="checkbox"
          className="mt-0.5"
          checked={value.line_3_certified === true}
          onChange={event => onChange({ ...value, line_3_certified: event.target.checked })}
        />
        <span>
          <span className="font-medium text-neutral-900">Certify Part 2 Line 3 (Forms W-2 / W-2c filed or not required)</span>
          <span className="block text-xs text-neutral-600">
            Required for all Form 941-X filings (both wage corrections and tax-only corrections, prior-year and same-year).
          </span>
        </span>
      </label>

      <Select
        label="Linked W-2c correction batch"
        value={linkedW2cBatchId ? String(linkedW2cBatchId) : ''}
        onChange={event => handleBatchSelect(event.target.value)}
        options={[
          { value: '', label: 'None (unlinked — complete CAWR statement below)' },
          ...yearBatches.map(batch => ({
            value: String(batch.id),
            label: `${batch.display_name} (${batch.status.replace(/_/g, ' ')}, ${batch.employee_count} emp.)`,
          })),
        ]}
      />

      {linkedW2cBatchId ? (
        <div className="space-y-2.5 rounded-md border border-neutral-200 bg-neutral-50/70 p-3">
          {comparison ? (
            <>
              <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
                <span className="font-semibold text-neutral-900">
                  CAWR FICA comparison: {comparison.linked_batch.display_name}
                </span>
                <span data-testid="cawr-alignment-badge">
                  <Badge variant={comparison.aligned ? 'success' : 'warning'}>
                    {comparison.aligned ? 'Aligned with W-2c batch' : `${comparison.discrepancies.length} discrepancy(ies)`}
                  </Badge>
                </span>
              </div>
              {!comparison.aligned && (
                <ul className="list-disc space-y-0.5 pl-5 text-xs text-warning-800">
                  {comparison.discrepancies.map(item => (
                    <li key={item.field}>
                      {item.label}: Form 941-X {formatForm941xMoney(item.form_941x_delta)} vs W-2c {formatForm941xMoney(item.w2c_delta)}
                    </li>
                  ))}
                </ul>
              )}
              {discrepancyDrifted && liveSnapshot && (
                <Alert tone="warning" className="text-xs" data-testid="cawr-discrepancy-drifted">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <span>Linked W-2c FICA discrepancies changed since your explanation was confirmed.</span>
                    <Button
                      type="button"
                      size="sm"
                      variant="outline"
                      onClick={() => onChange({ ...value, reviewed_discrepancy_snapshot: liveSnapshot })}
                    >
                      Confirm updated discrepancies
                    </Button>
                  </div>
                </Alert>
              )}
            </>
          ) : (
            <p className="text-xs text-neutral-600">FICA alignment will calculate against the linked W-2c batch.</p>
          )}
          <div className="space-y-1.5">
            <Label htmlFor="cawr-discrepancy-explanation">
              Discrepancy explanation {comparison && !comparison.aligned ? '(required before review)' : '(optional)'}
            </Label>
            <Textarea
              id="cawr-discrepancy-explanation"
              rows={2}
              value={value.discrepancy_explanation ?? ''}
              onChange={event => handleDiscrepancyExplanationChange(event.target.value)}
              placeholder="For example: linked W-2c batch aggregates Q2 and Q3 corrections."
            />
          </div>
        </div>
      ) : (
        <div className="space-y-3 border-t border-neutral-100 pt-3">
          <div className="grid gap-3 sm:grid-cols-2">
            <Select
              label="Forms W-2c required?"
              value={value.w2c_required === true ? 'true' : value.w2c_required === false ? 'false' : ''}
              placeholder="Choose yes or no"
              onChange={event => {
                const raw = event.target.value;
                onChange({ ...value, w2c_required: raw === '' ? null : raw === 'true' });
              }}
              options={[
                { value: 'false', label: 'No — W-2c not required' },
                { value: 'true', label: 'Yes — W-2c required (tracked externally)' },
              ]}
            />
            <Select
              label="W-2 / W-2c status"
              value={value.w2_status ?? ''}
              placeholder="Choose status"
              onChange={event => handleStatusChange(event.target.value as Form941xCawrW2Status | '')}
              options={CAWR_STATUS_OPTIONS}
            />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="cawr-explanation">Part 2 Line 3 CAWR explanation (required when no W-2c batch is linked)</Label>
            <Textarea
              id="cawr-explanation"
              rows={2}
              value={value.explanation ?? ''}
              onChange={event => onChange({ ...value, explanation: event.target.value })}
              placeholder="Explain why no W-2c batch is linked (e.g., current-year W-2s not yet filed, or already-filed W-2s accurately reported wages)."
            />
          </div>
        </div>
      )}
    </fieldset>
  );
}

export function CertificationsSummaryPanel({ detail }: { detail: Form941xDetail }) {
  const part2 = detail.part2_certifications ?? {};
  const cawr = detail.cawr_w2_certification ?? {};
  const checkedPart2 = Object.entries(PART2_LABELS)
    .filter(([key]) => part2[key as keyof Form941xPart2Certifications] === true)
    .map(([, label]) => label);

  return (
    <section
      aria-label="Part 2 certifications and CAWR summary"
      data-testid="detail-certifications-panel"
      className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3 text-sm"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <h3 className="text-sm font-semibold text-neutral-950">Part 2 Certifications &amp; Line 3 CAWR</h3>
        <Badge variant={cawr.line_3_certified ? 'success' : 'warning'}>
          {cawr.line_3_certified ? 'Line 3 CAWR certified' : 'Line 3 CAWR pending'}
        </Badge>
      </div>

      {detail.process_type !== 'underreported' && (
        <div className="text-xs text-neutral-700">
          <p className="font-medium text-neutral-900">Process certifications (Lines 4–5)</p>
          {checkedPart2.length > 0 ? (
            <ul className="mt-1 list-disc space-y-0.5 pl-5">
              {checkedPart2.map(item => <li key={item}>{item}</li>)}
            </ul>
          ) : (
            <p className="mt-0.5 text-warning-700">No Line 4 / Line 5 certification selected yet.</p>
          )}
          {part2.near_expiration_protective_claim && part2.line_43_protective_claim_explanation && (
            <p className="mt-1">Part 4 / Line 43 protective Claim explanation: {part2.line_43_protective_claim_explanation}</p>
          )}
        </div>
      )}

      <div className="space-y-1 text-xs text-neutral-700">
        <p className="font-medium text-neutral-900">Line 3 CAWR &amp; W-2c linkage</p>
        {detail.cawr_comparison ? (
          <div className="space-y-1">
            <p>
              Linked batch: <strong>{detail.cawr_comparison.linked_batch.display_name}</strong>{' '}
              ({detail.cawr_comparison.linked_batch.status.replace(/_/g, ' ')}) ·{' '}
              {detail.cawr_comparison.aligned ? 'FICA deltas aligned' : `${detail.cawr_comparison.discrepancies.length} discrepancy(ies)`}
            </p>
            {!detail.cawr_comparison.aligned && (
              <Alert tone="warning" className="text-xs">
                <ul className="list-disc space-y-0.5 pl-5">
                  {detail.cawr_comparison.discrepancies.map(item => (
                    <li key={item.field}>
                      {item.label}: 941-X {formatForm941xMoney(item.form_941x_delta)} vs W-2c {formatForm941xMoney(item.w2c_delta)}
                    </li>
                  ))}
                </ul>
              </Alert>
            )}
            {cawr.discrepancy_explanation && <p>Discrepancy explanation: {cawr.discrepancy_explanation}</p>}
          </div>
        ) : (
          <>
            <p>
              W-2c required: <span className="font-medium text-neutral-900">{cawr.w2c_required === true ? 'Yes' : cawr.w2c_required === false ? 'No' : 'Not set'}</span>
              {cawr.w2_status ? ` · ${CAWR_STATUS_LABELS[cawr.w2_status] ?? cawr.w2_status.replace(/_/g, ' ')}` : ''}
            </p>
            {cawr.explanation && <p>CAWR explanation: {cawr.explanation}</p>}
          </>
        )}
      </div>
    </section>
  );
}
