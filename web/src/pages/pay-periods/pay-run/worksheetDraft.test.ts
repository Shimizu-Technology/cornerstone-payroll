import { describe, expect, it } from 'vitest';
import type { NamedLoanOption, PayPeriodPayrollFieldAssignment } from '@/types';
import { applyWorksheetDraftPayload, buildWorksheetDraftPayload, stableWorksheetJson, worksheetDraftHasEdits, type WorksheetDraftInputs } from './worksheetDraft';

const saved = { salaryOverrides: { '31': 900 }, tips: { '30': { amount: 10, pool: '' } }, tipsPaidOut: {}, loans: { '30': 20 } };
const option = { employee_id: 30, loan_id: 4, mode: 'default', requested_amount: null, scheduled_amount: 25 } as unknown as NamedLoanOption;
const assignment = { employee_id: 31, payroll_field_definition_id: 9, overridden: false, requested_amount: null, current_amount: 15, suggested_amount: null } as unknown as PayPeriodPayrollFieldAssignment;

function inputs(overrides: Partial<WorksheetDraftInputs> = {}): WorksheetDraftInputs {
  return {
    hoursMap: { '30': { regular: 40, overtime: 0 }, '31': { regular: 0, overtime: 0 }, '32': { regular: 0, overtime: 0 } },
    savedHoursMap: { '30': { regular: 40, overtime: 0 }, '31': { regular: 0, overtime: 0 } },
    salaryOverrideMap: { '31': 900 }, bonusEdits: {}, tipsMap: { '30': { amount: 10, pool: '' } }, tipsPaidOutMap: {}, loansMap: { '30': 20 },
    saved, namedLoanDrafts: { '30': { '4': { mode: 'default', amount: 25 } } }, namedLoanOptions: [ option ],
    payrollFieldDrafts: { '31:9': { mode: 'default', amount: 15 } }, payrollFieldAssignments: [ assignment ], additionalEmployeeIds: new Set(),
    ...overrides,
  };
}

describe('worksheet draft payload', () => {
  it('is empty when the worksheet matches saved payroll, including zero rows with no saved hours', () => {
    const payload = buildWorksheetDraftPayload(inputs());
    expect(payload).toEqual({ employees: {}, additional_employee_ids: [] });
    expect(worksheetDraftHasEdits(payload)).toBe(false);
  });

  it('holds only the staged edits, keyed by employee and field', () => {
    const payload = buildWorksheetDraftPayload(inputs({
      hoursMap: { '30': { regular: 36, overtime: 2 }, '31': { regular: 0, overtime: 0 } },
      salaryOverrideMap: { '31': 950 }, bonusEdits: { '32': 50 }, tipsMap: { '30': { amount: 10, pool: 'Bar' } },
      tipsPaidOutMap: { '30': 4 }, loansMap: { '30': 20 },
      namedLoanDrafts: { '30': { '4': { mode: 'override', amount: 12 } } },
      payrollFieldDrafts: { '31:9': { mode: 'override', amount: 18, replace_request: true } },
      additionalEmployeeIds: new Set([ 33, 32 ]),
    }));
    expect(payload).toEqual({
      employees: {
        '30': { hours: { regular: 36, overtime: 2 }, tips: { amount: 10, pool: 'Bar' }, tips_paid_out: 4, named_loan_payments: { '4': { mode: 'override', amount: 12 } } },
        '31': { salary_override: 950, payroll_field_inputs: { '9': { mode: 'override', amount: 18, replace_request: true } } },
        '32': { bonus: 50 },
      },
      additional_employee_ids: [ 32, 33 ],
    });
  });

  it('compares saved drafts without regard to key order', () => {
    expect(stableWorksheetJson({ b: 1, a: { d: [ { y: 1, x: 2 } ], c: 3 } })).toBe(stableWorksheetJson({ a: { c: 3, d: [ { x: 2, y: 1 } ] }, b: 1 }));
  });

  it('puts a saved draft back on top of the reloaded worksheet', () => {
    const state: Record<string, unknown> = {
      hours: { '30': { regular: 40, overtime: 0 } }, salary: {}, bonusEdits: {}, bonus: {}, tips: {}, tipsPaidOut: {}, loans: {},
      namedLoans: { '30': { '4': { mode: 'default', amount: 25 } } }, fields: {}, added: new Set<number>(),
    };
    const setter = (key: string) => (update: unknown) => {
      state[key] = typeof update === 'function' ? (update as (previous: unknown) => unknown)(state[key]) : update;
    };
    applyWorksheetDraftPayload({
      employees: {
        '30': { hours: { regular: 36, overtime: 2 }, named_loan_payments: { '4': { mode: 'override', amount: 12 } }, tips_paid_out: 4 },
        '31': { bonus: 50, payroll_field_inputs: { '9': { mode: 'override', amount: 18 } } },
      },
      additional_employee_ids: [ 31 ],
    }, {
      setHoursMap: setter('hours'), setSalaryOverrideMap: setter('salary'), setBonusEdits: setter('bonusEdits'), setBonusMap: setter('bonus'),
      setTipsMap: setter('tips'), setLoansMap: setter('loans'), setNamedLoanDrafts: setter('namedLoans'), setPayrollFieldDrafts: setter('fields'),
      setAdditionalEmployeeIds: setter('added'),
      setTipsPaidOut: (employeeId, amount) => { state.tipsPaidOut = { ...(state.tipsPaidOut as object), [employeeId]: amount }; },
    });
    expect(state.hours).toEqual({ '30': { regular: 36, overtime: 2 } });
    expect(state.bonusEdits).toEqual({ '31': 50 });
    expect(state.bonus).toEqual({ '31': 50 });
    expect(state.tipsPaidOut).toEqual({ '30': 4 });
    expect(state.namedLoans).toEqual({ '30': { '4': { mode: 'override', amount: 12 } } });
    expect(state.fields).toEqual({ '31:9': { mode: 'override', amount: 18 } });
    expect([...(state.added as Set<number>)]).toEqual([ 31 ]);
  });

  it('leaves read-only source lines out of the draft and puts them back from the reloaded run', () => {
    const line = { source_time_entry_id: 1, line_key: 'a', regular_hours: 4 };
    const loadedRate = { employee_wage_rate_id: 5, source_bucket_key: 'b', label: 'Kitchen', rate: 15, regular_hours: 4, overtime_hours: 0, source_lines: [ line ] };
    const editedRate = { ...loadedRate, regular_hours: 6 };
    const payload = buildWorksheetDraftPayload(inputs({
      hoursMap: { '30': { regular: 6, overtime: 0, wage_rates: [ editedRate ] as never } },
      savedHoursMap: { '30': { regular: 4, overtime: 0, wage_rates: [ loadedRate ] as never } },
    }));
    expect(JSON.stringify(payload)).not.toContain('source_lines');

    let hours: Record<string, unknown> = { '30': { regular: 4, overtime: 0, wage_rates: [ loadedRate ] } };
    const noop = () => undefined;
    applyWorksheetDraftPayload(payload, {
      setHoursMap: ((update: (previous: typeof hours) => typeof hours) => { hours = update(hours); }) as never,
      setSalaryOverrideMap: noop, setBonusEdits: noop, setBonusMap: noop, setTipsMap: noop, setLoansMap: noop,
      setNamedLoanDrafts: noop, setPayrollFieldDrafts: noop, setAdditionalEmployeeIds: noop, setTipsPaidOut: noop,
    });
    expect(hours['30']).toEqual({ regular: 6, overtime: 0, wage_rates: [ { ...editedRate, source_lines: [ line ] } ] });
  });
});
