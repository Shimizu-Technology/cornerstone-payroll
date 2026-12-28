import type { FirmSupportContactSettings } from '@/services/firm-contact';

// Words for the Who clients call settings, kept apart from the component.

type Contact = Pick<FirmSupportContactSettings, 'support_phone' | 'support_email'>;

export const describeContact = ({ support_phone: phone, support_email: email }: Contact): string => {
  if (phone && email) return `phone ${phone}, email ${email}`;
  if (phone) return `phone ${phone}, no email`;
  if (email) return `email ${email}, no phone number`;
  return 'no phone number or email';
};

/** What clients see after a save, in words that match what was saved. */
export function savedMessage({ support_phone: phone, support_email: email }: Contact): string {
  if (phone && email) return 'Saved. Your clients see this phone number and email the next time they open a page.';
  if (phone) return 'Saved. Your clients see this phone number, and no email, the next time they open a page.';
  if (email) return 'Saved. Your clients see this email, and no phone number, the next time they open a page.';
  return 'Saved. Your clients see no phone number or email; logins that can only look are told to ask a manager at their company.';
}
