import { useState, type FormEvent, type ReactElement } from 'react';
import { ArrowRightLeft, GitFork, ShieldAlert } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { Label } from '@/components/ui/label';
import { formatForm941xMoney } from '@/lib/form-941x-money';
import {
  form941xApi,
  type Form941xDetail,
  type Form941xDisposition,
  type Form941xLineDefinition,
  type Form941xLineKey,
  type Form941xPairedGroupResponse,
  type Form941xProcessType,
  type Form941xRecoveryKind,
  type Form941xStatus,
} from '@/services/form-941x';

const PROCESS_LABELS: Record<Form941xProcessType, string> = {
  underreported: 'Underreported (Adjustment)',
  overreported_adjustment: 'Overreported (Adjustment)',
  overreported_claim: 'Overreported (Claim)',
};

const STATUS_LABELS: Record<Form941xStatus, string> = {
  draft: 'Draft',
  reviewed: 'Reviewed',
  ready_to_file: 'Ready to file',
  filed: 'Filed',
  voided: 'Voided',
};

const DISPOSITION_LABELS: Record<Form941xDisposition, string> = {
  pending: 'Pending IRS disposition',
  applied_as_filed: 'Applied as filed',
  partially_allowed: 'Partially allowed',
  denied: 'Denied',
  withdrawn_or_resolved: 'Withdrawn or resolved',
  abandoned_unfiled: 'Abandoned (never filed)',
};

interface PairedGroupBannerProps {
  detail: Form941xDetail;
  onSelectCorrection: (id: number) => void;
}

export function PairedGroupBanner({ detail, onSelectCorrection }: PairedGroupBannerProps): ReactElement | null {
  const partner = detail.paired_sibling;
  const groupId = detail.correction_group_id;
  const creditProhibited = Boolean(
    detail.paired_claim_credit_prohibited ?? detail.statute_evaluation?.paired_claim_credit_prohibited,
  );
  const creditNotice = detail.paired_claim_credit_notice
    ?? detail.statute_evaluation?.paired_claim_credit_notice
    ?? 'IRS rules prohibit applying a paired Form 941-X Claim credit to pay the Adjustment balance due; remit full payment independently by the filing date for interest-free treatment.';

  if (!groupId && !partner && !creditProhibited) return null;

  const quarterHeld = detail.quarter_hold_status
    ? detail.quarter_hold_status.held
    : (detail.holds_quarter || Boolean(partner?.holds_quarter));
  const partnerActionLabel = partner?.amendment_track === 'claim' ? 'Open paired Claim' : 'Open paired Adjustment';

  return (
    <section
      aria-label="Paired Form 941-X correction group"
      data-testid="paired-group-banner"
      className="space-y-3 rounded-lg border border-primary-200 bg-primary-50/40 p-3 text-sm"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div className="flex flex-wrap items-center gap-2">
          <ArrowRightLeft className="h-4 w-4 text-primary-700" aria-hidden="true" />
          <h3 className="text-sm font-semibold text-neutral-950">Paired Mixed-Error Correction Group</h3>
          {groupId && (
            <span data-testid="paired-group-id-badge">
              <Badge variant="info">
                Paired group
              </Badge>
            </span>
          )}
        </div>
        <span data-testid="paired-quarter-hold-status">
          <Badge variant={quarterHeld ? 'warning' : 'success'}>
            {quarterHeld ? 'Quarter hold active' : 'Quarter hold released'}
          </Badge>
        </span>
      </div>

      <p className="text-xs text-neutral-700">
        {partner && partner.status !== 'voided'
          ? (quarterHeld
            ? 'This quarter hold stays locked until BOTH paired siblings (Adjustment and Claim) reach a verified terminal IRS disposition.'
            : 'Both paired siblings have reached verified terminal IRS dispositions and released the quarter hold.')
          : (quarterHeld
            ? 'The partner sibling was voided locally; this surviving correction keeps the quarter hold until it reaches a verified terminal IRS disposition.'
            : 'The partner sibling was voided locally and this correction has reached a verified terminal IRS disposition, releasing the quarter hold.')}
      </p>

      {partner && (
        <div
          data-testid="paired-sibling-card"
          className="flex flex-wrap items-center justify-between gap-3 rounded-md border border-neutral-200 bg-white p-3"
        >
          <div className="space-y-1">
            <p className="text-sm font-semibold text-neutral-950">
              Partner sibling: {partner.label}
            </p>
            <p className="text-xs text-neutral-600">
              {PROCESS_LABELS[partner.process_type]} · Line 27 total{' '}
              <span className="font-medium tabular-nums text-neutral-900">
                {formatForm941xMoney(partner.total_tax_correction)}
              </span>
            </p>
            <div className="flex flex-wrap gap-1.5">
              <Badge variant="outline">{STATUS_LABELS[partner.status]}</Badge>
              <Badge variant={partner.irs_disposition === 'pending' ? 'warning' : 'outline'}>
                {DISPOSITION_LABELS[partner.irs_disposition]}
              </Badge>
            </div>
          </div>
          <Button
            type="button"
            variant="outline"
            size="sm"
            className="min-h-11 sm:min-h-9"
            data-testid="open-paired-sibling-button"
            onClick={() => onSelectCorrection(partner.id)}
          >
            {partnerActionLabel}
          </Button>
        </div>
      )}

      {creditProhibited && (
        <Alert tone="warning" className="text-xs" data-testid="paired-claim-credit-warning">
          <div className="flex items-start gap-2">
            <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0" aria-hidden="true" />
            <p>{creditNotice}</p>
          </div>
        </Alert>
      )}
    </section>
  );
}

