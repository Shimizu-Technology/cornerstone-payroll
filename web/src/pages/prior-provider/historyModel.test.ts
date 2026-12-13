// @vitest-environment jsdom
import { describe, expect, it } from "vitest";
import { amountLabels, type AmountKey, type HistoryCheck, type HistoryPage, type HistoryPayload, type HistoryPeriod } from "@/services/priorProviderHistory";
import { DUPLICATE_KEY, MISSING_KEY, blankAmountCounts, bulkConfirmCheck, bulkConfirmStatement, confirmBlankAsZero, countOf, currentBusinessDate, defaultTakeover, emptyCheck, initialPayload, keptRegisterTotals, midQuarterTakeover, paycheckProblems, periodMatched, periodState, remainingWork, setPaycheckAmount, takeoverProblem, unmatchedAddProblem } from "./historyModel";
import type { RegisterImportSummary } from "@/services/priorProviderHistory";

function row(overrides: Partial<Record<AmountKey, string>> = {}): HistoryCheck {
  const zero = Object.fromEntries(Object.keys(amountLabels).map((key) => [key, "0.00"])) as Record<AmountKey, string>;
  return {
    ...zero, gross_pay: "1000.00", net_pay: "900.00", federal_income_tax: "100.00", fit_taxable_wages: "1000.00",
    social_security_taxable_wages: "1000.00", medicare_taxable_wages: "1000.00", ...overrides,
    employee_id: 1, source_employee_name: "Ana Cruz",
    earnings_breakdown: [{ label: "Salary", amount: "1000.00" }], pretax_deduction_breakdown: [], after_tax_deduction_breakdown: [], employer_contribution_breakdown: [],
  };
}

