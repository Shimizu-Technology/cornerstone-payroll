// Fields and checks for Public Personal Tax Intake (#991). The rules match
// TaxIntakePayload and TaxClient on the API, so most mistakes show before
// sending; the server still checks everything (routing numbers included).

export type IntakeStep = 'about' | 'household' | 'income' | 'review';
export type YesNo = '' | 'yes' | 'no';
export type IntakeSource = 'public_intake' | 'kiosk';

export const INTAKE_STEPS: ReadonlyArray<[IntakeStep, string]> = [
  ['about', 'About you'],
  ['household', 'Household'],
  ['income', 'Income and refund'],
  ['review', 'Review and send'],
];

export const FILING_STATUSES: ReadonlyArray<[string, string]> = [
  ['single', 'Single'],
  ['married_filing_jointly', 'Married filing jointly'],
  ['married_filing_separately', 'Married filing separately'],
  ['head_of_household', 'Head of household'],
  ['qualifying_surviving_spouse', 'Qualifying surviving spouse'],
];

/** The document kinds a visitor can pick; all are TaxReturnDocument categories. */
export const UPLOAD_CATEGORIES: ReadonlyArray<[string, string]> = [
  ['w2', 'W-2'],
  ['1099', '1099'],
  ['id', 'Photo ID'],
  ['prior_return', 'Last year’s return'],
  ['tax_notice', 'Letter from a tax office'],
  ['other', 'Something else'],
];

export const MAX_DEPENDENTS = 10;
const TAX_YEARS_BACK = 6;

export interface IntakeDependent {
  name: string;
  relationship: string;
  date_of_birth: string;
}

export interface IntakeValues {
  first_name: string;
  last_name: string;
  email: string;
  phone: string;
  date_of_birth: string;
  mailing_address: string;
  tax_year: string;
  filing_status: string;
  spouse_name: string;
  spouse_dob: string;
  dependents: IntakeDependent[];
  has_prior_year_return: YesNo;
  has_crypto_transactions: YesNo;
  other_income: string;
  changes_from_prior_year: string;
  wants_direct_deposit: boolean;
  bank_account_type: '' | 'checking' | 'savings';
  bank_routing_number: string;
  bank_account_number: string;
  notification_preference: 'email' | 'none';
  comments: string;
  notice_acknowledged: boolean;
}

/** The tax years the API accepts, newest first: this year back six. */
export function taxYearOptions(today: Date = new Date()): string[] {
  const latest = today.getFullYear();
  return Array.from({ length: TAX_YEARS_BACK + 1 }, (_, index) => String(latest - index));
}

export function emptyIntake(today: Date = new Date()): IntakeValues {
  return {
    first_name: '', last_name: '', email: '', phone: '', date_of_birth: '', mailing_address: '',
    tax_year: String(today.getFullYear() - 1), filing_status: '', spouse_name: '', spouse_dob: '', dependents: [],
    has_prior_year_return: '', has_crypto_transactions: '', other_income: '', changes_from_prior_year: '',
    wants_direct_deposit: false, bank_account_type: '', bank_routing_number: '', bank_account_number: '',
    notification_preference: 'email', comments: '', notice_acknowledged: false,
  };
}

export const emptyDependent = (): IntakeDependent => ({ name: '', relationship: '', date_of_birth: '' });

export const hasSpouse = (values: Pick<IntakeValues, 'filing_status'>): boolean => values.filing_status.startsWith('married_');

