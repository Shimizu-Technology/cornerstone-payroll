// @vitest-environment node
import { describe, expect, it } from 'vitest';
import { emptyIntake, intakePayload, serverFieldErrors, stepForField, taxYearOptions, validateAll, validateStep, validBirthDate, type IntakeValues } from './tax-intake-fields';

const TODAY = new Date(2026, 11, 12);
const filled = (overrides: Partial<IntakeValues> = {}): IntakeValues => ({
  ...emptyIntake(TODAY), first_name: 'Dana', last_name: 'Synthetic', email: 'dana@example.test', notice_acknowledged: true, ...overrides,
});

describe('Personal Tax Intake fields (#991)', () => {
  it('offers this year back six, defaulting to last year', () => {
    expect(taxYearOptions(TODAY)).toEqual(['2026', '2025', '2024', '2023', '2022', '2021', '2020']);
    expect(emptyIntake(TODAY).tax_year).toBe('2025');
  });

  it('asks for a name and a real email in plain words', () => {
    expect(validateStep('about', emptyIntake(TODAY), TODAY)).toEqual({
      first_name: 'Enter your first name.', last_name: 'Enter your last name.', email: 'Enter your email address so the office can reach you.',
    });
    expect(validateStep('about', filled({ email: 'dana@', phone: 'call me' }), TODAY)).toEqual({
      email: 'Enter an email address like name@example.com.', phone: 'Enter a phone number using digits, spaces, or dashes.',
    });
  });

  it('accepts only real, past birth dates', () => {
    expect(validBirthDate('1990-02-28', TODAY)).toBe(true);
    expect(validBirthDate('1990-02-30', TODAY)).toBe(false);
    expect(validBirthDate('2027-01-01', TODAY)).toBe(false);
    expect(validBirthDate('1899-12-31', TODAY)).toBe(false);
    expect(validateStep('household', filled({ filing_status: 'married_filing_jointly', spouse_dob: '2030-01-01' }), TODAY))
      .toEqual({ spouse_dob: 'Enter a real birth date that isn’t in the future.' });
  });

  it('needs a name for any dependent row that has something in it', () => {
    const values = filled({ dependents: [{ name: '', relationship: 'Daughter', date_of_birth: '' }, { name: '', relationship: '', date_of_birth: '' }] });
    expect(validateStep('household', values, TODAY)).toEqual({ 'dependents.0.name': 'Enter this person’s name, or remove them.' });
  });

  it('checks bank details only when direct deposit is asked for', () => {
    expect(validateStep('income', filled({ bank_routing_number: 'x' }), TODAY)).toEqual({});
    expect(validateStep('income', filled({ wants_direct_deposit: true, bank_routing_number: '1234', bank_account_number: '12' }), TODAY)).toEqual({
      bank_account_type: 'Choose checking or savings.',
      bank_routing_number: 'Enter the 9-digit routing number from a check or your bank.',
      bank_account_number: 'Enter the account number: 4 to 17 digits.',
    });
  });

  it('requires the notice acknowledgment before sending', () => {
    expect(validateAll(filled({ notice_acknowledged: false }), TODAY)).toEqual({
      notice_acknowledged: 'Check the box to confirm you read how the office uses your answers.',
    });
    expect(validateAll(filled(), TODAY)).toEqual({});
  });

  it('builds the payload the API reads: blanks left out, spouse only when married, bank numbers only for direct deposit', () => {
    const values = filled({
      phone: ' 671-555-0100 ', filing_status: 'single', spouse_name: 'Left Out', has_prior_year_return: 'yes',
      bank_routing_number: '123456789', dependents: [{ name: 'Kid Synthetic', relationship: '', date_of_birth: '2018-04-01' }, emptyIntakeDependent()],
    });
    expect(intakePayload(values, 'public_intake')).toEqual({
      source: 'public_intake', first_name: 'Dana', last_name: 'Synthetic', email: 'dana@example.test', phone: '671-555-0100', tax_year: '2025',
      filing_status: 'single', dependents: [{ name: 'Kid Synthetic', date_of_birth: '2018-04-01' }], has_prior_year_return: true,
      wants_direct_deposit: false, notification_preference: 'email', notice_acknowledged: true,
    });

    const deposit = intakePayload(filled({ wants_direct_deposit: true, bank_account_type: 'checking', bank_routing_number: '123-456-789', bank_account_number: '1234 5678' }), 'kiosk');
    expect(deposit).toMatchObject({ source: 'kiosk', wants_direct_deposit: true, bank_account_type: 'checking', bank_routing_number: '123456789', bank_account_number: '12345678' });
  });

  it('turns the API’s field names into messages and finds their step, never echoing a value', () => {
    expect(serverFieldErrors(['bank_routing_number', 'mystery'])).toEqual({
      bank_routing_number: 'The office couldn’t accept this routing number. Check it against a check or your bank’s website.',
      mystery: 'Check your answers on this step.',
    });
    expect(['email', 'spouse_dob', 'bank_account_number', 'notice_acknowledged', 'dependents.2.name'].map(stepForField))
      .toEqual(['about', 'household', 'income', 'review', 'household']);
  });
});

function emptyIntakeDependent() {
  return { name: '', relationship: '', date_of_birth: '' };
}
