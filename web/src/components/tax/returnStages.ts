import { FILED_STATUSES, isReadyForPickupStage, signatureComplete } from '@/lib/tax-practice';
import type { TaxReturnDetail, TaxWorkflowStage } from '@/services/tax-practice';

export const inOrder = (a: TaxWorkflowStage, b: TaxWorkflowStage): number => a.position - b.position || a.id - b.id;

/** Where a finished return goes: the same stage the server closes one into. */
export function finishedStage(stages: TaxWorkflowStage[]): TaxWorkflowStage | undefined {
  const terminal = stages.filter((stage) => stage.is_active && stage.is_terminal).sort(inOrder);
  return terminal.find((stage) => stage.platform_default_key === 'complete') ?? terminal[0];
}

/** One of the firm's own stages where a return is filed: it needs the signature, and isn't where the client picks it up or where it's finished. */
const isOwnFilingStage = (stage: TaxWorkflowStage) => !stage.is_terminal && stage.requires_signature_before_entry && !isReadyForPickupStage(stage);

/**
 * Where a return goes once it's signed, and once it's filed: the firm's own
 * stages, found by what each one is for, never by its name. Only ever ahead
 * of where it is, and never straight to finished: closing it is its own step.
 */
export function stagesAhead(taxReturn: TaxReturnDetail, stages: TaxWorkflowStage[]): { toFile?: TaxWorkflowStage; toPickup?: TaxWorkflowStage } {
  if (taxReturn.stage?.is_terminal) return {};
  const all = [...stages].sort(inOrder);
  const active = all.filter((stage) => stage.is_active);
  const current = all.find((stage) => stage.id === taxReturn.stage?.id);
  const ahead = active.filter((stage) => !stage.is_terminal && stage.id !== current?.id && (!current || inOrder(stage, current) > 0));
  const filing = active.find((stage) => stage.platform_default_key === 'filing');
  const toFile = ahead.find((stage) => stage.id === filing?.id)
    ?? (filing ? undefined : ahead.find(isOwnFilingStage));
  // Past the stage it is filed in, and no further than the one where the client picks it up. With no stage to file in,
  // only that one: what comes first is then a step before filing, such as the review.
  const pickup = active.find(isReadyForPickupStage);
  // The firm's own stage to file in may be the one it's in, one ahead, or one it has left.
  const filedIn = filing ?? (current && isOwnFilingStage(current) ? current : toFile ?? active.filter((stage) => isOwnFilingStage(stage) && !ahead.includes(stage)).at(-1));
  const toPickup = ahead.find((stage) => (filedIn
    ? inOrder(stage, filedIn) > 0 && (!pickup || inOrder(stage, pickup) <= 0) && stage.id !== toFile?.id
    : stage.id === pickup?.id));
  return { toFile, toPickup };
}

/** Whether the server would refuse the move because nobody has reviewed the return. A letter never needs it. */
export function needsReviewFor(taxReturn: TaxReturnDetail, stage?: TaxWorkflowStage): boolean {
  const { review } = taxReturn;
  return Boolean(stage?.requires_review_before_entry && taxReturn.return_type !== 'notice' && review && !review.approved_at && !review.before_rule);
}

/** Whether it can be closed along with taking its payment, by the server's own rule: a day it was filed counts, a rejected filing doesn't. */
export function canClose(taxReturn: TaxReturnDetail, done?: TaxWorkflowStage): boolean {
  if (!done || taxReturn.stage?.is_terminal) return false;
  const status = taxReturn.filing_status;
  const filed = status !== 'rejected' && (Boolean(taxReturn.filed_at) || (status !== undefined && FILED_STATUSES.includes(status)));
  return taxReturn.return_type === 'notice' || (filed && signatureComplete(taxReturn.signature_status));
}
