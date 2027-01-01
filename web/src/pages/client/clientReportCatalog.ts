/**
 * Every report a client can download, in the words a manager would use, kept
 * with the name an accountant asks for. `place` is where it shows on the page.
 */
export const clientReportCatalog = [
  { place: 'payday', title: 'Payroll Summary by Employee', about: 'What each person earned, what came out, and what they took home.', key: 'payroll_summary_by_employee', scope: 'period' },
  { place: 'payday', title: 'Paycheck History', about: 'Every paycheck from this payday, line by line.', key: 'paycheck_history', scope: 'period' },
  { place: 'payday', title: 'Deductions & Contributions', about: 'What came out of each paycheck, and what your business added.', key: 'deductions_contributions', scope: 'period' },
  { place: 'payday', title: 'Retirement', about: 'Retirement savings taken from pay, and any match.', key: 'retirement_plans', scope: 'period' },
  { place: 'range', title: 'Installment Loans', about: 'What employees still owe on loans, as of the last date you chose.', key: 'installment_loans', scope: 'date' },
  { place: 'employee', title: 'Employee Pay History', about: 'Every paycheck for the person and dates you choose.', key: 'employee_pay_history', scope: 'employee' },
  { place: 'tax', title: 'Tax Withholding Summary', about: 'Taxes taken from employees’ pay in the quarter.', key: 'tax_summary', scope: 'quarter' },
  { place: 'tax', title: 'Employer Tax Liability', about: 'The taxes your business owes for the quarter.', key: 'employer_liability', scope: 'quarter' },
  { place: 'tax', title: 'Federal Form 941', about: 'The numbers for the federal quarterly payroll tax form.', key: 'form_941_gu', scope: 'quarter' },
  { place: 'tax', title: 'Quarterly Compliance Packet', about: 'The quarter’s tax forms and numbers in one file.', key: 'quarterly_compliance_packet', scope: 'quarter' },
  { place: 'tax', title: 'Schedule B', about: 'Goes with Form 941: federal tax owed for each payday.', key: 'quarterly_compliance_packet_schedule_b', scope: 'quarter', pdfOnly: true },
  { place: 'tax', title: 'Guam W-1', about: 'Guam’s quarterly form for income tax taken from pay.', key: 'quarterly_compliance_packet_w1', scope: 'quarter', pdfOnly: true },
  { place: 'tax', title: 'SWICA', about: 'Guam’s quarterly list of each employee’s wages.', key: 'quarterly_compliance_packet_swica', scope: 'quarter', pdfOnly: true },
] as const;

export type ClientReport = (typeof clientReportCatalog)[number];