// TaxClient checks email with URI::MailTo::EMAIL_REGEXP; this is the same shape.
const EMAIL = /^[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$/;
const PHONE = /^\+?[0-9 ().-]{7,40}$/;
const ISO_DATE = /^\d{4}-\d{2}-\d{2}$/;

const LIMITS: Partial<Record<keyof IntakeValues, number>> = {
  first_name: 100, last_name: 100, email: 320, phone: 200, mailing_address: 5000, spouse_name: 200,
  other_income: 5000, changes_from_prior_year: 5000, comments: 5000,
};

/** A real calendar date between 1900 and today, as TaxClient requires for birth dates. */
export function validBirthDate(value: string, today: Date = new Date()): boolean {
  if (!ISO_DATE.test(value)) return false;
  const [year, month, day] = value.split('-').map(Number);
  const date = new Date(Date.UTC(year, month - 1, day));
  if (date.getUTCFullYear() !== year || date.getUTCMonth() !== month - 1 || date.getUTCDate() !== day) return false;
  const todayKey = `${today.getFullYear()}-${String(today.getMonth() + 1).padStart(2, '0')}-${String(today.getDate()).padStart(2, '0')}`;
  return year >= 1900 && value <= todayKey;
}

const digits = (value: string): string => value.replace(/[\s-]/g, '');

/** Plain-English problems for one step, keyed by field ("dependents.0.name" for a dependent). */
export function validateStep(step: IntakeStep, values: IntakeValues, today: Date = new Date()): Record<string, string> {
  const errors: Record<string, string> = {};
  const tooLong = (field: keyof IntakeValues): void => {
    const limit = LIMITS[field];
    const value = values[field];
    if (limit && typeof value === 'string' && value.trim().length > limit) errors[field] = `Keep this under ${limit} characters.`;
  };

  if (step === 'about') {
    if (!values.first_name.trim()) errors.first_name = 'Enter your first name.';
    if (!values.last_name.trim()) errors.last_name = 'Enter your last name.';
    if (!values.email.trim()) errors.email = 'Enter your email address so the office can reach you.';
    else if (!EMAIL.test(values.email.trim())) errors.email = 'Enter an email address like name@example.com.';
    if (values.phone.trim() && !PHONE.test(values.phone.trim())) errors.phone = 'Enter a phone number using digits, spaces, or dashes.';
    if (values.date_of_birth && !validBirthDate(values.date_of_birth, today)) errors.date_of_birth = 'Enter a real birth date that isn’t in the future.';
    (['first_name', 'last_name', 'email', 'phone', 'mailing_address'] as const).forEach(tooLong);
  }

  if (step === 'household') {
    if (hasSpouse(values)) {
      tooLong('spouse_name');
      if (values.spouse_dob && !validBirthDate(values.spouse_dob, today)) errors.spouse_dob = 'Enter a real birth date that isn’t in the future.';
    }
    values.dependents.forEach((dependent, index) => {
      const filled = dependent.name.trim() || dependent.relationship.trim() || dependent.date_of_birth;
      if (filled && !dependent.name.trim()) errors[`dependents.${index}.name`] = 'Enter this person’s name, or remove them.';
      if (dependent.name.trim().length > 200) errors[`dependents.${index}.name`] = 'Keep this under 200 characters.';
      if (dependent.relationship.trim().length > 100) errors[`dependents.${index}.relationship`] = 'Keep this under 100 characters.';
      if (dependent.date_of_birth && !validBirthDate(dependent.date_of_birth, today)) {
        errors[`dependents.${index}.date_of_birth`] = 'Enter a real birth date that isn’t in the future.';
      }
    });
  }

  if (step === 'income') {
    (['other_income', 'changes_from_prior_year'] as const).forEach(tooLong);
    if (values.wants_direct_deposit) {
      if (!values.bank_account_type) errors.bank_account_type = 'Choose checking or savings.';
      if (!/^\d{9}$/.test(digits(values.bank_routing_number))) errors.bank_routing_number = 'Enter the 9-digit routing number from a check or your bank.';
      if (!/^\d{4,17}$/.test(digits(values.bank_account_number))) errors.bank_account_number = 'Enter the account number: 4 to 17 digits.';
    }
  }

  if (step === 'review') {
    tooLong('comments');
    if (!values.notice_acknowledged) errors.notice_acknowledged = 'Check the box to confirm you read how the office uses your answers.';
  }
  return errors;
}

/** Every problem in the form, for a last check before sending. */
export function validateAll(values: IntakeValues, today: Date = new Date()): Record<string, string> {
  return INTAKE_STEPS.reduce((errors, [step]) => ({ ...errors, ...validateStep(step, values, today) }), {} as Record<string, string>);
}

/** The step that holds a field, from either a local check or the API's field names. */
export function stepForField(field: string): IntakeStep {
  const name = field.split('.')[0];
  if (['spouse_name', 'spouse_dob', 'filing_status', 'dependents', 'tax_year'].includes(name)) return 'household';
  if (['has_prior_year_return', 'has_crypto_transactions', 'other_income', 'changes_from_prior_year', 'wants_direct_deposit',
    'bank_account_type', 'bank_routing_number', 'bank_account_number'].includes(name)) return 'income';
  if (['notice_acknowledged', 'comments', 'notification_preference', 'submission'].includes(name)) return 'review';
  return 'about';
}

const SERVER_MESSAGES: Record<string, string> = {
  first_name: 'Check your first name.',
  last_name: 'Check your last name.',
  email: 'Check your email address.',
  phone: 'Check your phone number.',
  date_of_birth: 'Check your birth date.',
  mailing_address: 'Check your mailing address.',
  tax_year: 'Choose one of the tax years listed.',
  filing_status: 'Choose a filing status from the list.',
  spouse_name: 'Check your spouse’s name.',
  spouse_dob: 'Check your spouse’s birth date.',
  dependents: 'Check the names and birth dates of the people you listed.',
  bank_account_type: 'Choose checking or savings.',
  bank_routing_number: 'The office couldn’t accept this routing number. Check it against a check or your bank’s website.',
  bank_account_number: 'Check the account number.',
  notice_acknowledged: 'Check the box to confirm you read how the office uses your answers.',
  has_prior_year_return: 'Answer again whether you filed a tax return last year.',
  has_crypto_transactions: 'Answer again whether you bought, sold, or traded cryptocurrency.',
  wants_direct_deposit: 'Choose again whether you want your refund by direct deposit.',
  notification_preference: 'Choose again whether you want email updates.',
  source: 'This form couldn’t be sent from here. Reload the page and try again.',
  submission: 'Some answers couldn’t be saved as they are. Check each step, then send again.',
};

/** The API names invalid fields, never their values; turn them into messages. */
export function serverFieldErrors(fields: string[]): Record<string, string> {
  return Object.fromEntries(fields.map((field) => [field, SERVER_MESSAGES[field] ?? 'Check your answers on this step.']));
}

const optional = (value: string): string | undefined => value.trim() || undefined;
const yesNo = (value: YesNo): boolean | undefined => (value === '' ? undefined : value === 'yes');

/**
 * The questionnaire as TaxIntakePayload reads it. Blank answers are left
 * out, spouse details only go with a married filing status, and bank numbers
 * only when the visitor asked for direct deposit.
 */
export function intakePayload(values: IntakeValues, source: IntakeSource): Record<string, unknown> {
  const spouse = hasSpouse(values);
  const dependents = values.dependents
    .filter((dependent) => dependent.name.trim())
    .map((dependent) => ({
      name: dependent.name.trim(),
      relationship: optional(dependent.relationship),
      date_of_birth: dependent.date_of_birth || undefined,
    }));
  const payload: Record<string, unknown> = {
    source,
    first_name: values.first_name.trim(),
    last_name: values.last_name.trim(),
    email: values.email.trim(),
    phone: optional(values.phone),
    date_of_birth: values.date_of_birth || undefined,
    mailing_address: optional(values.mailing_address),
    tax_year: values.tax_year,
    filing_status: values.filing_status || undefined,
    spouse_name: spouse ? optional(values.spouse_name) : undefined,
    spouse_dob: spouse ? values.spouse_dob || undefined : undefined,
    dependents: dependents.length > 0 ? dependents : undefined,
    has_prior_year_return: yesNo(values.has_prior_year_return),
    has_crypto_transactions: yesNo(values.has_crypto_transactions),
    other_income: optional(values.other_income),
    changes_from_prior_year: optional(values.changes_from_prior_year),
    wants_direct_deposit: values.wants_direct_deposit,
    notification_preference: values.notification_preference,
    comments: optional(values.comments),
    notice_acknowledged: values.notice_acknowledged,
  };
  if (values.wants_direct_deposit) {
    payload.bank_account_type = values.bank_account_type;
    payload.bank_routing_number = digits(values.bank_routing_number);
    payload.bank_account_number = digits(values.bank_account_number);
  }
  return Object.fromEntries(Object.entries(payload).filter(([, value]) => value !== undefined));
}
