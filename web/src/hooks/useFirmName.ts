import { useCompany } from '@/contexts/CompanyContext';

/**
 * The name of the firm that runs this client's payroll, for client screens
 * ("Tasa Bookkeeping has your files"). Falls back to a plain description
 * while the company list loads, never to another firm's name.
 */
export function useFirmName(): string {
  const { activeOrganizationName } = useCompany();
  return activeOrganizationName?.trim() || 'your payroll firm';
}

/** The same name at the start of a sentence. */
export function sentenceStart(text: string): string {
  return text ? text[0].toUpperCase() + text.slice(1) : text;
}
