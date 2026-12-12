import { DOCUMENT_CATEGORY_LABELS, RETURN_TYPE_LABELS } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxDocument, type TaxReturnSummary } from '@/services/tax-practice';

const MAX_RETURNS_FOR_EVIDENCE = 25;

export interface EvidenceOption { document: TaxDocument; label: string }

/**
 * Clean, undeleted files in the client's vault, across their returns: what can
 * back a staff-entered consent or a portal invitation's authority document.
 */
export async function loadEvidence(clientId: number, signal: AbortSignal): Promise<EvidenceOption[]> {
  const { returns } = await taxPracticeApi.listClientReturns(clientId, signal);
  const pages = await Promise.all(returns.slice(0, MAX_RETURNS_FOR_EVIDENCE).map(async (item: TaxReturnSummary) => {
    const page = await taxPracticeApi.listDocuments(item.id, { per_page: 100 }, signal);
    return page.documents.filter((document) => document.downloadable).map((document) => ({
      document,
      label: `${document.filename} · ${DOCUMENT_CATEGORY_LABELS[document.category] ?? 'Document'} · ${item.tax_year} ${RETURN_TYPE_LABELS[item.return_type] ?? 'return'}`,
    }));
  }));
  return pages.flat();
}
