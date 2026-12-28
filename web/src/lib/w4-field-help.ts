// Plain help shown beside each W-4 field: where on the signed form to look and
// what to enter when that part is blank. It describes the form; it is not tax advice.
// The 2020 and later form has Steps 1-5. A 2019 or older form is numbered by
// line instead (filing status on line 3, extra withholding on line 6) and has
// no Steps 2-4, so each help line says where to look on both.
export const w4FieldHelp = {
  filing_status: 'Copy the box they checked in Step 1(c) of their W-4 (line 3 on a 2019 or older W-4).',
  form_year: 'The year printed in the top corner of their W-4.',
  effective_date: 'The first day this W-4 should be used for their pay.',
  signed_on: 'The date next to their signature in Step 5 (at the bottom of a 2019 or older W-4).',
  received_on: 'The day you got the signed form from them.',
  source_reference: 'Where the signed form is kept, or its file name.',
  multiple_jobs: 'Check this only if they checked the box in Step 2(c): they have more than one job, or their spouse also works. More tax is taken out. A 2019 or older W-4 has no Step 2: leave it unchecked.',
  dependent_credit: 'The dollar amount on the Step 3 line, for children and other dependents. Enter 0 if it is blank, or if it is a 2019 or older W-4 (no Step 3).',
  other_income: 'The amount on line 4(a), for income outside any job, like interest. Enter 0 if it is blank, or if it is a 2019 or older W-4 (no line 4(a)).',
  deductions: 'The amount on line 4(b). Enter 0 if it is blank, or if it is a 2019 or older W-4 (no line 4(b)).',
  extra_withholding: 'The amount on line 4(c), or line 6 on a 2019 or older W-4: extra tax they want taken out of each paycheck. Enter 0 if it is blank.',
} as const;

// The same help for a 2019 or older W-4, which numbers its lines (IRS Form W-4
// (2019): line 3 marital status, line 5 allowances, line 6 additional amount,
// signature at the bottom). It never points at Steps or line 4(c).
export const legacyW4FieldHelp = {
  ...w4FieldHelp,
  filing_status: 'Copy the box they checked on line 3 of their W-4.',
  signed_on: 'The date next to their signature at the bottom of their W-4.',
  extra_withholding: 'The amount on line 6: extra tax they want taken out of each paycheck. Enter 0 if it is blank.',
} as const;
