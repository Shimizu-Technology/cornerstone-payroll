import { useCompany } from '@/contexts/CompanyContext';
import { UNNAMED_FIRM } from '@/lib/firmName';

export { sentenceStart } from '@/lib/firmName';

/**
 * The name of the firm that runs this client's payroll, for client screens
 * ("Received by Tasa Bookkeeping"). Falls back to a plain description while
 * the company list loads, never to another firm's name.
 */
export function useFirmName(): string {
  const { activeOrganizationName } = useCompany();
  return activeOrganizationName?.trim() || UNNAMED_FIRM;
}
