import { expect, it } from 'vitest';
import { errorRecovery } from './error-recovery';
it('does not append the obsolete contribution paragraph to the named Roth setup instructions', () => {
  expect(errorRecovery('Chad D Cruz: Open Employees → Chad D Cruz → Pay setup → Set up retirement and confirm the plan permits designated Roth employee contributions. Add the verified plan document or administrator reference, then calculate payroll again.')).toBeNull();
});

it('adds no generic boilerplate when the message already names the field', () => {
  expect(errorRecovery('Email is required')).toBeNull();
  expect(errorRecovery("Email can't be blank")).toBeNull();
  expect(errorRecovery('Email has already been taken')).toBeNull();
  expect(errorRecovery('The server rejected this file')).toMatch(/contact support/);
});

it('adds no generic boilerplate when the message states the rule that failed', () => {
  expect(errorRecovery('Start date must be after the recorded prior-provider history ending 08/15/2026; Pay date must be after the recorded prior-provider history paid through 08/15/2026')).toBeNull();
  expect(errorRecovery('Pay date cannot be before the period end')).toBeNull();
  expect(errorRecovery('Something went wrong')).toMatch(/contact support/);
  expect(errorRecovery('Request failed')).toMatch(/contact support/);
});

it('keeps the generic guidance for runtime and system failures that say cannot or must', () => {
  [
    "Cannot read properties of undefined (reading 'id')",
    'Cannot connect to server',
    'Action cannot be completed',
    'adjustment_attributes must be an object.',
    'Something must have gone wrong',
    'Payload must be an array',
  ].forEach((message) => expect(errorRecovery(message)).toMatch(/contact support/));
});

it('adds no generic boilerplate when the message already tells the user what to do next', () => {
  [
    'Your files were not sent. Fix the items marked in the form, then send again.',
    'This workbook is for a different pay period. Download the template on this page for Nov 22 – Dec 5, 2026 and copy your hours into it.',
  ].forEach((message) => expect(errorRecovery(message)).toBeNull());
  expect(errorRecovery('Upload failed')).toMatch(/contact support/);
});

it('treats fix, send again, correct the and download the as instructions only at the start of a clause', () => {
  [
    'This CSV file could not be read. Download the file to open it in a spreadsheet app.',
    'The 1099 payees could not be loaded. Fix them in the employees and payees step first.',
    'Fix the invalid rows, or import with skip_invalid_rows',
    'The receipt was rejected; correct the amount and try once more.',
    'The upload was interrupted, so please send it again.',
  ].forEach((message) => expect(errorRecovery(message)).toBeNull());
});

it('keeps the generic guidance for failures that mention downloading, correcting or fixing', () => {
  [
    'Could not download the XLSX template.',
    'Failed to download the change workbook',
    'Unable to download the sample',
    'Could not correct the time entry',
    'Failed to fix the record',
    "Cannot read properties of undefined (reading 'fix')",
    'auto-fix failed',
  ].forEach((message) => expect(errorRecovery(message)).toMatch(/contact support/));
});
