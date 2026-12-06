import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { formatForm941xMoney } from '@/lib/form-941x-money';
import type {
  Form941xCawrCertification,
  Form941xCawrComparison,
  Form941xCawrW2Status,
  Form941xDetail,
  Form941xPart2Certifications,
  Form941xProcessType,
  Form941xW2cBatchOption,
} from '@/services/form-941x';

const CAWR_STATUS_OPTIONS: Array<{ value: Exclude<Form941xCawrW2Status, 'w2c_linked'>; label: string }> = [
  { value: 'w2_not_yet_filed', label: 'Forms W-2 not yet filed for this tax year' },
  { value: 'w2_already_accurate', label: 'Already-filed Forms W-2 accurately reported wages and taxes' },
  { value: 'w2c_filed_externally', label: 'Forms W-2c filed or prepared outside this app' },
  { value: 'w2c_pending_preparation', label: 'Forms W-2c required and pending preparation' },
];

const PART2_LABELS: Record<string, string> = {
  line_4a_repaid_or_reimbursed: 'Line 4a — Repaid or reimbursed each affected employee (with prior-year written statements)',
  line_4b_employee_consent_obtained: 'Line 4b — Obtained written consent from each affected employee (with prior-year written statements)',
  line_4c_employer_only_or_not_withheld: 'Line 4c — Adjustment is for employer share only or tax was not withheld from employees',
  line_5a_repaid_or_reimbursed: 'Line 5a — Repaid or reimbursed each affected employee (with prior-year written statements)',
  line_5b_employee_consent_obtained: 'Line 5b — Obtained written consent from each affected employee (with prior-year written statements)',
  line_5c_protective_claim_pending_consent: 'Line 5c — Near-expiration protective Claim filed pending employee consent or repayment (Line 43)',
  line_5d_employer_only_or_not_withheld: 'Line 5d — Claim is for employer share only or tax was not withheld from employees',
};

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
    onChange({ ...value, [key]: checked });
  };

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
              This Adjustment includes the employee tax share; certify Line 4a or Line 4b (or switch lines to employer share only).
            </p>
          )}
          {(['line_4a_repaid_or_reimbursed', 'line_4b_employee_consent_obtained', 'line_4c_employer_only_or_not_withheld'] as const).map(key => (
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
              This Claim includes the employee tax share; certify Line 5a, Line 5b, or Line 5c (near-expiration protective Claim).
            </p>
          )}
          {(
            [
              'line_5a_repaid_or_reimbursed',
              'line_5b_employee_consent_obtained',
              'line_5c_protective_claim_pending_consent',
              'line_5d_employer_only_or_not_withheld',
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

          {value.line_5c_protective_claim_pending_consent && (
            <div className="space-y-3 rounded-md border border-neutral-200 bg-neutral-50/70 p-3">
              <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
                <span className="font-semibold text-neutral-900">Line 5c / Line 43 Protective Claim Details</span>
                <Badge variant={withinProtectiveClaimWindow ? 'info' : 'warning'}>
                  {withinProtectiveClaimWindow ? 'Inside 90-day near-expiration window' : 'Outside 90-day window'}
                </Badge>
              </div>
              {!withinProtectiveClaimWindow && (
                <label className="flex items-start gap-2 text-xs text-neutral-800">
                  <input
                    type="checkbox"
                    className="mt-0.5"
                    checked={value.protective_claim_attested === true}
                    onChange={event => toggle('protective_claim_attested', event.target.checked)}
                  />
                  <span>Explicitly attest this filing is a protective Claim while employee consent or repayment is pending.</span>
                </label>
              )}
              <div className="space-y-1.5">
                <Label htmlFor="line-43-protective-claim-explanation">Line 43 explanation (required for Line 5c)</Label>
                <Textarea
                  id="line-43-protective-claim-explanation"
                  rows={2}
                  value={value.line_43_protective_claim_explanation ?? ''}
                  onChange={event => onChange({ ...value, line_43_protective_claim_explanation: event.target.value })}
                  placeholder="Explain why employee consent or repayment is pending before refund statute expiration."
                />
              </div>
            </div>
          )}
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

  const handleBatchSelect = (raw: string) => {
    const id = raw ? Number(raw) : null;
    onLinkedBatchChange(id);
    if (id) {
      onChange({ ...value, w2_status: 'w2c_linked', w2c_required: true });
    } else if (value.w2_status === 'w2c_linked') {
      onChange({ ...value, w2_status: '' });
    }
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
                <Badge variant={comparison.aligned ? 'success' : 'warning'} data-testid="cawr-alignment-badge">
                  {comparison.aligned ? 'Aligned with W-2c batch' : `${comparison.discrepancies.length} discrepancy(ies)`}
                </Badge>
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
              onChange={event => onChange({ ...value, discrepancy_explanation: event.target.value })}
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
              onChange={event => onChange({ ...value, w2_status: event.target.value as Form941xCawrW2Status | '' })}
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
          {part2.line_43_protective_claim_explanation && (
            <p className="mt-1">Line 43 protective Claim explanation: {part2.line_43_protective_claim_explanation}</p>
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
              {cawr.w2_status ? ` · ${cawr.w2_status.replace(/_/g, ' ')}` : ''}
            </p>
            {cawr.explanation && <p>CAWR explanation: {cawr.explanation}</p>}
          </>
        )}
      </div>
    </section>
  );
}