describe("prior-provider history model", () => {
  it("reports the exact net difference and wage-base problems against gross", () => {
    const problems = paycheckProblems(row({ net_pay: "905.00", medicare_taxable_wages: "1200.00" }));
    expect(problems.net_pay).toBe("Gross − taxes − deductions is $900.00; net differs by +$5.00");
    expect(problems.medicare_taxable_wages).toBe("Is +$200.00 more than gross pay");
  });

  it("requires an explicit amount instead of treating a blank as zero", () => {
    expect(paycheckProblems(row({ employer_contributions: "" })).employer_contributions).toMatch(/enter 0 if none/);
  });

  it("leaves every taxable wage base blank on an added paycheck so each one is entered explicitly", () => {
    const added = emptyCheck({ id: 1, name: "Ana Cruz", ssn_last_four: "1111" });
    const bases: AmountKey[] = ["fit_taxable_wages", "social_security_taxable_wages", "social_security_taxable_tips", "medicare_taxable_wages", "additional_medicare_taxable_wages"];
    bases.forEach((key) => {
      expect(added[key]).toBe("");
      expect(paycheckProblems(added)[key]).toMatch(/enter 0 if none/);
    });
    expect(added.gross_pay).toBe("0.00");
    expect(added.net_pay).toBe("0.00");
  });

  it("keeps a single detail line in step with its total but flags split lines that no longer add up", () => {
    const edited = setPaycheckAmount(row(), "gross_pay", "1100.00");
    expect(edited.earnings_breakdown).toEqual([{ label: "Salary", amount: "1100.00" }]);
    const split = { ...row(), earnings_breakdown: [{ label: "Salary", amount: "600.00" }, { label: "Bonus", amount: "400.00" }] };
    expect(paycheckProblems(setPaycheckAmount(split, "gross_pay", "1100.00")).earnings_breakdown).toBe("Detail lines total $1,000.00; +$100.00 from the amount above");
  });

  it("starts a year without suggested runs in the page's tax year, else the Guam business year, never the browser year", () => {
    expect(initialPayload({ candidates: [], draft: null, tax_year: 2024, business_date: "2026-12-07" } as unknown as HistoryPage))
      .toMatchObject({ tax_year: 2024, takeover_on: "2024-11-01", periods: [] });
    expect(initialPayload({ candidates: [], draft: null, business_date: "2027-01-12" } as unknown as HistoryPage))
      .toMatchObject({ tax_year: 2027, takeover_on: "2027-11-01" });
  });

  it("counts in singular and plural, including what’s left to fix", () => {
    expect([countOf(1, "pay date"), countOf(15, "pay date"), countOf(0, "file")]).toEqual(["1 pay date", "15 pay dates", "0 files"]);
    const period = { key: "run-1", run_id: 1, start_date: "2026-10-08", end_date: "2026-10-28", pay_date: "2026-10-28", source_reference: "", register_totals: {}, paychecks: [row({ net_pay: "1.00" })] };
    const one = initialPayload({ candidates: [period], draft: null } as unknown as HistoryPage);
    const texts = remainingWork(one, [], true).map((item) => item.text);
    expect(texts).toContain("Fix 1 pay date that doesn’t match");
    const two = { ...one, periods: [period, { ...period, key: "run-2", pay_date: "2026-10-27" }] };
    expect(remainingWork(two, [], true).map((item) => item.text)).toContain("Fix 2 pay dates that don’t match");
    const unchecked = initialPayload({ candidates: [{ ...period, paychecks: [row()] }], draft: null } as unknown as HistoryPage);
    expect(remainingWork(unchecked, [], true).map((item) => item.text)).toContain("Check 1 of 1 pay date against the register");
  });

  it("knows a mid-quarter takeover", () => {
    expect(["2026-01-01", "2026-04-01", "2026-07-01", "2026-10-01"].map(midQuarterTakeover)).toEqual([false, false, false, false]);
    expect(["2026-11-01", "2027-02-01", "2026-07-02"].map(midQuarterTakeover)).toEqual([true, true, true]);
  });

  it("prefills every run, a takeover after the last pay date and lists remaining work", () => {
    const period = { key: "run-1", run_id: 1, start_date: "2026-10-08", end_date: "2026-10-28", pay_date: "2026-10-28", source_reference: "", register_totals: {}, paychecks: [row()] };
    const payload = initialPayload({ candidates: [period], draft: null } as unknown as HistoryPage);
    expect(payload).toMatchObject({ takeover_on: "2026-10-29", tax_year: 2026 });
    expect(periodState(payload.periods[0])).toBe("to_check");
    expect(remainingWork(payload, [{ id: 1, name: "Ana Cruz", ssn_last_four: "1111" }], false).map((item) => item.step)).toEqual([0, 1, 2, 3, 3]);
  });

  it("reports a pay date as matched only with real, ordered period dates", () => {
    const totals = { gross_pay: "1000.00", federal_income_tax: "100.00", social_security_tax: "0.00", medicare_tax: "0.00", deductions: "0.00", net_pay: "900.00", employer_taxes: "0.00", employer_contributions: "0.00" };
    const period = { key: "manual-1", start_date: "2026-10-08", end_date: "2026-10-21", pay_date: "2026-10-28", source_reference: "Register p1", register_totals: totals, paychecks: [row()] };
    expect(periodMatched(period)).toBe(true);
    expect(periodState(period)).toBe("matched");
    [{ pay_date: "" }, { start_date: "" }, { end_date: "2026-02-30" }, { start_date: "2026-10-22" }, { pay_date: "2026-10-20" }].forEach((dates) => {
      expect(periodMatched({ ...period, ...dates })).toBe(false);
      expect(periodState({ ...period, ...dates })).toBe("to_check");
    });
  });

  it("keeps the default takeover inside the pay dates' tax year and explains when none is left", () => {
    expect(defaultTakeover("2026-10-28")).toBe("2026-10-29");
    expect(defaultTakeover("2026-08-15")).toBe("2026-08-16");
    expect(defaultTakeover("2026-01-31")).toBe("2026-02-01");
    expect(defaultTakeover("2028-02-28")).toBe("2028-02-29");
    expect(defaultTakeover("2026-12-15")).toBe("2026-12-16");
    const december = { key: "run-9", run_id: 9, start_date: "2026-12-01", end_date: "2026-12-14", pay_date: "2026-12-15", source_reference: "", register_totals: {}, paychecks: [row()] };
    const payload = initialPayload({ candidates: [december], draft: null } as unknown as HistoryPage);
    expect(payload).toMatchObject({ tax_year: 2026, takeover_on: "2026-12-16" });
    expect(takeoverProblem(payload)).toBeNull();
    const yearEnd = { ...december, pay_date: "2026-12-31", end_date: "2026-12-31" };
    const full = initialPayload({ candidates: [yearEnd], draft: null } as unknown as HistoryPage);
    expect(full).toMatchObject({ tax_year: 2026, takeover_on: "2026-12-31" });
    expect(takeoverProblem(full)).toMatch(/December 31.*covers all of 2026/);
    expect(remainingWork(full, [], false).map((item) => item.text)).toContain(takeoverProblem(full));
    expect(takeoverProblem({ ...payload, takeover_on: "2026-12-10" })).toMatch(/after the last pay date/);
    expect(takeoverProblem({ ...payload, takeover_on: "2027-01-01" })).toBe("Choose a takeover date in 2026.");
  });

  it("offers confirm-all only when every pay date passes the same checks as an individual match", () => {
    const period = (key: string, overrides: Partial<HistoryPeriod> = {}): HistoryPeriod => ({
      key, start_date: "2026-10-08", end_date: "2026-10-21", pay_date: "2026-10-28", source_reference: "", register_totals: {}, paychecks: [row()], ...overrides,
    });
    const payload = {
      tax_year: 2026, takeover_on: "2026-11-01", provider_name: "ADP", complete_history_confirmed: false, same_employer_confirmed: false, identities: {},
      periods: [
        period("ok"),
        period("register", { register_totals: { gross_pay: "999.00" } }),
        period("invalid-total", { register_totals: { net_pay: "9.999" } }),
        period("dates", { start_date: "2026-10-30" }),
        period("after-takeover", { pay_date: "2026-11-02", end_date: "2026-11-01" }),
        period("net", { paychecks: [row({ net_pay: "901.00" })] }),
      ],
    } as HistoryPayload;
    const { failures, summary } = bulkConfirmCheck(payload, "ADP register");
    expect(Object.fromEntries(failures.map((failure) => [failure.key, failure.reasons]))).toEqual({
      register: ["Doesn’t match the register gross pay (register $999.00, paychecks $1,000.00)"],
      "invalid-total": ["Register net pay is not a valid amount"],
      dates: ["Needs real dates in order: period start, period end, then pay date"],
      "after-takeover": ["Pay date is not in 2026 before the takeover date"],
      net: ["Ana Cruz: Net pay — Gross − taxes − deductions is $900.00; net differs by +$1.00"],
    });
    expect(summary).toEqual({ period_count: 6, paycheck_count: 6, gross_pay: "6000.00", net_pay: "5401.00" });
    // Without a register name, every blank reference is listed too.
    expect(bulkConfirmCheck({ ...payload, periods: [period("ok")] }, " ").failures).toEqual([
      { key: "ok", pay_date: "2026-10-28", reasons: ["Needs a register reference (enter the register name above to fill it)"], index: 0 },
    ]);
    expect(bulkConfirmCheck({ ...payload, periods: [period("ok")] }, "ADP register").failures).toEqual([]);
    // The Guam business date and the server's reference limit apply locally too.
    expect(bulkConfirmCheck({ ...payload, periods: [period("ok")] }, "ADP register", "2026-10-28").failures).toEqual([
      { key: "ok", pay_date: "2026-10-28", reasons: ["Pay date is not in the past"], index: 0 },
    ]);
    expect(bulkConfirmCheck({ ...payload, periods: [period("long", { source_reference: "p".repeat(501) })] }, "").failures[0].reasons)
      .toEqual(["Register reference is longer than 500 characters"]);
    expect(bulkConfirmStatement(summary)).toBe("I confirm these 6 pay dates / 6 paychecks totaling $6,000.00 gross / $5,401.00 net match the previous provider’s paid registers.");
  });

  it("refuses pay dates without a usable ID and uses the later of the server and live Guam dates", () => {
    const base = { start_date: "2026-10-08", end_date: "2026-10-21", pay_date: "2026-10-28", source_reference: "Register p1", register_totals: {}, paychecks: [row()] };
    const payload = {
      tax_year: 2026, takeover_on: "2026-11-01", provider_name: "ADP", complete_history_confirmed: false, same_employer_confirmed: false, identities: {},
      periods: [{ ...base, key: "" }, { ...base, key: "a" }, { ...base, key: "a", pay_date: "2026-10-27" }],
    } as unknown as HistoryPayload;
    expect(bulkConfirmCheck(payload, "").failures.map((failure) => failure.reasons)).toEqual([[MISSING_KEY], [DUPLICATE_KEY], [DUPLICATE_KEY]]);
    // 2026-10-28T14:30Z is already Oct 29 in Guam.
    const afterGuamMidnight = new Date("2026-10-28T14:30:00Z");
    expect(currentBusinessDate("2026-10-28", afterGuamMidnight)).toBe("2026-10-29");
    expect(currentBusinessDate("2026-10-30", afterGuamMidnight)).toBe("2026-10-30");
    expect(currentBusinessDate(undefined, afterGuamMidnight)).toBe("2026-10-29");
  });

  it("names the server's batch limits and records which row each failure came from", () => {
    const base = { start_date: "2026-10-08", end_date: "2026-10-21", pay_date: "2026-10-28", source_reference: "Register p1", register_totals: {}, paychecks: [row()] };
    const payload = (periods: unknown[]) => ({
      tax_year: 2026, takeover_on: "2026-11-01", provider_name: "ADP", complete_history_confirmed: false, same_employer_confirmed: false, identities: {}, periods,
    }) as unknown as HistoryPayload;
    const periods = (count: number) => Array.from({ length: count }, (_, index) => ({ ...base, key: `run-${index}` }));
    expect(bulkConfirmCheck(payload(periods(60)), "").batchProblems).toEqual([]);
    expect(bulkConfirmCheck(payload(periods(61)), "").batchProblems).toEqual(["This history has 61 pay dates; the limit is 60. Remove the extra pay dates before confirming."]);
    const atLimit = Array.from({ length: 2000 }, () => row());
    expect(bulkConfirmCheck(payload([{ ...base, key: "a", paychecks: atLimit }]), "").batchProblems).toEqual([]);
    expect(bulkConfirmCheck(payload([{ ...base, key: "a", paychecks: [...atLimit, row()] }]), "").batchProblems)
      .toEqual(["This history has 2001 paychecks; the limit is 2000. Remove the extra paychecks before confirming."]);
    const failures = bulkConfirmCheck(payload([{ ...base, key: "ok" }, { ...base, key: "" }, { ...base, key: "" }]), "").failures;
    expect(failures.map((failure) => failure.index)).toEqual([1, 2]);
  });

  describe("an imported register", () => {
    const employees = [
      { id: 1, name: "Avery Example", ssn_last_four: "1111" },
      { id: 2, name: "Blake Example", ssn_last_four: "2222" },
    ];
    function imported(): HistoryPayload {
      const blank = { ...row({ medicare_taxable_wages: "", reported_tips: "", employer_contributions: "" }), source_employee_name: "Avery Example" };
      const summary: RegisterImportSummary = {
        format: "quickbooks_payroll_register", format_label: "QuickBooks Payroll Register", filename: "register.xlsx", tax_year: 2027,
        imported_at: "2027-02-10T02:00:00Z", imported_by_name: "Jordan Example", row_count: 2, period_count: 1, paycheck_count: 1, employee_count: 1,
        missing_columns: ["ssn_last4", "medicare_taxable_wages", "reported_tips"], missing_fields: [], missing_field_count: 0, review_warnings: [],
        register_tieout: { source: "none", status: "not_in_file" },
        unmatched_employees: [{
          source_key: "pat stranger|", source_name: "Stranger, Pat", ssn_last4: null, reason: "No employee here has this name", candidate_employee_ids: [],
          rows: [{ period_key: "register-1", pay_date: "2027-01-15", paycheck: { ...row(), source_employee_name: "Stranger, Pat", provider_source_name: "Stranger, Pat" } }],
        }],
      };
      return {
        tax_year: 2027, takeover_on: "2027-02-01", provider_name: "QuickBooks Payroll", complete_history_confirmed: false, same_employer_confirmed: false, identities: {},
        periods: [{ key: "register-1", start_date: "2027-01-01", end_date: "2027-01-14", pay_date: "2027-01-15", source_reference: "register.xlsx — paid 2027-01-15", register_totals: {}, paychecks: [blank] }],
        register_import: summary,
      };
    }

    it("counts each blank amount and confirms zero only where blank, never for wage bases the register must give", () => {
      const payload = imported();
      expect(blankAmountCounts(payload)).toEqual([
        { field: "employer_contributions", count: 1 },
        { field: "medicare_taxable_wages", count: 1 },
        { field: "reported_tips", count: 1 },
      ]);
      expect(confirmBlankAsZero(payload, "medicare_taxable_wages")).toBe(payload);
      const confirmed = confirmBlankAsZero(payload, "reported_tips");
      expect(confirmed.periods[0].paychecks[0].reported_tips).toBe("0.00");
      expect(confirmed.periods[0].paychecks[0].gross_pay).toBe("1000.00");
      expect(blankAmountCounts(confirmed).map((entry) => entry.field)).toEqual(["employer_contributions", "medicare_taxable_wages"]);
    });

    it("explains why an unmatched employee's paychecks can't go to someone already paid that day, and blocks confirm-all", () => {
      const payload = imported();
      expect(remainingWork(payload, employees, true)[0]).toEqual({ step: 0, text: "Add or leave out 1 unmatched employee from the imported register" });
      expect(unmatchedAddProblem(payload, "pat stranger|", employees[0])).toBe("Avery Example already has a paycheck on Jan 15, 2027. Choose another employee, or check the register.");
      expect(unmatchedAddProblem(payload, "pat stranger|", employees[1])).toBeNull();
      expect(unmatchedAddProblem(payload, "gone|", employees[1])).toMatch(/already added or left out/);
      expect(bulkConfirmCheck(payload, "Register").batchProblems).toContain(
        "1 imported employee doesn’t match anyone here yet. Add their paychecks to an employee or leave them out on Pay dates before confirming."
      );
    });

    it("keeps an imported register's totals through paycheck edits but clears page-confirmed ones", () => {
      const period = imported().periods[0];
      expect(keptRegisterTotals({ ...period, register_totals: { gross_pay: "1000.00" } })).toEqual({});
      expect(keptRegisterTotals({ ...period, register_totals: { gross_pay: "1000.00" }, register_totals_source: "file" })).toEqual({ gross_pay: "1000.00" });
    });
  });
});
