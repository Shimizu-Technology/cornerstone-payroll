import type { WebsiteFormValues } from './submit-website-form';
import type { WebsiteFormKind } from './types';

// Fields and checks for the public Website forms. The rules match
// WebsitePublicFormIntake on the API, so most mistakes show before sending.
const EMAIL = /^[^@\s<>]{1,64}@[^@\s<>]{1,255}\.[a-z]{2,63}$/i;
const PHONE = /^\+?[0-9 ().-]{7,40}$/;

export const ENTITY_TYPES: ReadonlyArray<[string, string]> = [
  ['sole_proprietor', 'Sole proprietor'],
  ['llc', 'LLC'],
  ['s_corp', 'S corporation'],
  ['c_corp', 'C corporation'],
  ['partnership', 'Partnership'],
  ['nonprofit', 'Nonprofit'],
  ['other', 'Other'],
  ['not_sure', 'Not sure'],
];

export const SERVICES: ReadonlyArray<[string, string]> = [
  ['business_tax_return', 'Business tax return'],
  ['bookkeeping', 'Bookkeeping'],
  ['payroll', 'Payroll'],
  ['quarterly_estimates', 'Quarterly estimates'],
  ['sales_or_gross_receipts_tax', 'Sales or gross receipts tax'],
  ['new_business_setup', 'New business setup'],
  ['irs_notice', 'IRS or tax office notice'],
  ['other', 'Something else'],
];

export const DEFAULT_SUBMIT_LABELS: Record<WebsiteFormKind, string> = {
  contact: 'Send message',
  interest: 'Send my interest',
  business_tax_inquiry: 'Send inquiry',
};

export type InquiryValues = Omit<WebsiteFormValues, 'form_kind' | 'services'> & { services: string[] };

export const EMPTY_VALUES: InquiryValues = {
  name: '', email: '', phone: '', business_name: '', topic: '', subject: '', message: '', entity_type: '', tax_year: '',
  preferred_contact: '', services: [], website_url: '',
};

export function requiredFields(kind: WebsiteFormKind): Array<keyof InquiryValues> {
  if (kind === 'contact') return ['name', 'email', 'message'];
  if (kind === 'business_tax_inquiry') return ['name', 'email', 'business_name'];
  return ['name', 'email'];
}

export function validateInquiry(kind: WebsiteFormKind, values: InquiryValues): Record<string, string> {
  const errors: Record<string, string> = {};
  for (const field of requiredFields(kind)) {
    if (!String(values[field] ?? '').trim()) errors[field] = 'This field is required.';
  }
  if (values.email.trim() && !EMAIL.test(values.email.trim())) errors.email = 'Enter an email address like name@example.com.';
  if (values.phone?.trim() && !PHONE.test(values.phone.trim())) errors.phone = 'Enter a phone number using digits, spaces, or dashes.';
  if ((values.message ?? '').length > 5000) errors.message = 'Keep this under 5000 characters.';
  return errors;
}

