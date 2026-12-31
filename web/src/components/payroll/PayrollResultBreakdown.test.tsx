import { renderToStaticMarkup } from 'react-dom/server';
import { describe, expect, it } from 'vitest';
import { ADDITIONAL_GUAM_INCOME_TAX } from '@/lib/payrollLabels';
import { PayrollResultBreakdown, PaycheckRetirementContext, PaycheckWithholdingContext } from './PayrollResultBreakdown';
import type { PayrollItem } from '../../types';

describe('saved paycheck explanation', () => {
  it('uses the source display label while retaining the raw financial label and amount', () => {
    const earning = { label: 'Admin Duties · AIRE carryover from Sep 15, 2026 · $10.00/hr PTO', display_label: 'Admin Duties PTO', amount: 20 };
    const html = renderToStaticMarkup(<PayrollResultBreakdown disclosure={{ earnings: [earning], other_pay: [], taxes: [], deductions: [], employer_contributions: [], reconciliation: { gross_pay: 20, other_pay: 0, employee_taxes: 0, other_deductions: 0, net_pay: 20 } }} />);
    expect(html).toContain('Admin Duties PTO');
    expect(html).toContain('$20.00');
    expect(html).not.toContain('Sep 15');
    expect(earning.label).toContain('carryover from Sep 15, 2026');
    expect(earning.amount).toBe(20);
  });

  it('shows hours and rate on an hours line, and on nothing else', () => {
    const html = renderToStaticMarkup(<PayrollResultBreakdown disclosure={{ earnings: [{ label: 'Kitchen', amount: 1280, hours: 80, rate: 16 }, { label: 'Kitchen OT', amount: 120.94, hours: 4, rate: 30.234375 }, { label: 'Bonus', amount: 50 }],
      other_pay: [], taxes: [], deductions: [], employer_contributions: [], reconciliation: { gross_pay: 1450.94, other_pay: 0, employee_taxes: 0, other_deductions: 0, net_pay: 1450.94 } }} />);
    expect(html).toContain('80.00 hours × $16.00');
    expect(html).toContain('4.00 hours × $30.234375');
    expect(html.match(/ hours × /g)).toHaveLength(2);
  });

  it('shows recurring and one-time bonuses, classified taxes, and employer amounts separately', () => {
    const html = renderToStaticMarkup(<PayrollResultBreakdown disclosure={{
      earnings: [{ label: 'Bonus', amount: 250, source: 'one_time' }, { label: 'Doctor bonus', amount: 100, source: 'employee_default' }],
      other_pay: [{ label: 'Mileage', amount: 100 }],
      taxes: [{ label: 'Medicare (base)', amount: 14.5 }, { label: 'Additional Medicare', amount: 4.5 }, { label: ADDITIONAL_GUAM_INCOME_TAX, amount: 25 }],
      deductions: [{ label: 'Loan', amount: 50, treatment: 'post_tax' }],
      employer_contributions: [{ label: 'Employer retirement', amount: 40 }],
      reconciliation: { gross_pay: 1350, other_pay: 100, employee_taxes: 44, other_deductions: 50, net_pay: 1356 },
    }} />);
    for (const label of ['One-time bonus', 'Recurring setup', ADDITIONAL_GUAM_INCOME_TAX, 'Employer contributions', 'After-tax deduction', '$1,356.00']) expect(html).toContain(label);
  });

  it('explains the retirement cap and election retained on the paycheck', () => {
    const item: PayrollItem = {
      id: 1,
      employee_id: 2,
      employment_type: 'hourly',
      pay_rate: 25,
      retirement_rule_snapshot: {
        election: { plan_name: 'MoSa 401(k)' },
        annual_limit: { tax_year: 2026, elective_deferral_limit: '24500.0', source_url: 'https://www.irs.gov/retirement-plans' },
        eligible_compensation: '3000.0',
        ytd_employee_deferral_before: '24400.0',
        employee_age_at_year_end: 61,
        roth_catch_up_required: false,
        requested: { traditional: '500.0', roth: '250.0' },
        applied: { traditional: '66.67', roth: '33.33' },
        employer_match: { traditional: '75.0', roth: '0.0', prior_ytd: '900.0' },
        explanations: ['Employee contributions were reduced by the annual plan limit.'],
      },
    };
    const html = renderToStaticMarkup(<PaycheckRetirementContext item={item} />);
    expect(html).toContain('MoSa 401(k)');
    expect(html).toContain('$24,500.00');
    expect(html).toContain('reduced by the annual plan limit');
    expect(html).toContain('View the saved IRS source');
    expect(html).toContain('Employer match YTD before');
    expect(html).toContain('$900.00');
  });
  it('says plainly when the yearly limit cut the contribution', () => {
    const item: PayrollItem = {
      id: 1, employee_id: 2, employment_type: 'salary', pay_rate: 260000,
      retirement_rule_snapshot: {
        election: { plan_name: 'Example 401(k)' }, remaining_after: '0.0', yearly_limit_cut: ['roth'],
        requested: { traditional: '0.0', roth: '1500.0' }, applied: { traditional: '0.0', roth: '600.0' },
      },
    };
    const html = renderToStaticMarkup(<PaycheckRetirementContext item={item} />);
    expect(html).toContain('The yearly limit cut this paycheck’s Roth 401(k) from $1,500.00 to $600.00.');
    expect(html).not.toContain('paycheck’s 401(k) from');
    // No room left is not the reason: a cut for lack of pay, or an older
    // paycheck that didn't save why, says nothing.
    const notSaved = { ...item, retirement_rule_snapshot: { ...item.retirement_rule_snapshot, yearly_limit_cut: [] } };
    expect(renderToStaticMarkup(<PaycheckRetirementContext item={notSaved} />)).not.toContain('The yearly limit cut');
  });
  it('says the yearly limit cut a Traditional 401(k) to $0 while Roth catch-up room remains', () => {
    const item: PayrollItem = {
      id: 1, employee_id: 2, employment_type: 'salary', pay_rate: 260000,
      retirement_rule_snapshot: {
        election: { plan_name: 'Example 401(k)' }, remaining_after: '7500.0', yearly_limit_cut: ['traditional'],
        requested: { traditional: '500.0', roth: '0.0' }, applied: { traditional: '0.0', roth: '0.0' },
      },
    };
    expect(renderToStaticMarkup(<PaycheckRetirementContext item={item} />)).toContain('The yearly limit cut this paycheck’s 401(k) from $500.00 to $0.00.');
  });
  it('leaves the sentence off a corrective paycheck, whose snapshot is the whole recalculated paycheck', () => {
    const item: PayrollItem = {
      id: 1, employee_id: 2, employment_type: 'salary', pay_rate: 260000, correction_for_payroll_item_id: 9,
      retirement_rule_snapshot: {
        election: { plan_name: 'Example 401(k)' }, remaining_after: '0.0', yearly_limit_cut: ['traditional'],
        requested: { traditional: '1000.0', roth: '0.0' }, applied: { traditional: '500.0', roth: '0.0' },
      },
    };
    expect(renderToStaticMarkup(<PaycheckRetirementContext item={item} />)).not.toContain('The yearly limit cut');
    const fromPage = { ...item, correction_for_payroll_item_id: null };
    expect(renderToStaticMarkup(<PaycheckRetirementContext item={fromPage} isCorrection />)).not.toContain('The yearly limit cut');
    expect(renderToStaticMarkup(<PaycheckRetirementContext item={fromPage} />)).toContain('The yearly limit cut this paycheck’s 401(k)');
  });
  it('explains the saved annual credit and flags a manual override without using current employee setup', () => {
    const item: PayrollItem = { id: 1, employee_id: 1, employment_type: 'hourly', pay_rate: 25, additional_withholding: 0, withholding_tax_override: 0, tax_rule_snapshot: { w4: { filing_status_entered: 'single', step3_dependent_credit: 2000, election_id: 445, effective_on: '2026-09-07', form_version: 2025, step2_multiple_jobs: false } } };
    const html = renderToStaticMarkup(<PaycheckWithholdingContext item={item} />);
    expect(html).toContain('$2,000.00');
    expect(html).toContain('annual credit');
    expect(html).toContain('reduce Guam income tax to zero');
    expect(html).toContain('Election #445');
    expect(html).toContain('manual Guam income tax override of $0.00');
  });
  it('does not substitute current setup when a historical snapshot is unavailable', () => {
    expect(renderToStaticMarkup(<PaycheckWithholdingContext item={{} as PayrollItem} />)).toContain('No W-4 snapshot was retained');
  });
  it('explains signed earnings without reporting that none were applied', () => {
    const html = renderToStaticMarkup(<PayrollResultBreakdown disclosure={{ earnings: [{ label: 'Regular adjustment', amount: -25, source: 'correction_reference' }], other_pay: [], taxes: [{ label: 'Social Security', amount: -1.55 }, { label: 'Medicare', amount: -0.36 }], deductions: [], employer_contributions: [], reconciliation: { gross_pay: -25, other_pay: 0, employee_taxes: -1.91, other_deductions: 0, net_pay: -23.09 } }} />);
    expect(html).toContain('Regular adjustment');
    expect(html).toContain('Derived from saved correction inputs');
    expect(html).toContain('-$25.00');
    expect(html).toContain('-$23.09');
    expect(html).not.toContain('differ from saved net pay');
  });
  it('labels validated inherited evidence instead of pretending it was stored on the corrective snapshot', () => {
    const item: PayrollItem = { id: 4, employee_id: 3, employment_type: 'hourly', pay_rate: 25, tax_rule_snapshot: { w4: { filing_status_entered: 'single', signed_on: '2026-01-01', source_reference: 'Synthetic dated form', election_id: null, election_source: null } } };
    const html = renderToStaticMarkup(<PaycheckWithholdingContext item={item} provenance={{ origin: 'original_payroll_snapshot', original_payroll_item_id: 3, original_pay_period_id: 5, election_id: 7, election_source: 'employee_creation' }} />);
    expect(html).toContain('Inherited historical evidence from original payroll item #3');
    expect(html).toContain('Election #7');
    expect(html).toContain('employee creation');
    expect(html).toContain('original frozen W-4 profile');
    expect(html).not.toContain('Election #Not recorded');
  });
  it('keeps legacy identity explicitly unknown when provenance cannot be validated', () => {
    const item: PayrollItem = { id: 4, employee_id: 3, employment_type: 'hourly', pay_rate: 25, tax_rule_snapshot: { w4: { filing_status_entered: 'single', election_id: null, election_source: null } } };
    const html = renderToStaticMarkup(<PaycheckWithholdingContext item={item} />);
    expect(html).toContain('Election identity and source were not retained');
    expect(html).not.toContain('Inherited historical evidence');
  });
  it('distinguishes pending catch-up verification from permitted annual capacity', () => {
    const item = { retirement_rule_snapshot: { election: { plan_name: 'Verified plan' },
      catch_up_permission_status: 'prior_wages_pending', potential_catch_up_limit: '11250.0', catch_up_limit: '0.0', annual_employee_cap: '24500.0', remaining_after: '100.0',
      annual_limit: { tax_year: 2026, elective_deferral_limit: '24500.0' }, applied: {}, requested: {}, employer_match: {},
    } } as unknown as PayrollItem;
    const html = renderToStaticMarkup(<PaycheckRetirementContext item={item} />);
    expect(html).toContain('must be verified before it becomes available');
    expect(html).toContain('$11,250.00');
    expect(html).toContain('Employee capacity after this check');
    expect(html).toContain('$100.00');
  });
});