interface SplitIntoPairedGroupPanelProps {
  detail: Form941xDetail;
  lineDefinitions: Form941xLineDefinition[];
  onSplitComplete: (group: Form941xPairedGroupResponse) => void;
}

const DEFAULT_PARTNER_LINES: Form941xLineKey[] = [
  'line_8_ss_wages',
  'line_11_ss_tips',
  'line_12_medicare_wages_tips',
  'line_13_additional_medicare_wages',
];

export function SplitIntoPairedGroupPanel({
  detail,
  lineDefinitions,
  onSplitComplete,
}: SplitIntoPairedGroupPanelProps): ReactElement | null {
  const [open, setOpen] = useState(false);
  const partnerIsClaim = detail.process_type === 'underreported';
  const eligibleLines = lineDefinitions.filter(def =>
    DEFAULT_PARTNER_LINES.includes(def.key)
      && !(partnerIsClaim && def.key === 'line_13_additional_medicare_wages'),
  );
  const [lineKey, setLineKey] = useState<Form941xLineKey>(
    partnerIsClaim ? 'line_12_medicare_wages_tips' : 'line_8_ss_wages',
  );
  const [corrected, setCorrected] = useState('');
  const [previouslyReported, setPreviouslyReported] = useState('');
  const [recoveryKind, setRecoveryKind] = useState<Form941xRecoveryKind>('paid_refund_or_credit');
  const [partnerExplanation, setPartnerExplanation] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (!detail.permissions.can_split_into_paired_group) return null;

  const submit = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (!corrected.trim() || !previouslyReported.trim()) return;
    setSubmitting(true);
    setError(null);
    try {
      const partnerLines = {
        [lineKey]: {
          corrected: corrected.trim(),
          previously_reported: previouslyReported.trim(),
        },
      };
      const response = await form941xApi.splitIntoPairedGroup(detail.id, {
        lock_version: detail.lock_version,
        ...(partnerIsClaim
          ? {
            claim_attributes: {
              overreporting_recovery_kind: recoveryKind,
              part4_explanation: partnerExplanation.trim() || undefined,
              line_values: partnerLines,
            },
          }
          : {
            adjustment_attributes: {
              part4_explanation: partnerExplanation.trim() || undefined,
              line_values: partnerLines,
            },
          }),
      });
      setOpen(false);
      setCorrected('');
      setPreviouslyReported('');
      setPartnerExplanation('');
      onSplitComplete(response.data);
    } catch (failure) {
      setError(
        failure instanceof Error && failure.message
          ? failure.message
          : 'Could not split this draft into a paired Adjustment + Claim group.',
      );
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <section
      aria-label="Split into paired Adjustment and Claim group"
      data-testid="split-paired-group-panel"
      className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3 text-sm"
    >
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h3 className="text-sm font-semibold text-neutral-950">Mixed-Error Split</h3>
          <p className="text-xs text-neutral-600">
            Have opposite-direction errors in Q{detail.quarter} {detail.tax_year}? Split this unfiled draft into a
            paired Adjustment + Claim correction group sharing the original return and quarter hold.
          </p>
        </div>
        <Button
          type="button"
          variant="outline"
          size="sm"
          data-testid="toggle-split-paired-group-button"
          onClick={() => {
            setOpen(current => !current);
            setError(null);
          }}
        >
          <GitFork className="mr-1.5 h-4 w-4" aria-hidden="true" />
          {open ? 'Cancel split' : 'Split into paired Adjustment + Claim group'}
        </Button>
      </div>

      {open && (
        <form
          aria-label="Split draft into paired group"
          onSubmit={event => void submit(event)}
          className="space-y-3 border-t border-neutral-200 pt-3"
        >
          <p className="text-xs text-neutral-700">
            Enter the {partnerIsClaim ? 'overreported (negative) Claim' : 'underreported (positive) Adjustment'} line
            for the new partner sibling. This draft stays the {partnerIsClaim ? 'Adjustment' : 'Claim'} sibling.
          </p>
          <div className="grid gap-3 sm:grid-cols-3">
            <Select
              label={partnerIsClaim ? 'Claim line' : 'Adjustment line'}
              value={lineKey}
              onChange={event => setLineKey(event.target.value as Form941xLineKey)}
              options={(eligibleLines.length > 0 ? eligibleLines : lineDefinitions).map(def => ({
                value: def.key,
                label: `Line ${def.number}: ${def.label}`,
              }))}
            />
            <Input
              label="Partner Column 1 · Corrected"
              inputMode="decimal"
              value={corrected}
              onChange={event => setCorrected(event.target.value)}
            />
            <Input
              label="Partner Column 2 · Previously reported"
              inputMode="decimal"
              value={previouslyReported}
              onChange={event => setPreviouslyReported(event.target.value)}
            />
          </div>
          {partnerIsClaim && (
            <Select
              label="Claim recovery kind"
              value={recoveryKind}
              onChange={event => setRecoveryKind(event.target.value as Form941xRecoveryKind)}
              options={[
                { value: 'paid_refund_or_credit', label: 'Paid tax: refund or credit' },
                { value: 'unpaid_abatement', label: 'Unpaid tax: abatement (Claim)' },
                { value: 'mixed_or_uncertain', label: 'Mixed or uncertain (CPA review)' },
              ]}
            />
          )}
          <div className="space-y-1.5">
            <Label htmlFor="split-partner-explanation">Partner Part 4 explanation (optional)</Label>
            <Textarea
              id="split-partner-explanation"
              rows={2}
              value={partnerExplanation}
              onChange={event => setPartnerExplanation(event.target.value)}
            />
          </div>
          {error && <Alert tone="error" className="text-xs">{error}</Alert>}
          <div className="flex justify-end">
            <Button
              type="submit"
              loading={submitting}
              data-testid="confirm-split-paired-group-button"
              disabled={!corrected.trim() || !previouslyReported.trim()}
            >
              Create paired sibling
            </Button>
          </div>
        </form>
      )}
    </section>
  );
}
