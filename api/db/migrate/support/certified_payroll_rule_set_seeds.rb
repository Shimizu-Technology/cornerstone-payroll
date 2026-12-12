# frozen_string_literal: true

# Version 1 of each certified payroll regime's statutory parameters
# (docs/certified-payroll/BUILD_PLAN.md §4, SPEC.md §4.1 item 0). Every value
# cites its source; "n/a" values are null and say why. Open legal points ship
# with the conservative default named in SPECIALIST_REVIEW_LIST.md (review_refs).
# Guam minimum wage is deliberately absent: it stays in
# config/guam_minimum_wages.yml. This file is frozen once merged; a change is
# a new version in a new migration.
module CertifiedPayrollRuleSetSeeds
  EFFECTIVE_FROM = "2026-01-01"
  GUAM_OT = "40-hour workweek, time and a half: 22 GCA § 3107(a); 29 U.S.C. § 207(a)(1) (FLSA, applies on Guam); BUILD_PLAN §4"
  GUAM_RETENTION = "6 years from the pay date, the floor for every Guam employer: GDOL FLSA Handbook under " \
    "22 GCA § 3110 (RESEARCH §1.10; SR-09)"
  NO_DAILY_OT = "No daily overtime threshold; overtime is counted by workweek only (BUILD_PLAN §4)"

  ROWS = [
    {
      regime_key: "federal_dbra", version: 1, effective_from: EFFECTIVE_FROM, review_refs: %w[SR-02 SR-06],
      params: {
        "requires_weekly_pay" => true, "excess_cash_offsets_fringe_allowed" => true,
        "weekly_ot_threshold_hours" => 40, "daily_ot_threshold_hours" => nil, "ot_multiplier" => "1.5",
        "apprentice_probation_max_days" => 90, "certified_report_due_days_after_payday" => 7,
        "retention_years_after_prime_completion" => 3, "retention_years_after_pay_date" => nil,
        "retention_set_by_contract" => false, "liquidated_damages_per_day" => "33.00", "paid_holidays_per_year" => 0,
        "board_lodging_weekly_cap" => nil, "monthly_report_due_day" => nil, "exit_clearance_notice_days" => nil
      },
      source_citations: {
        "requires_weekly_pay" => "Paid unconditionally and at least once a week: 40 U.S.C. § 3142(c)(1); 29 CFR 5.5(a)(1)(i)",
        "excess_cash_offsets_fringe_allowed" => "Cash above the basic rate may meet the fringe obligation: 29 CFR 5.31",
        "weekly_ot_threshold_hours" => "Over 40 hours in a workweek: 40 U.S.C. § 3702(a); 29 CFR 5.5(b)(1)",
        "daily_ot_threshold_hours" => "CWHSSA counts overtime by workweek only: 40 U.S.C. § 3702(a)",
        "ot_multiplier" => "At least 1.5 times the basic rate: 40 U.S.C. § 3702(a); 29 CFR 5.5(b)(1)",
        "apprentice_probation_max_days" => "First 90 days of probationary employment: 29 CFR 5.5(a)(4)(i)(A)",
        "certified_report_due_days_after_payday" => "Within 7 days after the regular payment date: 29 CFR 3.4(a)",
        "retention_years_after_prime_completion" => "3 years after all work on the prime contract is completed: 29 CFR 3.4(b); 5.5(a)(3)(i)",
        "retention_years_after_pay_date" => "Not set: federal retention runs from prime contract completion " \
          "(29 CFR 5.5(a)(3)(i)); the Guam 6-year pay-date floor is carried by the Guam rule sets",
        "retention_set_by_contract" => "Fixed by regulation, not by contract: 29 CFR 5.5(a)(3)(i)",
        "liquidated_damages_per_day" => "$33 per calendar day per worker from January 15, 2025: 29 CFR 5.5(b)(2), 5.8(a); 90 FR 1859 (SR-06)",
        "paid_holidays_per_year" => "No paid-holiday requirement beyond the wage determination's fringe: 40 U.S.C. § 3141(2)",
        "board_lodging_weekly_cap" => "n/a: Guam H-2B rule (17 GAR § 7108)",
        "monthly_report_due_day" => "n/a: Guam H-2B rule (17 GAR § 7110)",
        "exit_clearance_notice_days" => "n/a: Guam H-2B rule (17 GAR Ch. 7)"
      }
    },
    {
      regime_key: "govguam_5gca_5801", version: 1, effective_from: EFFECTIVE_FROM, review_refs: %w[SR-07 SR-17],
      params: {
        "requires_weekly_pay" => false, "excess_cash_offsets_fringe_allowed" => false,
        "weekly_ot_threshold_hours" => 40, "daily_ot_threshold_hours" => nil, "ot_multiplier" => "1.5",
        "apprentice_probation_max_days" => nil, "certified_report_due_days_after_payday" => nil,
        "retention_years_after_prime_completion" => 3, "retention_years_after_pay_date" => 6,
        "retention_set_by_contract" => true, "liquidated_damages_per_day" => nil, "paid_holidays_per_year" => 10,
        "board_lodging_weekly_cap" => nil, "monthly_report_due_day" => nil, "exit_clearance_notice_days" => nil
      },
      source_citations: {
        "requires_weekly_pay" => "5 GCA §§ 5801–5805 and DOA Form 295 set no weekly-pay rule; biweekly or semimonthly allowed " \
          "(SR-07 default, BUILD_PLAN §4)",
        "excess_cash_offsets_fringe_allowed" => "SCA-style fringe must be met separately from wages: 29 CFR 4.170(a), 4.177(a)(1); " \
          "applied through 5 GCA § 5802 and USDOL WD 2015-5693 (SR-07)",
        "weekly_ot_threshold_hours" => GUAM_OT,
        "daily_ot_threshold_hours" => NO_DAILY_OT,
        "ot_multiplier" => GUAM_OT,
        "apprentice_probation_max_days" => "n/a: 5 GCA §§ 5801–5805 have no apprentice probation rule",
        "certified_report_due_days_after_payday" => "n/a: compliance is certified with each invoice, not weekly: 5 GCA § 5805",
        "retention_years_after_prime_completion" => "Set by contract; defaults to the federal 3-year rule (BUILD_PLAN §4; RESEARCH §1.10)",
        "retention_years_after_pay_date" => GUAM_RETENTION,
        "retention_set_by_contract" => "Retention terms come from the contract (BUILD_PLAN §4)",
        "liquidated_damages_per_day" => "n/a: violations carry GDOL penalties of $100 to $1,000 per day under 5 GCA §§ 5803–5804, " \
          "not CWHSSA liquidated damages",
        "paid_holidays_per_year" => "At least ten paid holidays per year: 5 GCA § 5802 (SR-17)",
        "board_lodging_weekly_cap" => "n/a: Guam H-2B rule (17 GAR § 7108)",
        "monthly_report_due_day" => "n/a: Guam H-2B rule (17 GAR § 7110)",
        "exit_clearance_notice_days" => "n/a: Guam H-2B rule (17 GAR Ch. 7)"
      }
    },
    {
      regime_key: "govguam_ch55", version: 1, effective_from: EFFECTIVE_FROM, review_refs: %w[SR-07],
      params: {
        "requires_weekly_pay" => true, "excess_cash_offsets_fringe_allowed" => true,
        "weekly_ot_threshold_hours" => 40, "daily_ot_threshold_hours" => nil, "ot_multiplier" => "1.5",
        "apprentice_probation_max_days" => 90, "certified_report_due_days_after_payday" => 7,
        "retention_years_after_prime_completion" => 3, "retention_years_after_pay_date" => 6,
        "retention_set_by_contract" => true, "liquidated_damages_per_day" => nil, "paid_holidays_per_year" => 0,
        "board_lodging_weekly_cap" => nil, "monthly_report_due_day" => nil, "exit_clearance_notice_days" => nil
      },
      source_citations: {
        "requires_weekly_pay" => "Paid unconditionally at least once a week: 5 GCA § 55101(a)",
        "excess_cash_offsets_fringe_allowed" => "Prevailing wages include fringe benefits, mirroring the federal Davis-Bacon Act: " \
          "5 GCA § 55101(a)–(b); 29 CFR 5.31 by analogy (SPEC §4.1, SR-07)",
        "weekly_ot_threshold_hours" => GUAM_OT,
        "daily_ot_threshold_hours" => NO_DAILY_OT,
        "ot_multiplier" => GUAM_OT,
        "apprentice_probation_max_days" => "Chapter 55 is silent; defaults to the federal 90-day rule in 29 CFR 5.5(a)(4)(i)(A) (SR-07)",
        "certified_report_due_days_after_payday" => "GDOL must require weekly wage statements (5 GCA § 55108) but publishes no deadline; " \
          "defaults to the federal 7 days in 29 CFR 3.4(a) (SR-07)",
        "retention_years_after_prime_completion" => "Set by contract; defaults to the federal 3-year rule (BUILD_PLAN §4; RESEARCH §1.10)",
        "retention_years_after_pay_date" => GUAM_RETENTION,
        "retention_set_by_contract" => "Retention terms come from the contract (BUILD_PLAN §4)",
        "liquidated_damages_per_day" => "n/a: Chapter 55 enforcement is termination, withheld payments and debarment (5 GCA §§ 55102–55103)",
        "paid_holidays_per_year" => "5 GCA Ch. 55 has no paid-holiday requirement (RESEARCH §2.1)",
        "board_lodging_weekly_cap" => "n/a: Guam H-2B rule (17 GAR § 7108)",
        "monthly_report_due_day" => "n/a: Guam H-2B rule (17 GAR § 7110)",
        "exit_clearance_notice_days" => "n/a: Guam H-2B rule (17 GAR Ch. 7)"
      }
    },
    {
      regime_key: "guam_h2b_ccpwr", version: 1, effective_from: EFFECTIVE_FROM, review_refs: %w[SR-08 SR-09],
      params: {
        "requires_weekly_pay" => nil, "excess_cash_offsets_fringe_allowed" => false,
        "weekly_ot_threshold_hours" => 40, "daily_ot_threshold_hours" => nil, "ot_multiplier" => "1.5",
        "apprentice_probation_max_days" => nil, "certified_report_due_days_after_payday" => nil,
        "retention_years_after_prime_completion" => nil, "retention_years_after_pay_date" => 6,
        "retention_set_by_contract" => false, "liquidated_damages_per_day" => nil, "paid_holidays_per_year" => 0,
        "board_lodging_weekly_cap" => "80.00", "monthly_report_due_day" => 7, "exit_clearance_notice_days" => 15
      },
      source_citations: {
        "requires_weekly_pay" => "n/a: inherits the weekly-pay rule of the project's other regimes (BUILD_PLAN §4)",
        "excess_cash_offsets_fringe_allowed" => "Default false until Guam counsel confirms; projects can change it with " \
          "ccpwr_offsets_fringe (17 GAR Ch. 7; 22 GCA § 3106; 29 CFR 5.31; SR-08)",
        "weekly_ot_threshold_hours" => GUAM_OT,
        "daily_ot_threshold_hours" => NO_DAILY_OT,
        "ot_multiplier" => GUAM_OT,
        "apprentice_probation_max_days" => "n/a: no apprentice rule in the Guam H-2B regulations",
        "certified_report_due_days_after_payday" => "n/a: H-2B reporting is the monthly GDOL report (17 GAR § 7110)",
        "retention_years_after_prime_completion" => "n/a: GDOL retention runs from the pay date",
        "retention_years_after_pay_date" => GUAM_RETENTION,
        "retention_set_by_contract" => "Fixed by GDOL, not by contract: 22 GCA § 3110 (SR-09)",
        "liquidated_damages_per_day" => "n/a: GDOL penalties under 17 GAR § 7113 are per violation, not per day",
        "paid_holidays_per_year" => "No paid-holiday requirement in 17 GAR Ch. 7",
        "board_lodging_weekly_cap" => "$80 per week without documented GDOL approval: 17 GAR § 7108 (SR-09)",
        "monthly_report_due_day" => "Employer's Workplace Monthly Report due by the 7th: 17 GAR § 7110 (SR-09)",
        "exit_clearance_notice_days" => "15-day advance Exit Clearance: 17 GAR Ch. 7 (RESEARCH §2.3 item 5)"
      }
    }
  ].freeze
end
