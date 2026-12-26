// Plain help shown beside each W-4 field: where on the signed form to look and
// what to enter when that part is blank. It describes the form; it is not tax advice.
export const w4FieldHelp = {
  filing_status: 'Copy the box they checked in Step 1(c) of their W-4.',
  form_year: 'The year printed in the top corner of their W-4.',
  effective_date: 'The first day this W-4 should be used for their pay.',
  signed_on: 'The date next to their signature in Step 5.',
  received_on: 'The day you got the signed form from them.',
  source_reference: 'Where the signed form is kept, or its file name.',
  multiple_jobs: 'Check this only if they checked the box in Step 2(c): they have more than one job, or their spouse also works. More tax is taken out.',
  dependent_credit: 'The dollar amount on the Step 3 line, for children and other dependents. Enter 0 if it is blank.',
  other_income: 'The amount on line 4(a), for income outside any job, like interest. Enter 0 if it is blank.',
  deductions: 'The amount on line 4(b). Enter 0 if it is blank.',
  extra_withholding: 'The amount on line 4(c): extra tax they want taken out of each paycheck. Enter 0 if it is blank.',
} as const;
