/** How a pay item was taxed, in words a manager knows. An unknown value keeps its own words. */
const TAX_LABELS: Record<string, string> = {
  taxable_addition: 'Added, and taxed like regular pay',
  non_taxable_addition: 'Added, not taxed',
  pre_tax_deduction: 'Taken out before taxes',
  post_tax_deduction: 'Taken out after taxes',
  employer_contribution: 'Paid by the business',
};

const SOURCE_LABELS: Record<string, string> = {
  employee_default: 'Set up on the employee',
  manual: 'Typed in for this payday',
  import: 'From the payroll files',
  system: 'Added by the system',
};

const ownWords = (value: string): string => {
  const words = value.replaceAll('_', ' ');
  return `${words.charAt(0).toUpperCase()}${words.slice(1)}`;
};

export const payItemTaxLabel = (value?: string | null): string => value ? TAX_LABELS[value] ?? ownWords(value) : '—';
export const payItemSourceLabel = (value?: string | null): string => value ? SOURCE_LABELS[value] ?? ownWords(value) : '—';
